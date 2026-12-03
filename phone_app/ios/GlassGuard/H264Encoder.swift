// Compresses camera frames to H.264 with the iPhone's hardware video encoder. Owner: Aryan.
//
// In plain words: raw camera frames are huge (about 3.5 MB each at 1280 x 720). This hands
// them to Apple's VideoToolbox, which uses the phone's video chip to squeeze them into
// H.264, the format Twitch and Kick expect, at about 2.5 Mbit/s. Settings match what the
// platforms ask for: a keyframe every 1 s on the stream (2 s for saved copies), no B-frames.
//
// Low delay (the stream encoder): Apple's low-latency mode hands each frame out as soon as it's
// compressed instead of holding a few back to plan the bitrate. The bitrate can be changed
// mid-stream (DirectStreamer lowers it when the network can't keep up). Saved copies use the
// normal mode, which looks slightly better.

import CoreMedia
import QuartzCore
import VideoToolbox

final class H264Encoder {
    struct Frame {
        let data: Data               // NAL units, each with a 4-byte length in front (AVCC format)
        let isKeyframe: Bool
        let timestampMs: UInt32      // milliseconds since the stream started
        let sps: Data?               // decoder setup, only on keyframes
        let pps: Data?
        let sample: CMSampleBuffer   // the same frame as Apple's type, for saving to a file
    }

    var onFrame: ((Frame) -> Void)?

    private var session: VTCompressionSession?
    private let width: Int32
    private let height: Int32

    /// True if Apple's low-latency mode is on (it can be refused on some devices).
    private(set) var lowLatency = false
    private let timesLock = NSLock()
    private var times: [Double] = []   // ms from handing a frame in to getting it back compressed

    init(width: Int32 = 1280, height: Int32 = 720, fps: Int = 30, bitRate: Int = 2_500_000, lowLatency: Bool = false) {
        self.width = width
        self.height = height
        func create(_ spec: CFDictionary?) -> VTCompressionSession? {
            var made: VTCompressionSession?
            let status = VTCompressionSessionCreate(
                allocator: nil, width: width, height: height, codecType: kCMVideoCodecType_H264,
                encoderSpecification: spec, imageBufferAttributes: nil, compressedDataAllocator: nil,
                outputCallback: nil, refcon: nil, compressionSessionOut: &made)
            if status != noErr { print("[GlassGuard] encoder: could not start (\(status))\(spec == nil ? "" : " in low-latency mode")") }
            return made
        }
        var made: VTCompressionSession?
        if lowLatency {
            made = create([kVTVideoEncoderSpecification_EnableLowLatencyRateControl: kCFBooleanTrue] as CFDictionary)
            self.lowLatency = made != nil
        }
        if made == nil { made = create(nil) }
        guard let session = made else { return }
        let set = { (key: CFString, value: CFTypeRef) -> OSStatus in VTSessionSetProperty(session, key: key, value: value) }
        _ = set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
        // Low-latency mode works with the "constrained" profiles (no B-frames by design); Twitch accepts High.
        if !(self.lowLatency && set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_ConstrainedHigh_AutoLevel) == noErr) {
            _ = set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_Main_AutoLevel)
        }
        _ = set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)   // no B-frames
        if self.lowLatency { _ = set(kVTCompressionPropertyKey_MaxFrameDelayCount, 0 as CFNumber) }   // hold nothing back
        // A keyframe is where a viewer's player can start. Twitch cuts its low-latency stream at
        // keyframes, so the stream sends one every second (Twitch allows up to 2 s); saved copies
        // every 2 s, which looks slightly better at the same size.
        _ = set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, (self.lowLatency || lowLatency ? 1 : 2) as CFNumber)
        _ = set(kVTCompressionPropertyKey_MaxKeyFrameInterval, ((self.lowLatency || lowLatency ? 1 : 2) * fps) as CFNumber)
        _ = set(kVTCompressionPropertyKey_ExpectedFrameRate, fps as CFNumber)
        VTCompressionSessionPrepareToEncodeFrames(session)
        self.session = session
        setBitRate(bitRate)
        print("[GlassGuard] encoder: \(self.lowLatency ? "low-latency mode" : "normal mode"), \(bitRate / 1000) kbit/s, "
              + "keyframe every \(lowLatency ? 1 : 2) s")
    }

    /// Change the bitrate, also mid-stream (used when the network can't keep up).
    func setBitRate(_ bitRate: Int) {
        guard let session else { return }
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: bitRate as CFNumber)
        // Hard cap at 1.5x the average per second, so the stream stays close to constant bitrate.
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: [bitRate * 3 / 2 / 8, 1] as CFArray)
    }

    /// Median and slowest-5% time the encoder took per frame (ms) since the last call.
    func takeTimes() -> (p50: Double, p95: Double) {
        timesLock.lock(); let sorted = times.sorted(); times = []; timesLock.unlock()
        func pct(_ p: Double) -> Double { sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * p))] }
        return (pct(0.5), pct(0.95))
    }

    deinit { invalidate() }

    func invalidate() {
        guard let session else { return }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        VTCompressionSessionInvalidate(session)
        self.session = nil
    }

    /// Encode one frame. `timestampMs` is the time since the stream started.
    func encode(_ pixels: CVPixelBuffer, timestampMs: UInt32) {
        guard let session else { return }
        let pts = CMTime(value: CMTimeValue(timestampMs), timescale: 1000)
        let handedIn = CACurrentMediaTime()
        VTCompressionSessionEncodeFrame(session, imageBuffer: pixels, presentationTimeStamp: pts,
                                        duration: .invalid, frameProperties: nil, infoFlagsOut: nil) {
            [weak self] status, _, sample in
            guard status == noErr, let sample, let self else { return }
            self.timesLock.lock(); self.times.append((CACurrentMediaTime() - handedIn) * 1000); self.timesLock.unlock()
            self.deliver(sample, timestampMs: timestampMs)
        }
    }

    private func deliver(_ sample: CMSampleBuffer, timestampMs: UInt32) {
        guard let block = CMSampleBufferGetDataBuffer(sample) else { return }
        // A frame is a keyframe unless it is marked "not sync".
        var isKey = true
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]],
           let notSync = attachments.first?[kCMSampleAttachmentKey_NotSync] as? Bool {
            isKey = !notSync
        }
        var length = 0
        var pointer: UnsafeMutablePointer<CChar>?
        guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length,
                                          dataPointerOut: &pointer) == noErr, let pointer else { return }
        let data = Data(bytes: pointer, count: length)

        var sps: Data?, pps: Data?
        if isKey, let format = CMSampleBufferGetFormatDescription(sample) {
            sps = parameterSet(format, index: 0)
            pps = parameterSet(format, index: 1)
        }
        onFrame?(Frame(data: data, isKeyframe: isKey, timestampMs: timestampMs, sps: sps, pps: pps, sample: sample))
    }

    private func parameterSet(_ format: CMFormatDescription, index: Int) -> Data? {
        var pointer: UnsafePointer<UInt8>?
        var size = 0
        guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: index,
                                                                parameterSetPointerOut: &pointer,
                                                                parameterSetSizeOut: &size,
                                                                parameterSetCountOut: nil,
                                                                nalUnitHeaderLengthOut: nil) == noErr,
              let pointer else { return nil }
        return Data(bytes: pointer, count: size)
    }
}

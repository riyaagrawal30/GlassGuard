// Compresses camera frames to H.264 with the iPhone's hardware video encoder. Owner: Aryan.
//
// In plain words: raw camera frames are huge (about 3.5 MB each at 720 x 1280). This hands
// them to Apple's VideoToolbox, which uses the phone's video chip to squeeze them into
// H.264, the format Twitch and Kick expect, at about 2.5 Mbit/s. Settings match what the
// platforms ask for: a keyframe every 2 seconds, no B-frames (frames are never reordered).

import CoreMedia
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

    init(width: Int32 = 720, height: Int32 = 1280, fps: Int = 30, bitRate: Int = 2_500_000) {
        self.width = width
        self.height = height
        var made: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: nil, width: width, height: height, codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &made)
        guard status == noErr, let session = made else {
            print("[GlassGuard] encoder: could not start (\(status))")
            return
        }
        let set = { (key: CFString, value: CFTypeRef) in VTSessionSetProperty(session, key: key, value: value) }
        set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
        set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_Main_AutoLevel)
        set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)   // no B-frames
        set(kVTCompressionPropertyKey_AverageBitRate, bitRate as CFNumber)
        // Hard cap at 1.5x the average per second, so the stream stays close to constant bitrate.
        set(kVTCompressionPropertyKey_DataRateLimits, [bitRate * 3 / 2 / 8, 1] as CFArray)
        set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, 2 as CFNumber)
        set(kVTCompressionPropertyKey_ExpectedFrameRate, fps as CFNumber)
        VTCompressionSessionPrepareToEncodeFrames(session)
        self.session = session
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
        VTCompressionSessionEncodeFrame(session, imageBuffer: pixels, presentationTimeStamp: pts,
                                        duration: .invalid, frameProperties: nil, infoFlagsOut: nil) {
            [weak self] status, _, sample in
            guard status == noErr, let sample, let self else { return }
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

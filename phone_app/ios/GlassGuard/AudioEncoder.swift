// Microphone sound for streams and recordings. Owner: Aryan.
//
// In plain words: the camera session also hands us the microphone's raw sound (only while a
// stream or a saved copy is running). This file turns it into AAC, the compressed audio format
// Twitch and MP4 files use, in 1024-sample pieces stamped with the same clock as the video
// ("milliseconds since the stream started"), so sound and picture stay in sync.
//   - AACEncoder: raw sound -> AAC pieces for Twitch (RTMPPublisher.sendAudio).
//   - AudioSamples: copies of the raw sound re-timed for the recordings (the MP4 writer
//     compresses those itself), or silent copies while the sound is muted.
// The phone's mic is mono; Twitch gets it as stereo (the same sound on both sides).

import AVFoundation

final class AACEncoder {
    struct Packet {
        let data: Data            // one raw AAC frame (1024 samples)
        let timestampMs: UInt32   // milliseconds since the stream started
    }
    /// Called with each AAC frame, on the audio queue.
    var onPacket: ((Packet) -> Void)?
    /// The 2-byte "AudioSpecificConfig" a player needs before the first frame (set once sound arrives).
    private(set) var config: Data?

    static let bitRate = 128_000
    private var inputFormat: AVAudioFormat?
    private var toFloat: AVAudioConverter?     // mic format -> float, same rate
    private var toAAC: AVAudioConverter?       // float stereo -> AAC
    private var stereo: AVAudioFormat?
    private var aac: AVAudioFormat?
    private var sampleRate: Double = 48_000
    // Timing: the first sample's time, and how many samples have gone in since (re-anchored on a gap).
    private var anchorMs: Double = 0
    private var samplesIn: Int64 = 0
    private var samplesOut: Int64 = 0

    /// Encode one buffer of mic sound that started `startMs` after the stream started.
    /// `muted` sends silence instead (the stream keeps a sound track, so players don't stall).
    func encode(_ sample: CMSampleBuffer, startMs: Double, muted: Bool) {
        guard let pcm = AudioSamples.pcm(sample) else { return }
        if inputFormat == nil || inputFormat != pcm.format { setUp(for: pcm.format) }
        guard let toFloat, let toAAC, let stereo, let aac else { return }

        // Keep the clock honest: if sound went missing (an interruption), start counting again.
        let expected = anchorMs + Double(samplesIn) / sampleRate * 1000
        if samplesIn == 0 || abs(expected - startMs) > 100 {
            anchorMs = startMs; samplesIn = 0; samplesOut = 0
        }

        // Mic format -> float mono -> the same sound on both stereo channels.
        guard let mono = AVAudioPCMBuffer(pcmFormat: AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1)!,
                                          frameCapacity: pcm.frameLength),
              let both = AVAudioPCMBuffer(pcmFormat: stereo, frameCapacity: pcm.frameLength) else { return }
        do { try toFloat.convert(to: mono, from: pcm) } catch { return }
        both.frameLength = mono.frameLength
        let n = Int(mono.frameLength)
        if let src = mono.floatChannelData?[0], let left = both.floatChannelData?[0], let right = both.floatChannelData?[1] {
            if muted {
                left.update(repeating: 0, count: n); right.update(repeating: 0, count: n)
            } else {
                left.update(from: src, count: n); right.update(from: src, count: n)
            }
        }
        samplesIn += Int64(n)

        // Feed it to the AAC encoder and collect whatever whole AAC frames come out.
        var given = false
        while true {
            let out = AVAudioCompressedBuffer(format: aac, packetCapacity: 8, maximumPacketSize: toAAC.maximumOutputPacketSize)
            var error: NSError?
            let status = toAAC.convert(to: out, error: &error) { _, inputStatus in
                if given { inputStatus.pointee = .noDataNow; return nil }
                given = true
                inputStatus.pointee = .haveData
                return both
            }
            if status == .error || out.packetCount == 0 { break }
            for i in 0..<Int(out.packetCount) {
                guard let d = out.packetDescriptions?[i] else { continue }
                let bytes = Data(bytes: out.data.advanced(by: Int(d.mStartOffset)), count: Int(d.mDataByteSize))
                let ms = anchorMs + Double(samplesOut) / sampleRate * 1000
                samplesOut += 1024
                onPacket?(Packet(data: bytes, timestampMs: UInt32(max(0, ms))))
            }
            if status != .haveData { break }
        }
    }

    private func setUp(for format: AVAudioFormat) {
        inputFormat = format
        sampleRate = format.sampleRate
        guard let floatMono = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1),
              let stereoFormat = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2) else { return }
        var description = AudioStreamBasicDescription(mSampleRate: sampleRate, mFormatID: kAudioFormatMPEG4AAC,
                                                      mFormatFlags: 0, mBytesPerPacket: 0, mFramesPerPacket: 1024,
                                                      mBytesPerFrame: 0, mChannelsPerFrame: 2, mBitsPerChannel: 0, mReserved: 0)
        guard let aacFormat = AVAudioFormat(streamDescription: &description),
              let toAAC = AVAudioConverter(from: stereoFormat, to: aacFormat) else { return }
        toAAC.bitRate = Self.bitRate
        self.toFloat = AVAudioConverter(from: format, to: floatMono)
        self.toAAC = toAAC
        stereo = stereoFormat
        aac = aacFormat
        config = Self.audioSpecificConfig(sampleRate: sampleRate, channels: 2)
        samplesIn = 0; samplesOut = 0
        print("[GlassGuard] audio: mic \(Int(sampleRate)) Hz, \(format.channelCount) channel(s) -> AAC stereo \(Self.bitRate / 1000) kbit/s")
    }

    /// AAC-LC "AudioSpecificConfig": object type 2, the sample-rate index, the channel count.
    static func audioSpecificConfig(sampleRate: Double, channels: Int) -> Data {
        let rates: [Double] = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000]
        let index = rates.firstIndex(of: sampleRate) ?? 3
        let bits = UInt16(2) << 11 | UInt16(index) << 7 | UInt16(channels) << 3
        return Data([UInt8(bits >> 8), UInt8(bits & 0xFF)])
    }
}

enum AudioSamples {
    /// The raw sound in a capture buffer as an AVAudioPCMBuffer (copied).
    static func pcm(_ sample: CMSampleBuffer) -> AVAudioPCMBuffer? {
        guard let description = CMSampleBufferGetFormatDescription(sample),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description) else { return nil }
        var stream = asbd.pointee
        guard let format = AVAudioFormat(streamDescription: &stream) else { return nil }
        let frames = AVAudioFrameCount(CMSampleBufferGetNumSamples(sample))
        guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return nil }
        buffer.frameLength = frames
        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0, frameCount: Int32(frames),
                                                                  into: buffer.mutableAudioBufferList)
        return status == noErr ? buffer : nil
    }

    /// The same sound with a new start time (seconds since the stream started), or silence of the
    /// same length when `silent`. For the MP4 recordings, whose video uses the same clock.
    static func retimed(_ sample: CMSampleBuffer, seconds: Double, silent: Bool) -> CMSampleBuffer? {
        guard let description = CMSampleBufferGetFormatDescription(sample),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee else { return nil }
        let start = CMTime(seconds: max(0, seconds), preferredTimescale: CMTimeScale(asbd.mSampleRate))
        if !silent {
            var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: CMTimeScale(asbd.mSampleRate)),
                                            presentationTimeStamp: start, decodeTimeStamp: .invalid)
            var out: CMSampleBuffer?
            CMSampleBufferCreateCopyWithNewTiming(allocator: nil, sampleBuffer: sample, sampleTimingEntryCount: 1,
                                                  sampleTimingArray: &timing, sampleBufferOut: &out)
            return out
        }
        let count = CMSampleBufferGetNumSamples(sample)
        let length = count * Int(asbd.mBytesPerFrame)
        guard length > 0 else { return nil }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: length, blockAllocator: nil,
                                                 customBlockSource: nil, offsetToData: 0, dataLength: length,
                                                 flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr,
              let block, CMBlockBufferFillDataBytes(with: 0, blockBuffer: block, offsetIntoDestination: 0, dataLength: length) == noErr
        else { return nil }
        var out: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block, formatDescription: description,
                                                             sampleCount: count, presentationTimeStamp: start,
                                                             packetDescriptions: nil, sampleBufferOut: &out)
        return out
    }
}

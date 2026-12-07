// The Phone source: camera -> blur on the phone -> Twitch, and recordings. Owner: Aryan.
//
// In plain words, every camera frame goes through FrameSink:
//   original frame ──> "original" encoder ──> original copy (Save a copy) or a data session (Record only)
//         └─> PhoneBlurPipeline (faces + text, fail-closed) ──> "stream" encoder ──> Twitch + blurred copy
//                                                         └─> "What viewers see" preview on screen
// Encoding uses the iPhone's hardware H.264 encoder, sending uses our small RTMPS client
// (no outside library). If the network is slow, frames are skipped, not queued.
// Sound: the microphone joins the camera session while streaming or saving a copy. SoundSink
// sends it to Twitch as AAC (AudioEncoder.swift) and into the saved copies, timed on the same
// clock as the video. "Sound" in ⚙︎ mutes it (silence is sent, so players don't stall).
// Record only stays silent: those clips are training data for the picture models.
//
// Modes:
//   Live on Twitch   anyone can watch (the app confirms first)
//   Private test     Twitch's bandwidth test: Twitch receives it, nobody can watch
//   Record only      no Twitch: saves the ORIGINAL video + a session log, for training data

import AVFoundation
import ImageIO
import os
import Vision
import SwiftUI

/// Twitch's ingest over RTMPS (encrypted) on port 443: the stream key isn't sent in the clear,
/// and networks that block RTMP's usual port 1935 (common on campus Wi-Fi) still let it through.
let twitchIngestURL = "rtmps://live.twitch.tv:443/app"

enum DirectState: Equatable {
    case idle, starting, live, failed(String)
    var label: String {
        switch self {
        case .idle: return "Not streaming"
        case .starting: return "Connecting"
        case .live: return "Streaming"
        case .failed: return "Error"
        }
    }
    var color: Color {
        switch self {
        case .idle: return .gray
        case .starting: return .orange
        case .live: return .green
        case .failed: return .red
        }
    }
    var isBusy: Bool { self == .starting || self == .live }
}

enum OutputMode: String, CaseIterable, Identifiable {
    case live, test, recordOnly
    var id: String { rawValue }
    var label: String {
        switch self {
        case .live: return "Live on Twitch"
        case .test: return "Private test"
        case .recordOnly: return "Record only"
        }
    }
}

/// Runs on the camera's queue for every frame. Holds what each frame should go to.
final class FrameSink {
    let blur = PhoneBlurPipeline()
    var onPreview: ((CGImage) -> Void)?
    var onSkipped: (() -> Void)?

    private let lock = NSLock()
    private var streamEncoder: H264Encoder?
    private var originalEncoder: H264Encoder?
    private var publisher: RTMPPublisher?
    private var startTime: CFTimeInterval = 0
    private var wantPreview = false
    private var count = 0
    /// Skip frames while more than this is waiting to be sent (about half a second of video),
    /// so a slow network never builds up a long delay. Set by DirectStreamer with the bitrate.
    private var maxQueuedBytes = DirectStreamer.bitRate / 8 / 2
    /// Guests left clear in the latest frame (for the "guest shown" note under the preview).
    private(set) var lastGuestsShown = 0

    func set(stream: H264Encoder?, original: H264Encoder?, publisher: RTMPPublisher?, start: CFTimeInterval) {
        lock.lock()
        streamEncoder = stream; originalEncoder = original; self.publisher = publisher; startTime = start
        lock.unlock()
    }

    func setPreview(_ on: Bool) { lock.lock(); wantPreview = on; lock.unlock() }
    func setMaxQueued(_ bytes: Int) { lock.lock(); maxQueuedBytes = bytes; lock.unlock() }

    func handle(_ image: CIImage) {
        guard let pixels = image.pixelBuffer else { return }
        lock.lock()
        let stream = streamEncoder, original = originalEncoder, publisher = publisher
        let start = startTime, preview = wantPreview, maxQueued = maxQueuedBytes
        lock.unlock()
        let ms = UInt32(max(0, (CACurrentMediaTime() - start) * 1000))

        original?.encode(pixels, timestampMs: ms)   // the unblurred copy, before any blur
        guard stream != nil || preview else { return }
        guard let out = blur.process(pixels) else { return }
        lastGuestsShown = out.guestsShown
        if let stream {
            // Slow network: more than ~0.5 s of video still waiting to go out. Skip this frame
            // instead of queueing it, so viewers never fall further behind.
            if let publisher, publisher.pendingBytes > maxQueued { onSkipped?() } else { stream.encode(out.buffer, timestampMs: ms) }
        }
        count += 1
        if preview && count % 2 == 0, let picture = blur.picture(out.image) { onPreview?(picture) }   // ~15 fps preview
    }
}

/// Runs on the camera's audio queue for every piece of mic sound (about 20 ms each).
final class SoundSink {
    private let lock = NSLock()
    private var encoder: AACEncoder?
    private var recorders: [StreamRecorder] = []
    private var startTime: CFTimeInterval = 0
    private var muted = false

    func set(encoder: AACEncoder?, recorders: [StreamRecorder], start: CFTimeInterval) {
        lock.lock(); self.encoder = encoder; self.recorders = recorders; startTime = start; lock.unlock()
    }
    func setMuted(_ on: Bool) { lock.lock(); muted = on; lock.unlock() }

    /// `heardAt`: when the sound was picked up (CACurrentMediaTime clock), so it lines up with the video.
    func handle(_ sample: CMSampleBuffer, heardAt: CFTimeInterval) {
        lock.lock()
        let encoder = encoder, recorders = recorders, start = startTime, muted = muted
        lock.unlock()
        guard start > 0 else { return }
        let seconds = heardAt - start
        guard seconds >= 0 else { return }   // from before the stream started
        encoder?.encode(sample, startMs: seconds * 1000, muted: muted)
        if !recorders.isEmpty, let timed = AudioSamples.retimed(sample, seconds: seconds, silent: muted) {
            for recorder in recorders { recorder.appendAudio(timed) }
        }
    }
}

@MainActor
final class DirectStreamer: ObservableObject {
    /// Twitch, except in the developer self-test (a test receiver on the Mac).
    private(set) var serverURL = twitchIngestURL
    @Published var mode: OutputMode = {
        if let saved = UserDefaults.standard.string(forKey: "outputMode"), let m = OutputMode(rawValue: saved) { return m }
        return (UserDefaults.standard.object(forKey: "testMode") as? Bool ?? false) ? .test : .live
    }() {
        didSet { if !developerRun { UserDefaults.standard.set(mode.rawValue, forKey: "outputMode") } }
    }
    var testMode: Bool { mode == .test }
    /// Also save the stream as video on the phone: blurred + original (off by default; deleted after 14 days).
    @Published var saveCopy = UserDefaults.standard.bool(forKey: "saveCopy") {
        didSet { if !developerRun { UserDefaults.standard.set(saveCopy, forKey: "saveCopy") } }
    }
    /// Microphone sound in the stream and saved copies (on by default). Off sends silence.
    @Published var soundOn = UserDefaults.standard.object(forKey: "soundOn") as? Bool ?? true {
        didSet {
            soundSink.setMuted(!soundOn)
            if !developerRun { UserDefaults.standard.set(soundOn, forKey: "soundOn") }
        }
    }
    /// Preview shows what viewers see (blurred) instead of the plain camera.
    @Published var showViewers = UserDefaults.standard.object(forKey: "showViewers") as? Bool ?? true {
        didSet { UserDefaults.standard.set(showViewers, forKey: "showViewers"); updateCameraUse() }
    }
    @Published private(set) var usingFrontCamera = false
    @Published private(set) var viewerImage: UIImage?
    @Published private(set) var blurInfo = ""
    /// True during a developer self-test: its settings are not saved, so the user's choices stay as they were.
    var developerRun = false
    @Published private(set) var keySet = StreamKey.isSet
    @Published private(set) var state: DirectState = .idle {
        didSet { if case let .failed(reason) = state { detail = reason } }   // always show why
    }
    @Published private(set) var detail = "Save your Twitch stream key, then go live."
    @Published private(set) var cameraReady = false

    let camera = PhoneCameraSource()
    let sink = FrameSink()
    let soundSink = SoundSink()
    /// Whether this stream has sound (false if microphone access is off).
    private var hasSound = false
    private var soundPieces = 0
    /// Called when a recording or data session has been finished (so the Recordings tab can refresh).
    var onRecordingSaved: (() -> Void)?

    /// Landscape 16:9, the usual shape for Twitch (both cameras; see FrameSources.swift).
    static let width = Int32(PhoneCameraSource.outputWidth), height = Int32(PhoneCameraSource.outputHeight)
    static let fps = 30, bitRate = 2_500_000
    /// The lowest the bitrate goes on a slow network (still watchable at 1280 x 720).
    static let minBitRate = 800_000
    /// The stream's bitrate right now: lowered when the network can't keep up, raised again when it can.
    private var bitRate = DirectStreamer.bitRate
    private var lastSkipped = 0, calmSeconds = 0, keyframes = 0
    /// Time from a camera frame to it being handed to the network (ms), for the delay readout.
    private let delays = DelayMeter()
    private var streamEncoder: H264Encoder?
    private var originalEncoder: H264Encoder?
    private var publisher: RTMPPublisher?
    private var blurredRecorder: StreamRecorder?
    private var originalRecorder: StreamRecorder?
    private var dataSession: (dir: URL, log: SessionLog)?
    private var flippedDuringSession = false
    private var phoneSourceActive = false
    private var startTime: CFTimeInterval = 0
    private var sent = 0, skipped = 0, bytes = 0
    private var statsTimer: Timer?
    /// For the developer self-test only: a stream name used instead of the Keychain key.
    private var selfTestName: String?

    init() {
        camera.onFrame = { [sink] image in sink.handle(image) }
        camera.onAudio = { [soundSink] sample, heardAt in soundSink.handle(sample, heardAt: heardAt) }
        soundSink.setMuted(!soundOn)
        sink.onPreview = { [weak self] picture in
            DispatchQueue.main.async { self?.viewerImage = UIImage(cgImage: picture) }
        }
        sink.onSkipped = { [weak self] in DispatchQueue.main.async { self?.skipped += 1 } }
    }

    func saveKey(_ key: String) {
        StreamKey.save(key.trimmingCharacters(in: .whitespacesAndNewlines))
        keySet = StreamKey.isSet
        detail = keySet ? "Stream key saved in this iPhone's Keychain." : "Stream key removed."
    }

    /// The Hide buttons: People -> faces (except guests); Text -> plates, street signs, building names.
    func setHide(_ hidden: Set<HideCategory>) {
        sink.blur.hideFaces = hidden.contains(.people)
        sink.blur.hideText = hidden.contains(.text)
    }

    /// Scanned guests: faces that match them are left clear (Phone source).
    func setGuests(_ guests: [GuestPrint]) {
        sink.blur.setGuests(guests)
        print("[GlassGuard] faceid: \(guests.count) guest(s) to recognize")
    }

    // MARK: - Camera

    func attachCamera() async {
        phoneSourceActive = true
        if !cameraReady {
            let ok = await withCheckedContinuation { done in camera.prepare { done.resume(returning: $0) } }
            cameraReady = ok
            if !ok {
                state = .failed(AVCaptureDevice.authorizationStatus(for: .video) == .authorized
                                ? "No camera found on this device."
                                : "Camera access is off. Turn it on in Settings > GlassGuard.")
                return
            }
        } else {
            camera.resume()
        }
        updateCameraUse()
        statsTimer?.invalidate()
        statsTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.updateStats() }
        }
    }

    func detachCamera() {
        phoneSourceActive = false
        camera.pause()
        updateCameraUse()
    }

    /// Back <-> front camera. Works mid-stream (and mid-recording).
    func flipCamera() {
        camera.flip { [weak self] position in
            self?.usingFrontCamera = position == .front
            if self?.state.isBusy == true { self?.flippedDuringSession = true }
        }
    }

    /// Frames flow (and get blurred) while streaming/recording, or for the "What viewers see" preview.
    private func updateCameraUse() {
        let preview = phoneSourceActive && showViewers
        sink.setPreview(preview)
        if state.isBusy || preview { camera.start(fps: Self.fps) } else { camera.stop() }
        if !preview { viewerImage = nil }
    }

    // MARK: - Live / Private test

    func start() async {
        guard !state.isBusy else { return }
        if mode == .recordOnly { return }   // Record only starts with startRecordOnly(...) (needs the session log)
        guard let key = selfTestName ?? StreamKey.read(), !key.isEmpty else {
            state = .failed("No stream key saved yet.")
            return
        }
        await attachCamera()
        guard cameraReady else { return }

        let publisher: RTMPPublisher
        do { publisher = try RTMPPublisher(url: serverURL) } catch {
            state = .failed(String(describing: error))
            return
        }
        state = .starting
        detail = "Connecting to Twitch…"
        // Sound: asks for microphone access the first time. Without it the stream is video only.
        let noMic = ProcessInfo.processInfo.arguments.contains("-glassguard-no-mic")   // developer A/B check
        let micAllowed = noMic ? false : await AVCaptureDevice.requestAccess(for: .audio)
        hasSound = micAllowed
        if !micAllowed { print("[GlassGuard] audio: microphone access is off: streaming video only") }
        let name = (testMode && selfTestName == nil) ? key + "?bandwidthtest=true" : key
        do {
            try await publisher.connectAndPublish(streamKey: name, width: Int(Self.width), height: Int(Self.height),
                                                  fps: Self.fps, bitRate: Self.bitRate,
                                                  audioSampleRate: micAllowed ? AVAudioSession.sharedInstance().sampleRate : nil)
        } catch {
            // The key is never part of these messages, but scrub it anyway to be safe.
            let text = String(describing: error).replacingOccurrences(of: key, with: "****")
            print("[GlassGuard] direct: failed: \(text)")
            publisher.close()
            state = .failed(text)
            return
        }
        publisher.onClosed = { [weak self] reason in
            Task { @MainActor in self?.connectionLost(reason) }
        }

        let stamp = Date()
        let blurredRecorder = saveCopy ? StreamRecorder(url: RecordingFiles.newFile(kind: "blurred", date: stamp), withAudio: micAllowed) : nil
        let originalRecorder = saveCopy ? StreamRecorder(url: RecordingFiles.newFile(kind: "original", date: stamp), withAudio: micAllowed) : nil
        bitRate = Self.bitRate; lastSkipped = 0; calmSeconds = 0
        sink.setMaxQueued(bitRate / 8 / 2)
        _ = delays.take()
        let streamStart = CACurrentMediaTime()   // frame times count from here (passed to begin)
        let delays = self.delays
        let stream = makeEncoder(lowLatency: true) { [weak self, weak publisher] frame in
            let captured = streamStart + Double(frame.timestampMs) / 1000
            publisher?.send(frame) { delays.add((CACurrentMediaTime() - captured) * 1000) }
            if frame.isKeyframe { Task { @MainActor in self?.keyframes += 1 } }
            blurredRecorder?.append(frame)
            Task { @MainActor in self?.sent += 1; self?.bytes += frame.data.count }
        }
        let original = originalRecorder.map { recorder in makeEncoder { frame in recorder.append(frame) } }
        self.publisher = publisher
        self.blurredRecorder = blurredRecorder
        self.originalRecorder = originalRecorder
        begin(stream: stream, original: original, publisher: publisher, start: streamStart)
        if micAllowed {
            let aac = AACEncoder()
            aac.onPacket = { [weak self, weak publisher, weak aac] packet in
                guard let config = aac?.config else { return }
                publisher?.sendAudio(packet, config: config)
                Task { @MainActor in self?.soundPieces += 1 }
            }
            soundSink.set(encoder: aac, recorders: [blurredRecorder, originalRecorder].compactMap { $0 }, start: streamStart)
            camera.setMicrophone(true)
        }
        print("[GlassGuard] direct: publishing (blurred on the phone)\(micAllowed ? (soundOn ? ", with sound" : ", sound muted") : ", no sound")")
    }

    // MARK: - Record only (data collection)

    func startRecordOnly(place: String, wearer: String, people: [String], notes: String) async {
        guard !state.isBusy else { return }
        await attachCamera()
        guard cameraReady else { return }
        let (dir, log) = DataSessions.start(place: place, wearer: wearer, people: people, notes: notes,
                                            camera: usingFrontCamera ? "front" : "back")
        let recorder = StreamRecorder(url: dir.appendingPathComponent("clip.mp4"))
        dataSession = (dir, log)
        originalRecorder = recorder
        let original = makeEncoder { [weak self] frame in
            recorder.append(frame)
            Task { @MainActor in self?.sent += 1; self?.bytes += frame.data.count }
        }
        begin(stream: nil, original: original, publisher: nil)
        print("[GlassGuard] record only: session \(log.session_id)")
    }

    // MARK: - Shared start / stop

    private func makeEncoder(lowLatency: Bool = false, _ onFrame: @escaping (H264Encoder.Frame) -> Void) -> H264Encoder {
        let encoder = H264Encoder(width: Self.width, height: Self.height, fps: Self.fps, bitRate: Self.bitRate, lowLatency: lowLatency)
        encoder.onFrame = onFrame
        return encoder
    }

    private func begin(stream: H264Encoder?, original: H264Encoder?, publisher: RTMPPublisher?,
                       start: CFTimeInterval = CACurrentMediaTime()) {
        streamEncoder = stream
        originalEncoder = original
        startTime = start
        sent = 0; skipped = 0; bytes = 0; keyframes = 0; soundPieces = 0
        flippedDuringSession = false
        sink.blur.resetStats()
        sink.set(stream: stream, original: original, publisher: publisher, start: startTime)
        state = .live
        updateCameraUse()
    }

    func stop() async {
        guard state.isBusy else { return }
        tearDown()
        state = .idle
        detail = mode == .recordOnly ? "Saved. Find it under Recordings › Data collection." : "Stopped."
    }

    private func tearDown() {
        sink.set(stream: nil, original: nil, publisher: nil, start: 0)
        soundSink.set(encoder: nil, recorders: [], start: 0)
        camera.setMicrophone(false)
        hasSound = false
        streamEncoder?.invalidate(); streamEncoder = nil
        originalEncoder?.invalidate(); originalEncoder = nil
        publisher?.close(); publisher = nil
        let camera = flippedDuringSession ? "both (flipped during the session)" : (usingFrontCamera ? "front" : "back")
        if let session = dataSession {
            DataSessions.finish(session.log, in: session.dir, camera: camera)
            dataSession = nil
        }
        for recorder in [blurredRecorder, originalRecorder].compactMap({ $0 }) {
            recorder.finish { [weak self] url in if url != nil { self?.onRecordingSaved?() } }
        }
        blurredRecorder = nil
        originalRecorder = nil
        state = .idle
        updateCameraUse()
    }

    private func connectionLost(_ reason: String) {
        guard state == .live else { return }
        print("[GlassGuard] direct: connection lost: \(reason)")
        tearDown()
        state = .failed("The connection dropped: \(reason)")
    }

    private func updateStats() {
        let b = sink.blur.stats()
        let what = [sink.blur.hideFaces ? "faces" : nil, sink.blur.hideText ? "text" : nil].compactMap { $0 }
        blurInfo = what.isEmpty ? "Nothing selected to hide"
            : "Blurring \(what.joined(separator: " & ")) on this phone · \(Int(b.p50.rounded())) ms per frame"
            + (sink.lastGuestsShown > 0 ? " · guest shown" : "")
        guard state == .live else { return }
        let seconds = max(1, CACurrentMediaTime() - startTime)
        let fps = Double(sent) / seconds
        let kbps = Double(bytes) * 8 / seconds / 1000
        let label: String
        switch mode {
        case .recordOnly: label = "Recording (original + session log)"
        case .test: label = selfTestName != nil ? "Self-test" : "Private test (nobody can watch)"
        case .live: label = selfTestName != nil ? "Self-test" : "LIVE on Twitch"
        }
        let delay = delays.take()
        if mode != .recordOnly { adaptBitRate() }
        detail = String(format: "%@ · %.0f fps · %.0f kbit/s", label, fps, kbps)
            + (mode != .recordOnly && delay.count > 0 ? " · phone delay \(Int(delay.p50)) ms" : "")
            + (mode != .recordOnly ? " · \(skipped) skipped" : "")
            + (mode != .recordOnly && saveCopy ? " · saving a copy" : "")
            + (mode == .recordOnly ? "" : !hasSound ? " · no sound (mic access off)" : soundOn ? "" : " · muted")
        if Int(seconds) % 5 == 0 || logDelays {
            let enc = streamEncoder?.takeTimes() ?? (p50: 0, p95: 0)
            let encMode = streamEncoder?.lowLatency == true ? "low-latency" : "normal"
            let queuedKB = (publisher?.pendingBytes ?? 0) / 1000
            let delayText = "phone delay p50 \(Int(delay.p50)) ms p95 \(Int(delay.p95)) ms"
            let encText = "\(keyframes) keyframes so far (encoder \(Int(enc.p50))/\(Int(enc.p95)) ms, \(encMode)), target \(bitRate / 1000) kbit/s, queued \(queuedKB) KB"
            let blurText = "blur p50 \(Int(b.p50)) ms, p95 \(Int(b.p95)) ms, \(b.frames) frames, \(b.failClosed) fully blurred, "
                + "faces found in \(b.withFaces), text in \(b.withText), guest shown in \(b.withGuests)"
            let soundText = mode == .recordOnly ? "" : " | sound: \(soundPieces) AAC pieces sent\(soundOn ? "" : " (muted)")"
            print("[GlassGuard] direct: \(detail) | \(delayText) \(encText) | \(blurText)\(soundText)")
        }
    }

    /// Logs the delay line every second (developer delay check).
    var logDelays = false

    /// Once a second: if frames had to be skipped or the send queue is filling up, the network
    /// can't keep up, so lower the bitrate (by 30%, down to 0.8 Mbit/s) rather than let a delay
    /// build. After 5 calm seconds, raise it again by 10% up to the normal 2.5 Mbit/s.
    private func adaptBitRate() {
        guard let streamEncoder else { return }
        let newSkips = skipped - lastSkipped
        lastSkipped = skipped
        let queued = publisher?.pendingBytes ?? 0
        var target = bitRate
        if newSkips > 0 || queued > bitRate / 8 / 4 {
            calmSeconds = 0
            target = max(Self.minBitRate, bitRate * 7 / 10)
        } else {
            calmSeconds += 1
            if calmSeconds >= 5 && bitRate < Self.bitRate { target = min(Self.bitRate, bitRate * 11 / 10); calmSeconds = 0 }
        }
        guard target != bitRate else { return }
        print("[GlassGuard] direct: network \(target < bitRate ? "slow" : "ok again") (\(newSkips) skipped, \(queued / 1000) KB queued): "
              + "bitrate \(bitRate / 1000) -> \(target / 1000) kbit/s")
        bitRate = target
        streamEncoder.setBitRate(target)
        sink.setMaxQueued(target / 8 / 2)
    }

    // MARK: - Developer tests

    /// Streams to a test receiver on the Mac instead of Twitch; the Keychain key is not used.
    func runSelfTest(url: String, name: String) async {
        selfTestName = name
        serverURL = url
        mode = .test
        print("[GlassGuard] direct: self-test to \(url) as \(name)")
        await start()
    }

    /// Twitch bandwidth-test stream (nobody can watch) with the key saved on the phone.
    func runTwitchTest(url: String) async {
        serverURL = url
        mode = .test
        print("[GlassGuard] direct: Twitch test stream, key saved on phone: \(keySet ? "yes" : "NO")")
        await start()
    }

    /// Record only, with a test session log.
    func runRecordOnlyTest() async {
        mode = .recordOnly
        await startRecordOnly(place: "Developer test", wearer: "self-test", people: [], notes: "automatic test")
    }

    /// Developer follow check: plays a still picture (a slide copied into the app's Documents) as a
    /// 10 s moving, slightly blurry, noisy "camera" clip through the LIVE blur (Text only), twice:
    /// first without following read building names (a reading's boxes last 1 s), then with it.
    /// `sign` is the sign's place in the picture (pixels, origin top-left); logs how many frames
    /// had it blurred.
    func runFollowCheck(path: String, sign: CGRect, glassesWidth: Double = 0.62, quick: Bool = false) {
        guard let source = CIImage(contentsOf: URL(fileURLWithPath: path)) else {
            print("[GlassGuard] follow check: can't open \(path)"); return
        }
        UIApplication.shared.isIdleTimerDisabled = true   // a locked phone slows the app right down
        let w = source.extent.width, h = source.extent.height
        let signBL = CGRect(x: sign.minX, y: h - sign.maxY, width: sign.width, height: sign.height)
        let context = CIContext()
        let noise = CIFilter(name: "CIRandomGenerator")!.outputImage!
        /// Frame n of a 30 fps test clip and where the sign's middle is in it. Hand-held camera: drifts,
        /// zooms a little, focus and light come and go, sensor noise. `glasses`: a 1440 x 1920 upright
        /// frame like a Meta glasses clip, the picture smaller (farther away) and the head turning.
        func clipFrame(_ n: Int, glasses: Bool) -> (image: CIImage, sign: CGRect, size: CGSize) {
            let t = Double(n) / 30
            let size = glasses ? CGSize(width: 1440, height: 1920) : CGSize(width: 1280, height: 720)
            let place: CGAffineTransform
            if glasses {
                let fit = 1440 * glassesWidth / w   // the picture this much of the frame wide: smaller is farther
                let zoom = 1 + 0.05 * sin(2 * .pi * t / 3)
                place = CGAffineTransform(translationX: -w / 2, y: -h / 2)
                    .concatenating(CGAffineTransform(scaleX: fit * zoom, y: fit * zoom))
                    .concatenating(CGAffineTransform(translationX: 720 + 330 * sin(2 * .pi * t / 4), y: 1000 + 80 * sin(2 * .pi * t / 2.6)))
            } else {
                let cropW = min(w, h * 16 / 9), cropH = cropW * 9 / 16
                let base = CGAffineTransform(translationX: -(w - cropW) / 2, y: -(h - cropH) / 2)
                    .concatenating(CGAffineTransform(scaleX: 1280 / cropW, y: 1280 / cropW))
                let zoom = 0.9 + 0.06 * sin(2 * .pi * t / 3)   // a bit farther away than the slide
                place = base.concatenating(CGAffineTransform(translationX: -640, y: -360)
                    .concatenating(CGAffineTransform(scaleX: zoom, y: zoom))
                    .concatenating(CGAffineTransform(translationX: 640 + 25 * sin(2 * .pi * t / 2.3), y: 360 + 15 * sin(2 * .pi * t / 1.7))))
            }
            let grain = noise.transformed(by: CGAffineTransform(translationX: CGFloat(n * 37 % 500), y: CGFloat(n * 91 % 500)))
                .applyingFilter("CIColorMatrix", parameters: ["inputRVector": CIVector(x: 0.08, y: 0, z: 0, w: 0),
                    "inputGVector": CIVector(x: 0, y: 0.08, z: 0, w: 0), "inputBVector": CIVector(x: 0, y: 0, z: 0.08, w: 0),
                    "inputBiasVector": CIVector(x: -0.04, y: -0.04, z: -0.04, w: 0)])
            let frameRect = CGRect(origin: .zero, size: size)
            let picture = glasses
                ? source.transformed(by: place).composited(over: CIImage(color: CIColor(red: 0.35, green: 0.38, blue: 0.36)))
                : source.transformed(by: place).clampedToExtent()
            let image = picture
                .applyingGaussianBlur(sigma: 0.6 + 1.4 * (0.5 + 0.5 * sin(2 * .pi * t / 1.3)))
                .applyingFilter("CIExposureAdjust", parameters: ["inputEV": 0.3 * sin(2 * .pi * t / 2.9)])
                .applyingFilter("CIAdditionCompositing", parameters: ["inputBackgroundImage": grain])
                .cropped(to: frameRect)
            let placed = signBL.applying(place)   // the middle of the sign as it is in this frame
            let target = placed.insetBy(dx: placed.width * 0.1, dy: placed.height * 0.1).intersection(frameRect)
            return (image, target, size)
        }
        func detail(_ image: CIImage, _ rect: CGRect) -> Int { Self.detail(image, rect, context: context) }
        func summary(_ blurred: [Bool?]) -> String { Self.summary(blurred) }

        DispatchQueue.global(qos: .userInitiated).async {
            // Live, on the landscape clip: without and with steady boxes.
            var pool: CVPixelBufferPool?
            CVPixelBufferPoolCreate(nil, nil, [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                                               kCVPixelBufferWidthKey as String: 1280, kCVPixelBufferHeightKey as String: 720,
                                               kCVPixelBufferIOSurfacePropertiesKey as String: [:]] as CFDictionary, &pool)
            for following in quick ? [] : [false, true] {   // quick: imports only
                let blur = PhoneBlurPipeline()
                blur.hideFaces = false; blur.hideText = true; blur.followTextOn = following
                var blurred: [Bool?] = []
                let start = CACurrentMediaTime()
                for n in 0..<300 { autoreleasepool {   // free each frame's pictures (this loop isn't the camera's)
                    let (frame, target, _) = clipFrame(n, glasses: false)
                    var buffer: CVPixelBuffer?
                    CVPixelBufferPoolCreatePixelBuffer(nil, pool!, &buffer)
                    guard let buffer else { return }
                    context.render(frame, to: buffer, bounds: CGRect(x: 0, y: 0, width: 1280, height: 720), colorSpace: CGColorSpaceCreateDeviceRGB())
                    guard let out = blur.process(buffer) else { return }
                    if target.width > 20, target.height > 20 {
                        // Both straight from their frame buffers, so they're compared the same way.
                        blurred.append(detail(CIImage(cvPixelBuffer: out.buffer), target) * 2 < detail(CIImage(cvPixelBuffer: buffer), target))
                    } else { blurred.append(nil) }
                    let wait = start + Double(n + 1) / 30 - CACurrentMediaTime()   // real time, like a camera
                    if wait > 0 { Thread.sleep(forTimeInterval: wait) }
                } }
                print("[GlassGuard] follow check (landscape clip, live, steady boxes \(following ? "ON" : "off (old)")): \(summary(blurred)); "
                      + "boxes seen only once (not blurred): \(blur.seenOnce); free memory \(os_proc_available_memory() / 1_000_000) MB")
            }
            // Imported: each clip written to a video file, imported the way the Import video screen does
            // it, and the result compared frame by frame with the file that went in.
            Task {
                for glasses in quick ? [true] : [false, true] {
                    let name = glasses ? "glasses clip (1440x1920, picture \(Int(glassesWidth * 100))% wide, head turns)" : "landscape clip"
                    let frames = glasses ? 240 : 300
                    do {
                        let size = clipFrame(0, glasses: glasses).size
                        let clip = FileManager.default.temporaryDirectory.appendingPathComponent("follow-check-\(UUID().uuidString).mp4")
                        try Self.writeClip(clip, size: size, frames: frames, context: context) { clipFrame($0, glasses: glasses).image }
                        defer { try? FileManager.default.removeItem(at: clip) }
                        for (way, join) in quick ? [("joined up", true)] : [("old: each frame on its own", false), ("joined up", true)] {
                            ImportBlur.joinFrames = join
                            let start = CACurrentMediaTime()
                            let out = try await ImportBlur.export(clip, guests: [], signsOnly: true)
                            let took = CACurrentMediaTime() - start
                            var blurred: [Bool?] = []
                            var covered = 0, counted = 0   // frames where a planned box covers the whole sign
                            var misses: [String] = []
                            let plan = ImportBlur.lastPlan
                            try Self.readTwo(clip, out) { n, input, output in
                                let target = clipFrame(n, glasses: glasses).sign
                                guard target.width > 12, target.height > 8 else { blurred.append(nil); return }
                                let was = detail(input, target), now = detail(output, target)
                                blurred.append(now * 2 < was)
                                if n < plan.count {
                                    counted += 1
                                    if plan[n].failed || plan[n].text.contains(where: { $0.contains(target) }) { covered += 1 }
                                }
                                // Where the boxes were in the first few frames the sign wasn't blurred.
                                if now * 2 >= was, misses.count < 6, n < plan.count {
                                    func r(_ b: CGRect) -> String { "x\(Int(b.minX))-\(Int(b.maxX)) y\(Int(b.minY))-\(Int(b.maxY))" }
                                    misses.append("frame \(n): detail \(was)->\(now), sign \(r(target)), boxes \(plan[n].text.map(r))")
                                }
                            }
                            if join { misses.forEach { print("[GlassGuard] follow check miss: \($0)") } }
                            try? FileManager.default.removeItem(at: out.deletingLastPathComponent())
                            print("[GlassGuard] follow check (\(name), import, \(way), \(String(format: "%.0f", took)) s): \(summary(blurred)); "
                                  + "a blur box covers the whole sign in \(covered) of \(counted) frames")
                        }
                    } catch {
                        print("[GlassGuard] follow check (\(name), import): failed: \(error)")
                    }
                }
                ImportBlur.joinFrames = true
                print("[GlassGuard] follow check: done")
            }
        }
    }

    /// Developer checks: fine detail in a patch, how far each pixel is from a softened copy. The blur
    /// wipes it out; colour processing and video compression alone don't.
    nonisolated static func detail(_ image: CIImage, _ rect: CGRect, context: CIContext) -> Int {
        let patch = image.cropped(to: rect)
        let soft = patch.clampedToExtent().applyingGaussianBlur(sigma: 2).cropped(to: rect)
        let diff = patch.applyingFilter("CIDifferenceBlendMode", parameters: ["inputBackgroundImage": soft])
            .applyingFilter("CIAreaAverage", parameters: ["inputExtent": CIVector(cgRect: rect)])
        var px = [UInt8](repeating: 0, count: 4)
        context.render(diff, toBitmap: &px, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBA8, colorSpace: nil)
        return Int(px[0]) + Int(px[1]) + Int(px[2])
    }

    /// Developer checks: "blurred in x of y frames (z%), n drop-outs". A drop-out is a stretch of
    /// unblurred frames between two blurred ones (the blur flickering off and back on).
    nonisolated static func summary(_ blurred: [Bool?], word: String = "sign") -> String {
        let seen = blurred.compactMap { $0 }
        let yes = seen.filter { $0 }.count
        var drops = 0, wasBlurred = false, gap = false
        for b in seen {
            if b { if wasBlurred && gap { drops += 1 }; wasBlurred = true; gap = false } else if wasBlurred { gap = true }
        }
        return "\(word) blurred in \(yes) of \(seen.count) frames (\(seen.isEmpty ? 0 : 100 * yes / seen.count)%), \(drops) drop-outs"
    }

    /// Developer check (-glassguard-guest-import-check): a guest and a stranger side by side in an
    /// imported clip. The guest is scanned from 5 photos of one person; the clip shows 8 other photos
    /// of them (a new one each second, drifting like a hand-held camera) next to a stranger's photos.
    /// The guest should stay clear all the way through, and the stranger blurred all the way through.
    func runGuestImportCheck(guestFolder: String, strangerFolder: String) {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        func photos(_ folder: String) -> [CGImage] {
            let dir = documents.appendingPathComponent(folder)
            let names = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.hasSuffix(".jpg") }.sorted()
            return names.compactMap { name in
                guard let source = CGImageSourceCreateWithURL(dir.appendingPathComponent(name) as CFURL, nil) else { return nil }
                return CGImageSourceCreateImageAtIndex(source, 0, nil)
            }
        }
        let guest = photos(guestFolder), stranger = photos(strangerFolder)
        guard guest.count >= 13, stranger.count >= 8 else {
            print("[GlassGuard] guest import check: need 13 guest and 8 stranger photos, have \(guest.count) and \(stranger.count)"); return
        }
        UIApplication.shared.isIdleTimerDisabled = true
        Task.detached {
            // The scan: a faceprint from each of the first 5 photos, as the Scan button makes them.
            var prints: [[Float]] = []
            for photo in guest.prefix(5) {
                let request = VNDetectFaceLandmarksRequest()
                try? VNImageRequestHandler(cgImage: photo).perform([request])
                if let face = request.results?.first, let print = FaceRecognizer.shared.faceprint(of: face, in: CIImage(cgImage: photo)) {
                    prints.append(print)
                }
            }
            print("[GlassGuard] guest import check: \(prints.count) of 5 scan photos gave a faceprint")
            let context = CIContext()
            let size = CGSize(width: 1280, height: 720), frames = 240
            /// Frame n: the guest on the left, the stranger on the right, and the middle of each face.
            /// `side`: how big each photo is drawn (smaller is farther away).
            func frame(_ n: Int, side: CGFloat) -> (image: CIImage, guest: CGRect, stranger: CGRect) {
                let t = Double(n) / 30, second = n / 30
                var picture = CIImage(color: CIColor(red: 0.42, green: 0.45, blue: 0.43)).cropped(to: CGRect(origin: .zero, size: size))
                var faces: [CGRect] = []
                for (photo, x0) in [(guest[5 + second % 8], 90.0), (stranger[second % stranger.count], 740.0 + (450 - side) / 2)] {
                    let x = x0 + 50 * sin(2 * .pi * t / 2.3), y = 135 + 30 * sin(2 * .pi * t / 1.7)
                    let scale = side / CGFloat(photo.width)
                    picture = CIImage(cgImage: photo).transformed(by: CGAffineTransform(scaleX: scale, y: scale)
                        .concatenating(CGAffineTransform(translationX: x, y: y))).composited(over: picture)
                    // LFW photos are centred on the face: the middle 30% of the photo is the face.
                    faces.append(CGRect(x: x + side * 0.35, y: y + side * 0.33, width: side * 0.3, height: side * 0.34))
                }
                let image = picture.applyingGaussianBlur(sigma: 0.5 + 0.8 * (0.5 + 0.5 * sin(2 * .pi * t / 1.3)))
                    .cropped(to: CGRect(origin: .zero, size: size))
                return (image, faces[0], faces[1])
            }
            for side: CGFloat in [450, 170] { do {
                let clip = FileManager.default.temporaryDirectory.appendingPathComponent("guest-check-\(UUID().uuidString).mp4")
                try Self.writeClip(clip, size: size, frames: frames, context: context) { frame($0, side: side).image }
                defer { try? FileManager.default.removeItem(at: clip) }
                for (way, join) in [("old: each frame on its own", false), ("whole clip", true)] {
                    ImportBlur.joinFrames = join
                    let start = CACurrentMediaTime()
                    let out = try await ImportBlur.export(clip, guests: [GuestPrint(number: 1, prints: prints)])
                    let took = CACurrentMediaTime() - start
                    var guestBlurred: [Bool?] = [], strangerBlurred: [Bool?] = []
                    let found = ImportBlur.lastFound, plan = ImportBlur.lastPlan
                    try Self.readTwo(clip, out) { n, input, output in
                        let f = frame(n, side: side)
                        if join, [45, 200].contains(n), n < found.count {
                            func r(_ b: CGRect) -> String { "x\(Int(b.minX))-\(Int(b.maxX)) y\(Int(b.minY))-\(Int(b.maxY))" }
                            print("[GlassGuard] guest import check frame \(n): guest at \(r(f.guest)), stranger at \(r(f.stranger)); found "
                                  + found[n].faces.indices.map { "\(r(found[n].faces[$0]))"
                                      + " guest \(found[n].faceGuest.count > $0 ? String(describing: found[n].faceGuest[$0]) : "-")" }.joined(separator: ", ")
                                  + "; blurred \(plan[n].faces.map(r))")
                        }
                        // Blurred = the middle of the face is inside a blur box the import drew (or the whole
                        // frame was blurred). Counting detail is fooled by soft photos (little detail to lose).
                        func covered(_ face: CGRect) -> Bool? {
                            guard n < plan.count else { return nil }
                            let middle = CGPoint(x: face.midX, y: face.midY)
                            return plan[n].failed || plan[n].faces.contains { $0.contains(middle) }
                        }
                        guestBlurred.append(covered(f.guest))
                        strangerBlurred.append(covered(f.stranger))
                    }
                    try? FileManager.default.removeItem(at: out.deletingLastPathComponent())
                    func perSecond(_ b: [Bool?]) -> String {
                        stride(from: 0, to: b.count, by: 30).map { s in String(b[s..<min(b.count, s + 30)].filter { $0 == true }.count) }
                            .joined(separator: " ")
                    }
                    print("[GlassGuard] guest import check (photos \(Int(side)) px, \(way), \(String(format: "%.0f", took)) s): "
                          + "\(Self.summary(guestBlurred, word: "GUEST")); \(Self.summary(strangerBlurred, word: "stranger")); "
                          + "frames blurred each second: guest \(perSecond(guestBlurred)), stranger \(perSecond(strangerBlurred))")
                }
            } catch {
                print("[GlassGuard] guest import check failed: \(error)")
            } }
            ImportBlur.joinFrames = true
            print("[GlassGuard] guest import check: done")
        }
    }

    /// Developer follow check: writes `frames` pictures as a 30 fps H.264 file (high quality).
    nonisolated static func writeClip(_ url: URL, size: CGSize, frames: Int, context: CIContext, frame: (Int) -> CIImage) throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: Int(size.width), AVVideoHeightKey: Int(size.height),
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 25_000_000]])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: Int(size.width), kCVPixelBufferHeightKey as String: Int(size.height)])
        writer.add(input)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)
        for n in 0..<frames {
            try autoreleasepool {
                while !input.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.005) }
                var buffer: CVPixelBuffer?
                guard let pool = adaptor.pixelBufferPool else { throw VideoImportError.frameRender }
                CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
                guard let buffer else { throw VideoImportError.frameRender }
                context.render(frame(n), to: buffer, bounds: CGRect(origin: .zero, size: size), colorSpace: CGColorSpaceCreateDeviceRGB())
                adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(n), timescale: 30))
            }
        }
        input.markAsFinished()
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        done.wait()
        guard writer.status == .completed else { throw writer.error ?? VideoImportError.exportFailed }
    }

    /// Developer follow check: steps through two videos together, frame by frame.
    nonisolated static func readTwo(_ a: URL, _ b: URL, each: (Int, CIImage, CIImage) -> Void) throws {
        func open(_ url: URL) throws -> (AVAssetReader, AVAssetReaderTrackOutput) {
            let asset = AVURLAsset(url: url)
            guard let track = asset.tracks(withMediaType: .video).first else { throw VideoImportError.unreadable }
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
            reader.add(output)
            reader.startReading()
            return (reader, output)
        }
        let (ra, oa) = try open(a), (rb, ob) = try open(b)
        var n = 0
        while true {
            let done: Bool = autoreleasepool {
                guard let sa = oa.copyNextSampleBuffer(), let sb = ob.copyNextSampleBuffer(),
                      let pa = CMSampleBufferGetImageBuffer(sa), let pb = CMSampleBufferGetImageBuffer(sb) else { return true }
                each(n, CIImage(cvPixelBuffer: pa), CIImage(cvPixelBuffer: pb))
                return false
            }
            if done { break }
            n += 1
        }
        ra.cancelReading(); rb.cancelReading()
    }

    /// Run a known picture through the same steps as camera frames (the camera's frame conversion,
    /// then the blur) and report which lines were read, what kind each is, and what got blurred.
    /// 7 lines plus one drawn plate should be blurred (plates, street signs, building names) and 5 left clear. Drawn
    /// twice: big (close) and small (far away).
    func runBlurSelfTest() {
        let lines: [(String, Bool)] = [
            ("ABC 1234", true), ("7XYZ123", true), ("MAIN ST", true), ("Baltimore Ave", true), ("I-95", true),
            ("McKeldin Library", true), ("VAN MUNCHING HALL", true),
            ("OPEN", false), ("COFFEE $3.50", false), ("HELLO WORLD", false), ("Sale 50% off", false), ("Terps 2026", false),
        ]
        sink.blur.hideText = true
        sink.blur.hideFaces = false
        sink.blur.logText = true
        defer { sink.blur.logText = false }
        for (name, fontSize) in [("big", CGFloat(64)), ("small", CGFloat(30))] {
            let size = CGSize(width: 1920, height: 1080)
            let format = UIGraphicsImageRendererFormat(); format.scale = 1
            let picture = UIGraphicsImageRenderer(size: size, format: format).image { ctx in
                UIColor(white: 0.3, alpha: 1).setFill(); ctx.fill(CGRect(origin: .zero, size: size))
                let font: [NSAttributedString.Key: Any] = [.font: UIFont.boldSystemFont(ofSize: fontSize), .foregroundColor: UIColor.white]
                for (n, line) in lines.enumerated() {   // two columns, six rows
                    let x = n < 7 ? size.width * 0.08 : size.width * 0.55
                    let y = size.height * 0.08 + CGFloat(n < 7 ? n : n - 7) * size.height * 0.13
                    (line.0 as NSString).draw(at: CGPoint(x: x, y: y), withAttributes: font)
                }
                // One drawn license plate (white plate, dark border, state name) for the plate detector.
                let plate = CGRect(x: size.width * 0.55, y: size.height * 0.74, width: fontSize * 5.2, height: fontSize * 2.6)
                UIColor.white.setFill(); UIBezierPath(roundedRect: plate, cornerRadius: fontSize * 0.25).fill()
                UIColor(white: 0.1, alpha: 1).setStroke()
                let border = UIBezierPath(roundedRect: plate.insetBy(dx: 3, dy: 3), cornerRadius: fontSize * 0.2); border.lineWidth = 3; border.stroke()
                let state: [NSAttributedString.Key: Any] = [.font: UIFont.boldSystemFont(ofSize: fontSize * 0.45), .foregroundColor: UIColor.systemRed]
                ("MARYLAND" as NSString).draw(at: CGPoint(x: plate.minX + fontSize * 1.4, y: plate.minY + fontSize * 0.15), withAttributes: state)
                let code: [NSAttributedString.Key: Any] = [.font: UIFont.monospacedSystemFont(ofSize: fontSize * 1.1, weight: .heavy), .foregroundColor: UIColor(white: 0.1, alpha: 1)]
                ("8KD 472" as NSString).draw(at: CGPoint(x: plate.minX + fontSize * 0.35, y: plate.minY + fontSize * 0.8), withAttributes: code)
            }
            guard let cg = picture.cgImage else { continue }
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, Int(size.width), Int(size.height), kCVPixelFormatType_32BGRA,
                                [kCVPixelBufferIOSurfacePropertiesKey as String: [:]] as CFDictionary, &buffer)
            guard let buffer else { continue }
            CIContext().render(CIImage(cgImage: cg), to: buffer)
            guard let frame = camera.landscapeFrame(buffer) else { continue }
            for _ in 0..<5 { _ = sink.blur.process(frame) }   // warm up
            var times: [Double] = []
            var last: PhoneBlurPipeline.Output?
            for _ in 0..<20 { last = sink.blur.process(frame); times.append(last?.ms ?? 0) }
            guard let out = last else { continue }
            print("[GlassGuard]   frame times: \(times.map { Int($0) })")
            times.sort()
            let read = sink.blur.lastLines.filter { $0.0 != "[plate detector]" }
            let plateBoxes = sink.blur.lastPlates
            let blurred = read.filter { $0.1.hide }.map(\.0)
            let expected = lines.filter(\.1).map(\.0) + ["8KD 472"]
            let allowed = expected + ["MARYLAND"]   // the plate's state name: blurring it too is fine
            // Compare ignoring case and the reader's usual I/1 mix-up ("I-95" read as "1-95").
            func same(_ a: String, _ b: String) -> Bool {
                func norm(_ x: String) -> String { x.uppercased().replacingOccurrences(of: "1-", with: "I-") }
                return norm(a) == norm(b)
            }
            let missed = expected.filter { e in !blurred.contains { same($0, e) } }
            let wrong = blurred.filter { b in !allowed.contains { same($0, b) } }
            print("[GlassGuard] text self-test (\(name), \(Int(fontSize)) px): read \(read.count) lines, blurred \(out.found), "
                  + "status \(out.status), \(Int(times[times.count / 2])) ms median / \(Int(times.last!)) ms max")
            for (line, kind) in read { print("[GlassGuard]   \(kind.hide ? "BLUR " : "clear") \"\(line)\" (\(kind.rawValue))") }
            print("[GlassGuard]   plate detector: \(plateBoxes) box(es) (1 drawn plate)")
            // How long Apple's slower, more careful reader takes on the same frame (for comparison).
            var accurateTimes: [Double] = []
            for _ in 0..<5 {
                let careful = VNRecognizeTextRequest()
                careful.recognitionLevel = .accurate
                careful.usesLanguageCorrection = false
                PhoneBlurPipeline.useCPU(careful)
                let t0 = CACurrentMediaTime()
                try? VNImageRequestHandler(cvPixelBuffer: frame, orientation: .up).perform([careful])
                accurateTimes.append((CACurrentMediaTime() - t0) * 1000)
            }
            accurateTimes.sort()
            print("[GlassGuard]   careful reader (CPU): \(Int(accurateTimes[2])) ms median, \(Int(accurateTimes.last!)) ms max")
            var plateTimes: [Double] = [], fastTimes: [Double] = []
            for _ in 0..<10 {
                let t0 = CACurrentMediaTime()
                _ = PlateDetector.shared.plates(in: CIImage(cvPixelBuffer: frame))
                plateTimes.append((CACurrentMediaTime() - t0) * 1000)
                let fast = VNRecognizeTextRequest(); fast.recognitionLevel = .fast; fast.usesLanguageCorrection = false
                let t1 = CACurrentMediaTime()
                try? VNImageRequestHandler(cvPixelBuffer: frame, orientation: .up).perform([fast])
                fastTimes.append((CACurrentMediaTime() - t1) * 1000)
            }
            plateTimes.sort(); fastTimes.sort()
            print("[GlassGuard]   plate detector alone: \(Int(plateTimes[5])) ms median | fast reader alone: \(Int(fastTimes[5])) ms median")
            if SignFinder.shared.available {
                // The trained model finds signs by how they look, not by reading: plain words drawn on
                // grey aren't signs to it, so only the boxes it found are listed (check signs live).
                print("[GlassGuard]   sign model mode: no lines are read; boxes above are the model's")
            } else {
                print("[GlassGuard]   should blur but didn't: \(missed.isEmpty ? "none" : missed.joined(separator: ", "))"
                      + " | blurred but shouldn't: \(wrong.isEmpty ? "none" : wrong.joined(separator: ", "))")
            }
        }
    }
}

/// Collects per-frame delays (ms) from any thread; the stats line reads and clears them each second.
final class DelayMeter {
    private let lock = NSLock()
    private var values: [Double] = []
    func add(_ ms: Double) { lock.lock(); values.append(ms); lock.unlock() }
    func take() -> (p50: Double, p95: Double, count: Int) {
        lock.lock(); let sorted = values.sorted(); values = []; lock.unlock()
        func pct(_ p: Double) -> Double { sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * p))] }
        return (pct(0.5), pct(0.95), sorted.count)
    }
}

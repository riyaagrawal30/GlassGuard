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

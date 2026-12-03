// The Phone source: camera -> blur on the phone -> Twitch, and recordings. Owner: Aryan.
//
// In plain words, every camera frame goes through FrameSink:
//   original frame ──> "original" encoder ──> original copy (Save a copy) or a data session (Record only)
//         └─> PhoneBlurPipeline (faces + text, fail-closed) ──> "stream" encoder ──> Twitch + blurred copy
//                                                         └─> "What viewers see" preview on screen
// Encoding uses the iPhone's hardware H.264 encoder, sending uses our small RTMPS client
// (no outside library). If the network is slow, frames are skipped, not queued.
// No sound yet (video only).
//
// Modes:
//   Live on Twitch   anyone can watch (the app confirms first)
//   Private test     Twitch's bandwidth test: Twitch receives it, nobody can watch
//   Record only      no Twitch: saves the ORIGINAL video + a session log, for training data

import AVFoundation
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
    /// Guests left clear in the latest frame (for the "guest shown" note under the preview).
    private(set) var lastGuestsShown = 0

    func set(stream: H264Encoder?, original: H264Encoder?, publisher: RTMPPublisher?, start: CFTimeInterval) {
        lock.lock()
        streamEncoder = stream; originalEncoder = original; self.publisher = publisher; startTime = start
        lock.unlock()
    }

    func setPreview(_ on: Bool) { lock.lock(); wantPreview = on; lock.unlock() }

    func handle(_ image: CIImage) {
        guard let pixels = image.pixelBuffer else { return }
        lock.lock()
        let stream = streamEncoder, original = originalEncoder, publisher = publisher
        let start = startTime, preview = wantPreview
        lock.unlock()
        let ms = UInt32(max(0, (CACurrentMediaTime() - start) * 1000))

        original?.encode(pixels, timestampMs: ms)   // the unblurred copy, before any blur
        guard stream != nil || preview else { return }
        guard let out = blur.process(pixels) else { return }
        lastGuestsShown = out.guestsShown
        if let stream {
            // Slow network: more than ~2 s of video still waiting to go out. Skip this frame
            // instead of queueing it, so viewers never fall further behind.
            if let publisher, publisher.pendingBytes > 750_000 { onSkipped?() } else { stream.encode(out.buffer, timestampMs: ms) }
        }
        count += 1
        if preview && count % 2 == 0, let picture = blur.picture(out.image) { onPreview?(picture) }   // ~15 fps preview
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
    /// Called when a recording or data session has been finished (so the Recordings tab can refresh).
    var onRecordingSaved: (() -> Void)?

    /// Landscape 16:9, the usual shape for Twitch (both cameras; see FrameSources.swift).
    static let width = Int32(PhoneCameraSource.outputWidth), height = Int32(PhoneCameraSource.outputHeight)
    static let fps = 30, bitRate = 2_500_000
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

    /// The Hide buttons: People -> faces; Text or Plates -> text regions (plates are text to Vision).
    func setHide(_ hidden: Set<HideCategory>) {
        sink.blur.hideFaces = hidden.contains(.people)
        sink.blur.hideText = hidden.contains(.text) || hidden.contains(.plates)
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
        let name = (testMode && selfTestName == nil) ? key + "?bandwidthtest=true" : key
        do {
            try await publisher.connectAndPublish(streamKey: name, width: Int(Self.width), height: Int(Self.height),
                                                  fps: Self.fps, bitRate: Self.bitRate)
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
        let blurredRecorder = saveCopy ? StreamRecorder(url: RecordingFiles.newFile(kind: "blurred", date: stamp)) : nil
        let originalRecorder = saveCopy ? StreamRecorder(url: RecordingFiles.newFile(kind: "original", date: stamp)) : nil
        let stream = makeEncoder { [weak self, weak publisher] frame in
            publisher?.send(frame)
            blurredRecorder?.append(frame)
            Task { @MainActor in self?.sent += 1; self?.bytes += frame.data.count }
        }
        let original = originalRecorder.map { recorder in makeEncoder { frame in recorder.append(frame) } }
        self.publisher = publisher
        self.blurredRecorder = blurredRecorder
        self.originalRecorder = originalRecorder
        begin(stream: stream, original: original, publisher: publisher)
        print("[GlassGuard] direct: publishing (blurred on the phone)")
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

    private func makeEncoder(_ onFrame: @escaping (H264Encoder.Frame) -> Void) -> H264Encoder {
        let encoder = H264Encoder(width: Self.width, height: Self.height, fps: Self.fps, bitRate: Self.bitRate)
        encoder.onFrame = onFrame
        return encoder
    }

    private func begin(stream: H264Encoder?, original: H264Encoder?, publisher: RTMPPublisher?) {
        streamEncoder = stream
        originalEncoder = original
        startTime = CACurrentMediaTime()
        sent = 0; skipped = 0; bytes = 0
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
        detail = String(format: "%@ · %.0f fps · %.0f kbit/s", label, fps, kbps)
            + (mode != .recordOnly ? " · \(skipped) skipped" : "")
            + (mode != .recordOnly && saveCopy ? " · saving a copy" : "")
        if Int(seconds) % 5 == 0 {
            print("[GlassGuard] direct: \(detail) | blur p50 \(Int(b.p50)) ms, p95 \(Int(b.p95)) ms, "
                  + "\(b.frames) frames, \(b.failClosed) fully blurred, faces found in \(b.withFaces), text in \(b.withText), guest shown in \(b.withGuests)")
        }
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

    /// Run known pictures (text like a street sign and a plate) through the same steps as camera
    /// frames: the camera's frame conversion, then the blur. Reports what was found.
    func runBlurSelfTest() {
        for (name, size) in [("wide 1920x1080", CGSize(width: 1920, height: 1080)),
                             ("upright 1080x1920", CGSize(width: 1080, height: 1920))] {
            let format = UIGraphicsImageRendererFormat(); format.scale = 1
            let picture = UIGraphicsImageRenderer(size: size, format: format).image { ctx in
                UIColor(white: 0.35, alpha: 1).setFill(); ctx.fill(CGRect(origin: .zero, size: size))
                let big: [NSAttributedString.Key: Any] = [.font: UIFont.boldSystemFont(ofSize: 90), .foregroundColor: UIColor.white]
                // Kept near the middle so it survives the strip cut from an upright picture.
                ("MAIN ST" as NSString).draw(at: CGPoint(x: size.width / 2 - 200, y: size.height / 2 - 140), withAttributes: big)
                ("ABC 1234" as NSString).draw(at: CGPoint(x: size.width / 2 - 220, y: size.height / 2 + 20), withAttributes: big)
            }
            guard let cg = picture.cgImage else { continue }
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, Int(size.width), Int(size.height), kCVPixelFormatType_32BGRA,
                                [kCVPixelBufferIOSurfacePropertiesKey as String: [:]] as CFDictionary, &buffer)
            guard let buffer else { continue }
            CIContext().render(CIImage(cgImage: cg), to: buffer)
            guard let frame = camera.landscapeFrame(buffer) else { continue }
            sink.blur.hideText = true
            for _ in 0..<5 { _ = sink.blur.process(frame) }   // warm up
            if let out = sink.blur.process(frame) {
                print("[GlassGuard] blur self-test (\(name) -> \(CVPixelBufferGetWidth(frame))x\(CVPixelBufferGetHeight(frame))): "
                      + "\(out.found) text box(es) found, \(out.boxes) blurred, status \(out.status), \(Int(out.ms)) ms "
                      + "(picture has 2 lines of text)")
            }
        }
    }
}

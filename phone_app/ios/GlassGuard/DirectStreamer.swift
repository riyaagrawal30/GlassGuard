// Streams the phone's camera straight to Twitch. No laptop. Owner: Aryan.
//
// In plain words: camera -> H264Encoder (the iPhone's video chip) -> RTMPPublisher -> Twitch.
// With "Save a copy" on, the same compressed frames also go to a StreamRecorder (an MP4 on the phone).
// This is what OBS does on the laptop, done on the phone with Apple's own frameworks
// (no outside library).
//
// NOTHING IS BLURRED HERE YET, and there is no sound yet (video only). This is the
// "can the phone stream on its own?" step; the detectors still run on the laptop.
//
// If the network is slow, frames are skipped (not queued), so the stream never falls behind.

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

@MainActor
final class DirectStreamer: ObservableObject {
    /// Twitch, except in the developer self-test (a test receiver on the Mac).
    private(set) var serverURL = twitchIngestURL
    /// false = LIVE on your Twitch channel (the default), true = private test (Twitch's
    /// bandwidth test: Twitch receives it, nobody can watch).
    @Published var testMode = UserDefaults.standard.object(forKey: "testMode") as? Bool ?? false {
        didSet { if !developerRun { UserDefaults.standard.set(testMode, forKey: "testMode") } }
    }
    /// Also save the stream as a video on the phone (off by default; deleted after 14 days).
    @Published var saveCopy = UserDefaults.standard.bool(forKey: "saveCopy") {
        didSet { if !developerRun { UserDefaults.standard.set(saveCopy, forKey: "saveCopy") } }
    }
    @Published private(set) var usingFrontCamera = false
    /// True during a developer self-test: its settings are not saved, so the user's choices stay as they were.
    var developerRun = false
    @Published private(set) var keySet = StreamKey.isSet
    @Published private(set) var state: DirectState = .idle {
        didSet { if case let .failed(reason) = state { detail = reason } }   // always show why
    }
    @Published private(set) var detail = "Save your Twitch stream key, then go live."
    @Published private(set) var cameraReady = false

    let camera = PhoneCameraSource()
    /// Called when a saved copy has been finished (so the Recordings tab can refresh).
    var onRecordingSaved: (() -> Void)?

    static let width: Int32 = 720, height: Int32 = 1280, fps = 30, bitRate = 2_500_000
    private var encoder: H264Encoder?
    private var publisher: RTMPPublisher?
    private var recorder: StreamRecorder?
    private var startTime: CFTimeInterval = 0
    private var sent = 0, skipped = 0, bytes = 0
    private var statsTimer: Timer?
    /// For the developer self-test only: a stream name used instead of the Keychain key.
    private var selfTestName: String?


    func saveKey(_ key: String) {
        StreamKey.save(key.trimmingCharacters(in: .whitespacesAndNewlines))
        keySet = StreamKey.isSet
        detail = keySet ? "Stream key saved in this iPhone's Keychain." : "Stream key removed."
    }

    // MARK: - Camera

    func attachCamera() async {
        if cameraReady { camera.resume(); return }
        let ok = await withCheckedContinuation { done in camera.prepare { done.resume(returning: $0) } }
        cameraReady = ok
        if !ok {
            state = .failed(AVCaptureDevice.authorizationStatus(for: .video) == .authorized
                            ? "No camera found on this device."
                            : "Camera access is off. Turn it on in Settings > GlassGuard.")
        }
    }

    func detachCamera() { camera.pause() }

    /// Back <-> front camera. Works mid-stream (and mid-recording).
    func flipCamera() {
        camera.flip { [weak self] position in self?.usingFrontCamera = position == .front }
    }

    // MARK: - Streaming

    func start() async {
        guard !state.isBusy else { return }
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
        detail = "Connecting to \(URLComponents(string: serverURL)?.host ?? serverURL)…"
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
            detail = text   // show the real reason on screen, not just "Error"
            return
        }

        let encoder = H264Encoder(width: Self.width, height: Self.height, fps: Self.fps, bitRate: Self.bitRate)
        let recorder = saveCopy ? StreamRecorder() : nil   // same frames, also saved on the phone
        self.recorder = recorder
        encoder.onFrame = { [weak self, weak publisher] frame in
            publisher?.send(frame)
            recorder?.append(frame)
            Task { @MainActor in self?.sent += 1; self?.bytes += frame.data.count }
        }
        publisher.onClosed = { [weak self] reason in
            Task { @MainActor in self?.connectionLost(reason) }
        }
        self.encoder = encoder
        self.publisher = publisher
        startTime = CACurrentMediaTime()
        sent = 0; skipped = 0; bytes = 0

        camera.onFrame = { [weak self, weak publisher, weak encoder] image in
            guard let pixels = image.pixelBuffer, let publisher, let encoder, let self else { return }
            // Slow network: more than ~2 s of video still waiting to go out. Skip this frame
            // instead of queueing it, so viewers never fall further behind.
            if publisher.pendingBytes > 750_000 {
                Task { @MainActor in self.skipped += 1 }
                return
            }
            let ms = UInt32((CACurrentMediaTime() - self.startTimeForCamera) * 1000)
            encoder.encode(pixels, timestampMs: ms)
        }
        startTimeForCamera = startTime
        camera.start(fps: Self.fps)

        state = .live
        print("[GlassGuard] direct: publishing")
        statsTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.updateStats() }
        }
    }

    /// Read from the camera's queue; written once before the camera starts.
    nonisolated(unsafe) private var startTimeForCamera: CFTimeInterval = 0

    func stop() async {
        guard state.isBusy else { return }
        tearDown()
        state = .idle
        detail = "Stopped."
    }

    /// Developer self-test, launched from the Mac with:
    ///   -glassguard-direct-selftest rtmp://<mac>:1935/live selftest
    /// Streams to a test receiver on the Mac instead of Twitch; the Keychain key is not used.
    func runSelfTest(url: String, name: String) async {
        selfTestName = name
        serverURL = url
        testMode = false
        print("[GlassGuard] direct: self-test to \(url) as \(name)")
        await start()
    }

    /// Developer check: Twitch bandwidth-test stream (nobody can watch) with the key saved on the phone.
    func runTwitchTest(url: String) async {
        serverURL = url
        testMode = true
        print("[GlassGuard] direct: Twitch test stream, key saved on phone: \(keySet ? "yes" : "NO")")
        await start()
    }

    private func updateStats() {
        guard state == .live else { return }
        let seconds = max(1, CACurrentMediaTime() - startTime)
        let fps = Double(sent) / seconds
        let kbps = Double(bytes) * 8 / seconds / 1000
        let mode = selfTestName != nil ? "Self-test" : (testMode ? "Test stream (nobody can watch)" : "LIVE on Twitch")
        detail = String(format: "%@ · %.0f fps · %.0f kbit/s · %d skipped", mode, fps, kbps, skipped)
            + (recorder != nil ? " · saving a copy" : "")
        if Int(seconds) % 5 == 0 { print("[GlassGuard] direct: \(detail)") }
    }

    private func connectionLost(_ reason: String) {
        guard state == .live else { return }
        print("[GlassGuard] direct: connection lost: \(reason)")
        tearDown()
        state = .failed("The connection dropped: \(reason)")
        detail = "Check the signal and the stream key, then press Start again."
    }

    private func tearDown() {
        statsTimer?.invalidate(); statsTimer = nil
        camera.stop()
        camera.onFrame = nil
        encoder?.invalidate(); encoder = nil
        publisher?.close(); publisher = nil
        if let recorder {
            self.recorder = nil
            recorder.finish { [weak self] url in
                if url != nil { self?.onRecordingSaved?() }
            }
        }
    }
}

/// The Direct screen's camera preview.
struct DirectPreview: View {
    @ObservedObject var streamer: DirectStreamer
    var body: some View {
        if streamer.cameraReady {
            CameraPreview(session: streamer.camera.session)
        } else {
            Text("Waiting for camera access…").foregroundStyle(.secondary)
        }
    }
}

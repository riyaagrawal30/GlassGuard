// Streams the phone's camera straight to Twitch or Kick. No laptop. Owner: Aryan.
//
// In plain words: camera -> H264Encoder (the iPhone's video chip) -> RTMPPublisher -> Twitch/Kick.
// This is what OBS does on the laptop, done on the phone with Apple's own frameworks
// (no outside library).
//
// NOTHING IS BLURRED HERE YET, and there is no sound yet (video only). This is the
// "can the phone stream on its own?" step; the detectors still run on the laptop.
//
// If the network is slow, frames are skipped (not queued), so the stream never falls behind.

import AVFoundation
import SwiftUI

enum StreamPlatform: String, CaseIterable, Identifiable {
    case twitch = "Twitch"
    case kick = "Kick"
    var id: String { rawValue }
    /// Twitch over RTMPS (encrypted) on port 443: the stream key isn't sent in the clear, and
    /// networks that block RTMP's usual port 1935 (common on campus Wi-Fi) still let it through.
    var defaultURL: String { self == .twitch ? "rtmps://live.twitch.tv:443/app" : "" }
    var urlHint: String { self == .twitch ? "rtmps://live.twitch.tv:443/app" : "Kick Stream URL (rtmps://…/app/)" }
}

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
    @Published var platform: StreamPlatform {
        didSet {
            UserDefaults.standard.set(platform.rawValue, forKey: "directPlatform")
            if serverURL.isEmpty || serverURL == oldValue.defaultURL { serverURL = platform.defaultURL }
        }
    }
    @Published var serverURL: String { didSet { UserDefaults.standard.set(serverURL, forKey: "directURL") } }
    @Published var testMode = true
    @Published private(set) var keySet = StreamKey.isSet
    @Published private(set) var state: DirectState = .idle {
        didSet { if case let .failed(reason) = state { detail = reason } }   // always show why
    }
    @Published private(set) var detail = "Save your stream key, then press Start. Test mode is on, so nobody can watch."
    @Published private(set) var cameraReady = false

    /// The Direct screen's own camera (the laptop screen's camera is paused while this one runs).
    let camera = PhoneCameraSource()

    static let width: Int32 = 720, height: Int32 = 1280, fps = 30, bitRate = 2_500_000
    private var encoder: H264Encoder?
    private var publisher: RTMPPublisher?
    private var startTime: CFTimeInterval = 0
    private var sent = 0, skipped = 0, bytes = 0
    private var statsTimer: Timer?
    /// For the developer self-test only: a stream name used instead of the Keychain key.
    private var selfTestName: String?

    init() {
        let saved = StreamPlatform(rawValue: UserDefaults.standard.string(forKey: "directPlatform") ?? "") ?? .twitch
        platform = saved
        let url = UserDefaults.standard.string(forKey: "directURL") ?? saved.defaultURL
        // Earlier builds defaulted to unencrypted rtmp:// for Twitch; move those to the RTMPS default.
        serverURL = url == "rtmp://live.twitch.tv/app" ? StreamPlatform.twitch.defaultURL : url
    }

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
        if !ok { state = .failed("Camera access is off. Turn it on in Settings > GlassGuard.") }
    }

    func detachCamera() { camera.pause() }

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
        let name = (testMode && platform == .twitch && selfTestName == nil) ? key + "?bandwidthtest=true" : key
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
        encoder.onFrame = { [weak self, weak publisher] frame in
            publisher?.send(frame)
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
    /// Streams to a test receiver on the Mac instead of Twitch/Kick; the Keychain key is not used.
    func runSelfTest(url: String, name: String) async {
        selfTestName = name
        serverURL = url
        testMode = false
        print("[GlassGuard] direct: self-test to \(url) as \(name)")
        await start()
    }

    /// Developer check: Twitch bandwidth-test stream (nobody can watch) with the key saved on the phone.
    func runTwitchTest(url: String) async {
        platform = .twitch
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
        let mode = selfTestName != nil ? "Self-test" : (testMode && platform == .twitch ? "Test stream (nobody can watch)" : "LIVE")
        detail = String(format: "%@ · %.0f fps · %.0f kbit/s · %d skipped", mode, fps, kbps, skipped)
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

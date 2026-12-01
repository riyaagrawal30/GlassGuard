// The app's brain. Owner: Aryan.
//
// In plain words: it picks a server (found by Bonjour, or typed in), and while "sending"
// it takes each picture from the frame source, shrinks it to the chosen quality, turns
// it into a JPEG, and hands it to the FrameSender. It also runs the PreviewReceiver so
// the phone can show "What viewers see". The screen (ContentView) only reads from here.

import AVFoundation
import CoreImage
import SwiftUI

enum SourceKind: String, CaseIterable, Identifiable {
    case phoneCamera = "Phone camera"
    case testPattern = "Test pattern"
    var id: String { rawValue }
}

enum ViewMode: String, CaseIterable, Identifiable {
    case camera = "My camera"
    case viewers = "What viewers see"
    var id: String { rawValue }
}

struct Quality: Hashable, Identifiable {
    let shortSide: Int
    let fps: Int
    var id: String { label }
    var label: String { "\(shortSide)p · \(fps) fps" }
    static let all = [Quality(shortSide: 480, fps: 15), Quality(shortSide: 720, fps: 15), Quality(shortSide: 720, fps: 30)]
}

final class RelayModel: ObservableObject {
    @Published var selected: FoundServer? { didSet { if oldValue != selected { serverChanged() } } }
    @Published var source: SourceKind = .phoneCamera
    @Published var quality = Quality.all[1]
    @Published var viewMode: ViewMode = .camera { didSet { updatePreview() } }

    @Published private(set) var sending = false
    @Published private(set) var connected = false
    @Published private(set) var status = "Not sending"
    @Published private(set) var sentFPS: Double = 0
    @Published private(set) var cameraReady = false
    @Published private(set) var viewerImage: UIImage?
    @Published private(set) var viewerDelayMs: Int?

    let finder = ServerFinder()
    let camera = PhoneCameraSource()
    let pattern = TestPatternSource()
    let hasCamera = AVCaptureDevice.default(for: .video) != nil

    private let sender = FrameSender()
    private let preview = PreviewReceiver()
    private let ciContext = CIContext()
    private var shortSide: CGFloat = 720
    private var sentTimes: [CFTimeInterval] = []
    private let manualKey = "manualServerAddress"

    init() {
        if !hasCamera { source = .testPattern }   // the simulator has no camera
        sender.onState = { [weak self] text, ok in
            DispatchQueue.main.async { self?.status = text; self?.connected = ok }
        }
        sender.onSent = { [weak self] in DispatchQueue.main.async { self?.countSent() } }
        preview.onImage = { [weak self] image, age in
            DispatchQueue.main.async {
                if self?.viewerImage == nil {
                    print("[GlassGuard] first blurred frame back from the server: " + (age < 0 ? "hold frame" : "\(age) ms behind"))
                }
                if age >= 0 && (self?.viewerDelayMs ?? -1) < 0 {
                    print("[GlassGuard] live blurred frames coming back, \(age) ms behind")
                }
                self?.viewerImage = image; self?.viewerDelayMs = age
            }
        }
        finder.onChange = { [weak self] servers in
            guard let self else { return }
            defer { self.runSelfTestIfAsked() }
            // Keep the user's choice (updated with its checked address) if it is still there;
            // otherwise pick the first server found.
            if let current = self.selected, current.isManual { return }
            if let current = self.selected, let same = servers.first(where: { $0.id == current.id }) {
                // If this one turned out unreachable but another answers, use that one instead.
                if same.reachable == false, let better = servers.first(where: { $0.reachable == true }) {
                    self.selected = better
                } else if same != current {
                    self.selected = same
                }
            } else {
                self.selected = servers.first ?? self.savedManualServer()
            }
        }
        finder.start()
        if selected == nil { selected = savedManualServer() }
        if hasCamera {
            camera.prepare { [weak self] ok in
                self?.cameraReady = ok
                if !ok { self?.status = "Camera access is off. Turn it on in Settings > GlassGuard." }
            }
        }
    }

    /// Developer check, only when launched from Xcode/devicectl with "-glassguard-selftest":
    /// as soon as the server answers, send the TEST PATTERN (never the camera) and show
    /// "What viewers see", so the whole path can be checked from the Mac's terminal.
    private var selfTestDone = false
    private func runSelfTestIfAsked() {
        guard !selfTestDone, ProcessInfo.processInfo.arguments.contains("-glassguard-selftest"),
              selected?.reachable == true, !sending else { return }
        selfTestDone = true
        print("[GlassGuard] self-test: sending the test pattern to \(selected?.host ?? "?")")
        source = .testPattern
        viewMode = .viewers
        start()
    }

    // MARK: - Sending

    func start() {
        guard let server = selected, let url = server.url("/ws/ingest") else {
            status = "No server yet. Start it on your Mac with: python -m server.app --lan"
            return
        }
        shortSide = CGFloat(quality.shortSide)
        sender.connect(url: url, fingerprint: server.fingerprint)
        let src = activeSource
        src.onFrame = { [weak self] image in self?.handle(image) }
        src.start(fps: quality.fps)
        sending = true
        UIApplication.shared.isIdleTimerDisabled = true   // keep the screen on while sending
    }

    func stop() {
        camera.stop()
        pattern.stop()
        sender.disconnect()
        sending = false
        connected = false
        sentFPS = 0
        status = "Not sending. Viewers see a blurred hold frame."
        UIApplication.shared.isIdleTimerDisabled = false
    }

    private var activeSource: FrameSource { source == .phoneCamera && hasCamera ? camera : pattern }

    /// Runs on the camera's background queue for every picture.
    private func handle(_ image: CIImage) {
        guard sender.canSend else { return }   // the network is busy: skip this frame, send a fresher one later
        let extent = image.extent
        let scale = min(1, shortSide / min(extent.width, extent.height))
        let small = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let jpeg = ciContext.jpegRepresentation(
            of: small, colorSpace: CGColorSpaceCreateDeviceRGB(),
            options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.6]) else { return }
        sender.send(jpeg)
    }

    private func countSent() {
        let now = CACurrentMediaTime()
        sentTimes.append(now)
        sentTimes.removeAll { now - $0 > 2 }
        sentFPS = Double(sentTimes.count) / 2
    }

    // MARK: - Server choice and preview

    func useManualAddress(_ text: String) {
        var cleaned = text.trimmingCharacters(in: .whitespaces)
        for prefix in ["https://", "http://", "wss://", "ws://"] where cleaned.hasPrefix(prefix) {
            cleaned.removeFirst(prefix.count)
        }
        cleaned = String(cleaned.split(separator: "/").first ?? "")
        guard !cleaned.isEmpty else { return }
        UserDefaults.standard.set(cleaned, forKey: manualKey)
        selected = savedManualServer()
    }

    private func savedManualServer() -> FoundServer? {
        guard let text = UserDefaults.standard.string(forKey: manualKey) else { return nil }
        var host = text
        var port = 8000
        if text.hasPrefix("["), let close = text.firstIndex(of: "]") {          // [IPv6]:port
            host = String(text[text.index(after: text.startIndex)..<close])
            port = Int(text[close...].dropFirst(2)) ?? 8000
        } else if text.filter({ $0 == ":" }).count == 1 {                        // IPv4:port
            let parts = text.split(separator: ":")
            host = String(parts[0])
            port = Int(parts[1]) ?? 8000
        }                                                                         // else: bare IPv4/IPv6, port 8000
        guard !host.isEmpty else { return nil }
        return FoundServer(id: "manual-\(text)", name: "\(host):\(port)", host: host, port: port, fingerprint: nil)
    }

    private func serverChanged() {
        if sending { stop(); start() }
        updatePreview()
    }

    private func updatePreview() {
        // Only pull blurred frames while that view is on screen, to save battery and Wi-Fi.
        if viewMode == .viewers, let server = selected, let url = server.url("/ws/preview") {
            preview.connect(url: url, fingerprint: server.fingerprint)
        } else {
            preview.disconnect()
            viewerImage = nil
            viewerDelayMs = nil
        }
    }
}

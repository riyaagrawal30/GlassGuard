// "Laptop webcam" as the source: the phone is the remote control. Owner: Aryan.
//
// In plain words: the laptop runs the GlassGuard server (python -m server.app --lan). Choosing
// "Laptop webcam" makes the phone find it on the Wi-Fi (Bonjour), then ask it to:
//   1. turn on the laptop's camera,           POST /api/source     {"camera": "webcam"}
//   2. save a copy, if switched on,           POST /api/recording  {"enabled": true}
//   3. stream to Twitch (blurred by the laptop), POST /api/stream/start {"test_mode": ...}
// The laptop blurs faces, plates and text and streams with the key in ITS .env, so the key
// never travels from the phone. The phone shows the laptop's blurred output ("What viewers see").

import SwiftUI

@MainActor
final class LaptopController: ObservableObject {
    @Published private(set) var server: FoundServer?
    @Published private(set) var keyOnLaptop: Bool?          // nil = don't know yet
    @Published private(set) var state: DirectState = .idle
    @Published private(set) var detail = "Start the GlassGuard server on the laptop with: python -m server.app --lan"
    @Published private(set) var preview: UIImage?
    @Published private(set) var previewDelayMs: Int?

    let finder = ServerFinder()
    private let previewSocket = PreviewReceiver()
    private var poller: Timer?
    private var active = false
    private var session: URLSession?
    private var trust: TrustDelegate?
    /// Developer self-test: use the laptop's moving test picture instead of its real camera.
    var useTestCamera = false

    init() {
        previewSocket.onImage = { [weak self] image, age in
            Task { @MainActor in self?.preview = image; self?.previewDelayMs = age }
        }
        finder.onChange = { [weak self] servers in
            Task { @MainActor in self?.pick(servers) }
        }
    }

    /// Called when "Laptop webcam" is chosen / unchosen.
    func activate() {
        active = true
        finder.start()
        pick(finder.servers)
        poller?.invalidate()
        poller = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.refreshStatus() }
        }
    }

    func deactivate() {
        active = false
        poller?.invalidate(); poller = nil
        previewSocket.disconnect()
        preview = nil
    }

    private func pick(_ servers: [FoundServer]) {
        let best = servers.first(where: { $0.reachable == true }) ?? servers.first
        guard best != server else { return }
        server = best
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 6
        trust = TrustDelegate(fingerprint: best?.fingerprint)
        session = URLSession(configuration: config, delegate: trust, delegateQueue: nil)
        if let best, best.reachable != false, active, let url = best.url("/ws/preview") {
            previewSocket.connect(url: url, fingerprint: best.fingerprint)
        }
        if let best, best.reachable == false {
            detail = "Found \(best.name), but this Wi-Fi blocks the phone from reaching it. Use your iPhone's hotspot."
        } else if best != nil, !state.isBusy {
            detail = "Ready. The laptop blurs faces, plates and text before anything reaches Twitch."
        }
    }

    // MARK: - Start / stop

    /// Send the "Hide" choices to the laptop's pipeline (its category switches).
    func applyHide(_ categories: [String: Bool]) async {
        guard server?.reachable != false, session != nil else { return }
        do {
            try await post("/api/settings", ["enabled": categories])
            print("[GlassGuard] laptop: hide settings sent \(categories.sorted { $0.key < $1.key })")
        } catch {
            print("[GlassGuard] laptop: couldn't send hide settings: \(error)")
        }
    }

    func start(testMode: Bool, saveCopy: Bool, hide: [String: Bool]) async {
        guard let server, server.reachable != false else {
            state = .failed("No laptop found. Start it with: python -m server.app --lan (same Wi-Fi or hotspot).")
            return
        }
        state = .starting
        detail = "Starting the laptop's camera…"
        do {
            try await post("/api/settings", ["enabled": hide])   // what to blur
            try await post("/api/source", ["camera": useTestCamera ? "test" : "webcam"])
            if saveCopy {
                detail = "Turning on recording on the laptop…"
                try await post("/api/recording", ["enabled": true])
            }
            detail = "Starting the Twitch stream from the laptop…"
            let result = try await post("/api/stream/start", ["test_mode": testMode])
            if (result["state"] as? String) == "error" {
                throw LaptopError.message(result["error"] as? String ?? "the laptop couldn't start streaming")
            }
            state = .live
            detail = (testMode ? "Test stream (nobody can watch)" : "LIVE on Twitch") + " · blurred by \(server.name)"
                + (saveCopy ? " · saving a copy on the laptop" : "")
            print("[GlassGuard] laptop: streaming via \(server.name), test mode \(testMode), save copy \(saveCopy)")
        } catch {
            print("[GlassGuard] laptop: failed: \(error)")
            _ = try? await post("/api/source", ["camera": "off"])
            _ = try? await post("/api/recording", ["enabled": false])
            state = .failed("Couldn't start on the laptop: \(error)")
        }
    }

    func stop() async {
        // Recording first, so the saved copy ends when the stream ends (stopping the
        // laptop's encoder can take a few seconds).
        _ = try? await post("/api/recording", ["enabled": false])
        _ = try? await post("/api/stream/stop", [:])
        _ = try? await post("/api/source", ["camera": "off"])
        state = .idle
        detail = "Stopped."
        print("[GlassGuard] laptop: stopped")
    }

    private func refreshStatus() async {
        guard active, let status = try? await get("/api/status") else { return }
        let stream = status["stream"] as? [String: Any] ?? [:]
        keyOnLaptop = stream["key_configured"] as? Bool
        if state == .live, let s = stream["state"] as? String, s == "error" || s == "stopped" {
            state = .failed("The laptop's stream stopped: \(stream["error"] as? String ?? s)")
        }
    }

    // MARK: - Talking to the laptop (HTTPS, certificate checked against the Bonjour fingerprint)

    enum LaptopError: Error, CustomStringConvertible {
        case message(String)
        var description: String { if case let .message(m) = self { return m }; return "error" }
    }

    @discardableResult
    private func post(_ path: String, _ body: [String: Any]) async throws -> [String: Any] {
        try await request(path, method: "POST", body: body)
    }

    private func get(_ path: String) async throws -> [String: Any] {
        try await request(path, method: "GET", body: nil)
    }

    private func request(_ path: String, method: String, body: [String: Any]?) async throws -> [String: Any] {
        guard let server, let url = server.url(path)?.absoluteString.replacingOccurrences(of: "wss://", with: "https://"),
              let session else { throw LaptopError.message("no laptop") }
        var req = URLRequest(url: URL(string: url)!)
        req.httpMethod = method
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, response) = try await session.data(for: req)
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
            throw LaptopError.message(json["error"] as? String ?? "HTTP \(http.statusCode)")
        }
        return json
    }
}

/// Accepts the laptop's self-made certificate only if it matches the announced fingerprint.
final class TrustDelegate: NSObject, URLSessionDelegate {
    let fingerprint: String?
    init(fingerprint: String?) { self.fingerprint = fingerprint }
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        ServerTrust.handle(challenge, expected: fingerprint, completionHandler)
    }
}

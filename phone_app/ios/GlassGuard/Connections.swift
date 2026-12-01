// The two connections the app keeps to the server. Owner: Aryan.
//
// FrameSender:     sends camera frames to /ws/ingest, one JPEG per message. The server
//                  answers "ok" for each frame; at most 2 frames are ever unanswered, so
//                  frames never pile up on a slow network (fresh frames are sent instead).
// PreviewReceiver: asks /ws/preview for "next" and gets the newest BLURRED frame back,
//                  so the phone can show exactly what viewers will see.
// ServerTrust:     accepts the server's self-made HTTPS certificate only if it matches the
//                  fingerprint the server announced over Bonjour. That is why the app,
//                  unlike the browser, never shows a certificate warning.

import CryptoKit
import Foundation
import UIKit

enum ServerTrust {
    static func handle(_ challenge: URLAuthenticationChallenge, expected: String?,
                       _ completion: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust,
              let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first else {
            completion(.performDefaultHandling, nil)
            return
        }
        let der = SecCertificateCopyData(leaf) as Data
        let fingerprint = SHA256.hash(data: der).map { String(format: "%02x", $0) }.joined()
        if expected == nil || expected == fingerprint {
            completion(.useCredential, URLCredential(trust: trust))
        } else {
            completion(.cancelAuthenticationChallenge, nil)   // someone else's certificate: refuse
        }
    }
}

/// Base class: one WebSocket that reconnects by itself while it is wanted.
class SocketClient: NSObject, URLSessionWebSocketDelegate {
    var onState: ((String, Bool) -> Void)?

    private(set) var task: URLSessionWebSocketTask?
    private var session: URLSession?
    private var url: URL?
    private var fingerprint: String?
    private var wanted = false

    func connect(url: URL, fingerprint: String?) {
        disconnect()
        self.url = url
        self.fingerprint = fingerprint
        wanted = true
        open()
    }

    func disconnect() {
        wanted = false
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        session?.invalidateAndCancel()
        session = nil
        didClose()
    }

    private func open() {
        guard wanted, let url else { return }
        session?.invalidateAndCancel()
        onState?("Connecting to the server…", false)
        let session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil)
        var request = URLRequest(url: url)
        request.timeoutInterval = 5   // give up after 5 s (not iOS's 60 s) so the reason shows quickly
        let task = session.webSocketTask(with: request)
        task.maximumMessageSize = 8 * 1024 * 1024
        self.session = session
        self.task = task
        task.resume()
        didStart(task)
    }

    /// Called by subclasses when the connection broke. Says why, then tries again after a second.
    func dropped(_ task: URLSessionWebSocketTask, error: Error? = nil) {
        guard task === self.task else { return }
        didClose()
        guard wanted else { return }
        let message = Self.explain(error, url: url, foundOnWiFi: fingerprint != nil)
        print("[GlassGuard] \(url?.path ?? ""): \(message) | \(error.map { String(describing: $0) } ?? "no error")")
        onState?(message, false)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.open() }
    }

    /// Turns a network error into a sentence that says what to check.
    /// foundOnWiFi: the server announced itself over Bonjour, so it IS running and nearby.
    static func explain(_ error: Error?, url: URL?, foundOnWiFi: Bool) -> String {
        let place = url.map { "\($0.host ?? "?"):\($0.port ?? 0)" } ?? "the server"
        guard let error = error as NSError? else { return "Lost the server, retrying…" }
        switch error.code {
        case NSURLErrorTimedOut where foundOnWiFi:
            // Seen on campus Wi-Fi: announcements get through, connections between devices don't.
            return "Your Mac was found, but this Wi-Fi blocks the phone from connecting to it (common on campus Wi-Fi). "
                + "Fix: turn on Personal Hotspot on this iPhone, join it from the Mac, then restart the server."
        case NSURLErrorTimedOut, NSURLErrorCannotConnectToHost, NSURLErrorCannotFindHost, NSURLErrorNetworkConnectionLost:
            return "Can't reach \(place). Is the server running with --lan? Is the phone on the same Wi-Fi as the Mac? "
                + "Campus Wi-Fi often blocks phones from reaching laptops: try your phone's hotspot."
        case NSURLErrorNotConnectedToInternet:
            return "The phone isn't allowed on the local network. Turn on Settings > Privacy & Security > Local Network > GlassGuard."
        case NSURLErrorCancelled, NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasUnknownRoot,
             NSURLErrorSecureConnectionFailed:
            return "\(place) answered, but its certificate doesn't match the one it announced. Restart the server, then the app."
        case NSURLErrorBadServerResponse:
            return "\(place) answered, but it isn't a GlassGuard server. Check the address and port."
        default:
            return "Can't connect to \(place): \(error.localizedDescription) (code \(error.code))."
        }
    }

    // Hooks for subclasses.
    func didStart(_ task: URLSessionWebSocketTask) {}
    func didOpen() {}
    func didClose() {}

    // URLSession delegate
    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        didOpen()
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        ServerTrust.handle(challenge, expected: fingerprint, completionHandler)
    }
}

final class FrameSender: SocketClient {
    var onSent: (() -> Void)?

    private let lock = NSLock()
    private var isOpen = false
    private var inFlight = 0
    private let maxInFlight = 2

    /// True when a new frame may be sent right now. Checked BEFORE encoding, to save battery.
    var canSend: Bool {
        lock.lock(); defer { lock.unlock() }
        return isOpen && inFlight < maxInFlight
    }

    func send(_ jpeg: Data) {
        guard let task else { return }
        lock.lock(); inFlight += 1; lock.unlock()
        task.send(.data(jpeg)) { [weak self] error in
            guard let self else { return }
            if error != nil {
                self.lock.lock(); self.inFlight = max(0, self.inFlight - 1); self.lock.unlock()
            } else {
                self.onSent?()
            }
        }
    }

    override func didStart(_ task: URLSessionWebSocketTask) { listen(task) }

    override func didOpen() {
        lock.lock(); isOpen = true; inFlight = 0; lock.unlock()
        onState?("Sending to GlassGuard", true)
    }

    override func didClose() {
        lock.lock(); isOpen = false; inFlight = 0; lock.unlock()
    }

    private func listen(_ task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .success:   // the server's "ok": one frame less on its way
                self.lock.lock(); self.inFlight = max(0, self.inFlight - 1); self.lock.unlock()
                self.listen(task)
            case .failure(let error):
                self.dropped(task, error: error)
            }
        }
    }
}

final class PreviewReceiver: SocketClient {
    /// The newest blurred frame and how old it was when the server sent it (ms), or -1 when on hold.
    var onImage: ((UIImage, Int) -> Void)?

    override func didStart(_ task: URLSessionWebSocketTask) { requestNext(task) }

    private func requestNext(_ task: URLSessionWebSocketTask) {
        task.send(.string("next")) { [weak self] error in
            guard let self else { return }
            if let error { self.dropped(task, error: error); return }
            self.readHeader(task)
        }
    }

    private func readHeader(_ task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            guard let self else { return }
            if case let .failure(error) = result { self.dropped(task, error: error); return }
            guard case let .success(.string(text)) = result,
                  let header = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
                self.dropped(task); return
            }
            if header["empty"] != nil {   // no camera frame on the server yet: ask again soon
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.requestNext(task) }
                return
            }
            // A "missing" frame is the server's blurred hold frame (no camera frames coming in).
            // Its age only says how long the camera has been gone, so report -1 = "on hold".
            let onHold = (header["status"] as? String) == "missing"
            let age = onHold ? -1 : (header["age_ms"] as? Int ?? 0)
            self.readImage(task, age: age)
        }
    }

    private func readImage(_ task: URLSessionWebSocketTask, age: Int) {
        task.receive { [weak self] result in
            guard let self else { return }
            if case let .failure(error) = result { self.dropped(task, error: error); return }
            guard case let .success(.data(data)) = result else { self.dropped(task); return }
            if let image = UIImage(data: data) { self.onImage?(image, age) }
            self.requestNext(task)   // only ask for the next frame after this one arrived
        }
    }
}

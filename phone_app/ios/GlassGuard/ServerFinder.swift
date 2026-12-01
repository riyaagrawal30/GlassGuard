// Finds GlassGuard servers on the same Wi-Fi, so nobody has to type an address.
// Owner: Streaming and glasses lead (Aryan).
//
// In plain words: when the server runs with --lan, the Mac announces itself on the
// network with Bonjour (the same thing AirPrint uses), together with a few facts:
// its addresses, port, and a fingerprint of its HTTPS certificate. This file listens
// for those announcements, then quickly tries each address (IPv4 and IPv6) and keeps
// the first one the phone can actually reach.

import Foundation
import Network

struct FoundServer: Identifiable, Hashable {
    let id: String
    let name: String
    /// The address to use: the first announced address that answered (or the first one).
    let host: String
    let port: Int
    /// SHA-256 of the server's certificate. The app only trusts a server whose certificate
    /// matches it. nil for an address typed in by hand (then any certificate is accepted).
    let fingerprint: String?
    /// nil = still checking, true = the phone can reach it, false = found but unreachable.
    var reachable: Bool? = nil
    var isManual: Bool { fingerprint == nil }

    func url(_ path: String) -> URL? {
        let h = host.contains(":") ? "[\(host)]" : host   // IPv6 goes in brackets
        return URL(string: "wss://\(h):\(port)\(path)")
    }
}

final class ServerFinder: ObservableObject {
    @Published private(set) var servers: [FoundServer] = []
    @Published private(set) var state = "Looking for GlassGuard on this Wi-Fi…"
    var onChange: (([FoundServer]) -> Void)?

    private var browser: NWBrowser?
    private var checked: [String: FoundServer] = [:]   // key: name + addresses + fingerprint

    func start() {
        guard browser == nil else { return }
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: "_glassguard._tcp", domain: nil), using: NWParameters())
        browser.stateUpdateHandler = { [weak self] newState in
            print("[GlassGuard] Bonjour search: \(newState)")
            switch newState {
            case .waiting, .failed:
                self?.state = "Can't search the Wi-Fi. Allow Local Network for GlassGuard in Settings > Privacy & Security."
            case .ready:
                self?.state = "Looking for GlassGuard on this Wi-Fi… (start the server with --lan)"
            default:
                break
            }
        }
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            self?.update(results)
        }
        browser.start(queue: .main)
        self.browser = browser
    }

    private func update(_ results: Set<NWBrowser.Result>) {
        var current: [FoundServer] = []
        for result in results {
            guard case let .service(name, _, _, _) = result.endpoint,
                  case let .bonjour(txt) = result.metadata,
                  let port = Int(txt["port"] ?? "") else { continue }
            // "ips" lists every address (newer servers); "ip" is the first one (older servers).
            let hosts = (txt["ips"] ?? txt["ip"] ?? "").split(separator: ",").map(String.init).filter { !$0.isEmpty }
            guard !hosts.isEmpty else { continue }
            let key = "\(name)|\(hosts.joined(separator: ","))|\(txt["sha256"] ?? "")"
            if let known = checked[key] {
                current.append(known)
                continue
            }
            let fresh = FoundServer(id: name, name: name, host: hosts[0], port: port, fingerprint: txt["sha256"])
            checked[key] = fresh
            current.append(fresh)
            print("[GlassGuard] Bonjour found \(name), addresses \(hosts), checking which one answers…")
            AddressCheck.firstReachable(hosts, port: port) { [weak self] host in
                guard let self else { return }
                let checkedServer = FoundServer(id: name, name: name, host: host ?? hosts[0], port: port,
                                                fingerprint: txt["sha256"], reachable: host != nil)
                print("[GlassGuard] \(name): " + (host.map { "reachable at \($0)" } ?? "NO address answered"))
                self.checked[key] = checkedServer
                self.servers = self.servers.map { $0.id == name ? checkedServer : $0 }
                self.onChange?(self.servers)
            }
        }
        servers = current.sorted { $0.name < $1.name }
        onChange?(servers)
    }
}

/// Tries to open a plain connection to each address at once; reports the first that answers.
enum AddressCheck {
    static func firstReachable(_ hosts: [String], port: Int, timeout: TimeInterval = 3,
                               done: @escaping (String?) -> Void) {
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(port)) else { done(nil); return }
        var finished = false
        var failed = Set<String>()
        var connections: [NWConnection] = []
        func finish(_ host: String?) {
            guard !finished else { return }
            finished = true
            connections.forEach { $0.cancel() }
            done(host)
        }
        for host in hosts {
            let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    finish(host)
                case .failed, .waiting:
                    connection.cancel()
                    failed.insert(host)
                    if failed.count == Set(hosts).count { finish(nil) }
                default:
                    break
                }
            }
            connections.append(connection)
            connection.start(queue: .main)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { finish(nil) }
    }
}

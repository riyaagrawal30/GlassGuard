// A minimal RTMP(S) client that publishes H.264 video and AAC sound. Owner: Aryan.
//
// In plain words: RTMP is the protocol OBS uses to send video to Twitch and Kick. This file
// speaks just enough of it to publish a stream, using Apple's own networking (no extra library):
//   1. Connect (plain TCP for rtmp://, encrypted TLS for rtmps://).
//   2. Handshake: exchange two fixed-size "hello" packets with the server.
//   3. Commands: "connect" to the app (e.g. Twitch's "app"), "createStream", then "publish"
//      with the stream key, and wait for the server to answer NetStream.Publish.Start.
//   4. Video: send the decoder setup (SPS/PPS) once, then every compressed frame, each cut
//      into chunks of up to 4096 bytes.
//   5. Sound: send the AAC setup (2 bytes) once, then every AAC frame, on its own channel.
// Commands are encoded in AMF0, a small binary format (numbers, strings, objects).
// The stream key is never printed: errors are reported without it.

import Foundation
import Network

enum RTMPError: Error, CustomStringConvertible {
    case badURL, unreachable(String), rejected(String), closed(String), timeout(String)
    var description: String {
        switch self {
        case .badURL: return "The server address must look like rtmp://host/app or rtmps://host/app."
        case .unreachable(let s): return "Can't reach the server (\(s))."
        case .rejected(let s): return "The server refused the stream (\(s)). Check the stream key."
        case .closed(let s): return "The connection closed (\(s))."
        case .timeout(let s): return "No answer from the server while \(s)."
        }
    }
}

final class RTMPPublisher {
    /// Called once if the connection ends while streaming (with a reason).
    var onClosed: ((String) -> Void)?

    private let connection: NWConnection
    private let app: String
    private let tcUrl: String
    private let queue = DispatchQueue(label: "glassguard.rtmp")
    private let writeLock = NSLock()
    private let countLock = NSLock()
    private var pending = 0
    private var outChunkSize = 128
    private var inChunkSize = 128
    private var inBuffer = Data()
    private var inStates: [UInt32: InState] = [:]
    private var streamID: UInt32 = 0
    private var sentHeaderFor: Data?
    private var closedReported = false

    /// Bytes handed to the network but not yet sent. Used to skip frames on a slow link.
    var pendingBytes: Int { countLock.lock(); defer { countLock.unlock() }; return pending }

    init(url: String) throws {
        guard var parts = URLComponents(string: url.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = parts.scheme?.lowercased(), scheme == "rtmp" || scheme == "rtmps",
              let rawHost = parts.host, !rawHost.isEmpty else { throw RTMPError.badURL }
        let tls = scheme == "rtmps"
        let host = rawHost.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        let port = parts.port ?? (tls ? 443 : 1935)
        app = parts.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        parts.path = "/" + app
        tcUrl = parts.string ?? url
        // Send small packets right away instead of waiting to bundle them (TCP "no delay").
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let params = tls ? NWParameters(tls: NWProtocolTLS.Options(), tcp: tcp) : NWParameters(tls: nil, tcp: tcp)
        connection = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: UInt16(port))!, using: params)
        target = "\(scheme)://\(host):\(port) app=\(app)"
    }

    private let target: String
    private var secret = ""   // the stream key, only used to scrub it out of log lines

    /// Step-by-step log for debugging. Never contains the stream key.
    private func log(_ text: String) {
        let safe = secret.isEmpty ? text : text.replacingOccurrences(of: secret, with: "****")
        print("[GlassGuard] rtmp: \(safe)")
    }

    // MARK: - Connect and publish

    func connectAndPublish(streamKey: String, width: Int, height: Int, fps: Int, bitRate: Int,
                           audioSampleRate: Double? = nil) async throws {
        secret = streamKey.components(separatedBy: "?").first ?? streamKey
        log("connecting to \(target)")
        try await waitUntilReady()
        log("connected, starting handshake")

        // Handshake: C0 (version 3) + C1 (1536 bytes), read S0+S1+S2, answer C2 = copy of S1.
        var c1 = Data(count: 8)
        c1.append(Data((0..<1528).map { _ in UInt8.random(in: 0...255) }))
        send(Data([3]) + c1)
        // Time limit: a server (or a network in between) that accepts the connection but never
        // answers would otherwise leave the app waiting forever.
        let s = try await withTimeout(10, "doing the handshake") {
            try await self.read(1 + 1536 + 1536, while: "doing the handshake")
        }
        send(s.subdata(in: 1..<1537))
        log("handshake done (server version \(s[0]))")

        // Bigger chunks = less overhead for video.
        writeMessage(csid: 2, type: 1, streamID: 0, timestamp: 0, payload: Data.be32(4096))
        outChunkSize = 4096

        writeCommand(csid: 3, ["connect", 1, AMF0.Object([("app", app), ("type", "nonprivate"),
                                                         ("flashVer", "FMLE/3.0 (compatible; GlassGuard)"),
                                                         ("tcUrl", tcUrl)])])
        _ = try await waitForCommand("connecting") { $0.first as? String == "_result" && $0.number(1) == 1 }

        writeCommand(csid: 3, ["releaseStream", 2, nil, streamKey])
        writeCommand(csid: 3, ["FCPublish", 3, nil, streamKey])
        writeCommand(csid: 3, ["createStream", 4, nil])
        let created = try await waitForCommand("creating the stream") { $0.first as? String == "_result" && $0.number(1) == 4 }
        streamID = UInt32(created.number(3) ?? 1)

        writeCommand(csid: 4, streamID: streamID, ["publish", 5, nil, streamKey, "live"])
        _ = try await waitForCommand("starting to publish") { values in
            values.first as? String == "onStatus" && (values.object(3)?["code"] as? String) == "NetStream.Publish.Start"
        }

        // Tell the server what is coming.
        var fields: [(String, Any?)] = [("width", Double(width)), ("height", Double(height)), ("framerate", Double(fps)),
                                        ("videodatarate", Double(bitRate / 1000)), ("videocodecid", 7.0)]
        if let audioSampleRate {   // AAC (codec 10), 16-bit stereo
            fields += [("audiodatarate", Double(AACEncoder.bitRate / 1000)), ("audiosamplerate", audioSampleRate),
                       ("audiosamplesize", 16.0), ("stereo", true), ("audiocodecid", 10.0)]
        }
        fields.append(("encoder", "GlassGuard iPhone"))
        let meta = AMF0.ECMAArray(fields)
        writeMessage(csid: 5, type: 18, streamID: streamID, timestamp: 0,
                     payload: AMF0.encode(["@setDataFrame", "onMetaData", meta]))

        Task { await self.keepReading() }   // answer pings, notice errors and disconnects
    }

    // MARK: - Video

    /// `onSent` runs once the frame has been handed to the network (to measure the delay).
    func send(_ frame: H264Encoder.Frame, onSent: (() -> Void)? = nil) {
        if frame.isKeyframe, let sps = frame.sps, let pps = frame.pps, sentHeaderFor != sps + pps {
            // AVC decoder configuration record: tells the viewer's decoder how to read the frames.
            var record = Data([1, sps[1], sps[2], sps[3], 0xFF, 0xE1])
            record.append(Data.be16(sps.count)); record.append(sps)
            record.append(1); record.append(Data.be16(pps.count)); record.append(pps)
            writeMessage(csid: 6, type: 9, streamID: streamID, timestamp: frame.timestampMs,
                         payload: Data([0x17, 0, 0, 0, 0]) + record)
            sentHeaderFor = sps + pps
        }
        guard sentHeaderFor != nil else { return }   // can't send frames before the setup
        let tag = Data([frame.isKeyframe ? 0x17 : 0x27, 1, 0, 0, 0])   // H.264, frame type, "NAL units", no reordering
        writeMessage(csid: 6, type: 9, streamID: streamID, timestamp: frame.timestampMs, payload: tag + frame.data, onSent: onSent)
    }

    // MARK: - Sound

    private var sentAudioHeader = false   // only touched on the audio queue

    /// One AAC frame. The first call also sends the AAC setup (`config`, 2 bytes) so players can decode.
    func sendAudio(_ packet: AACEncoder.Packet, config: Data) {
        guard streamID != 0 else { return }
        if !sentAudioHeader {
            writeMessage(csid: 7, type: 8, streamID: streamID, timestamp: packet.timestampMs,
                         payload: Data([0xAF, 0]) + config)   // AAC, 44 kHz flag, 16-bit, stereo; "setup"
            sentAudioHeader = true
        }
        writeMessage(csid: 7, type: 8, streamID: streamID, timestamp: packet.timestampMs, payload: Data([0xAF, 1]) + packet.data)
    }

    func close() {
        closedReported = true
        if streamID != 0 { writeCommand(csid: 3, ["deleteStream", 6, nil, Double(streamID)]) }
        queue.asyncAfter(deadline: .now() + 0.2) { self.connection.cancel() }
    }

    // MARK: - Writing

    private func writeCommand(csid: UInt8, streamID: UInt32 = 0, _ values: [Any?]) {
        writeMessage(csid: csid, type: 20, streamID: streamID, timestamp: 0, payload: AMF0.encode(values))
    }

    /// One RTMP message, cut into chunks: a full header first, then 1-byte "continued" headers.
    private func writeMessage(csid: UInt8, type: UInt8, streamID: UInt32, timestamp: UInt32, payload: Data,
                              onSent: (() -> Void)? = nil) {
        writeLock.lock(); defer { writeLock.unlock() }
        let extended = timestamp >= 0xFFFFFF
        var out = Data([csid & 0x3F])
        out.append(Data.be24(extended ? 0xFFFFFF : timestamp))
        out.append(Data.be24(UInt32(payload.count)))
        out.append(type)
        out.append(Data.le32(streamID))
        if extended { out.append(Data.be32(timestamp)) }
        var offset = 0
        while offset < payload.count {
            if offset > 0 {
                out.append(0xC0 | (csid & 0x3F))
                if extended { out.append(Data.be32(timestamp)) }
            }
            let n = min(outChunkSize, payload.count - offset)
            out.append(payload[payload.startIndex + offset ..< payload.startIndex + offset + n])
            offset += n
        }
        send(out, onSent: onSent)
    }

    private func send(_ data: Data, onSent: (() -> Void)? = nil) {
        countLock.lock(); pending += data.count; countLock.unlock()
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            self.countLock.lock(); self.pending -= data.count; self.countLock.unlock()
            if error == nil { onSent?() }
            if let error { self.reportClosed("sending failed: \(error.localizedDescription)") }
        })
    }

    // MARK: - Reading

    private func waitUntilReady() async throws {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            var finished = false
            let finish = { (result: Result<Void, Error>) in
                guard !finished else { return }
                finished = true
                done.resume(with: result)
            }
            connection.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready: finish(.success(()))
                case .waiting(let e), .failed(let e):
                    // Before "ready" this is a failed connect; after, the stream dropped.
                    if finished { self?.reportClosed(e.localizedDescription) }
                    else { finish(.failure(RTMPError.unreachable(e.localizedDescription))) }
                case .cancelled:
                    if finished { self?.reportClosed("connection closed") }
                    else { finish(.failure(RTMPError.closed("cancelled"))) }
                default: break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 8) { finish(.failure(RTMPError.timeout("connecting"))) }
        }
    }

    private func read(_ count: Int, while doing: String) async throws -> Data {
        while inBuffer.count < count {
            let piece: Data = try await withCheckedThrowingContinuation { done in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, error in
                    if let error { done.resume(throwing: RTMPError.closed(error.localizedDescription)) }
                    else if let data, !data.isEmpty { done.resume(returning: data) }
                    else if isComplete { done.resume(throwing: RTMPError.closed("the server hung up while \(doing)")) }
                    else { done.resume(returning: Data()) }
                }
            }
            inBuffer.append(piece)
        }
        let out = Data(inBuffer.prefix(count))
        inBuffer = Data(inBuffer.dropFirst(count))
        return out
    }

    private struct InState {
        var length = 0
        var type: UInt8 = 0
        var extended = false
        var partial = Data()
    }

    /// Reads chunks until one whole message has arrived.
    private func readMessage(_ doing: String) async throws -> (type: UInt8, payload: Data) {
        while true {
            let first = try await read(1, while: doing)[0]
            let format = first >> 6
            var csid = UInt32(first & 0x3F)
            if csid == 0 { csid = 64 + UInt32(try await read(1, while: doing)[0]) }
            else if csid == 1 { let b = try await read(2, while: doing); csid = 64 + UInt32(b[0]) + UInt32(b[1]) * 256 }
            var state = inStates[csid] ?? InState()
            var stamp: UInt32 = 0
            switch format {
            case 0:
                let h = try await read(11, while: doing)
                stamp = h.be24(0); state.length = Int(h.be24(3)); state.type = h[6]
            case 1:
                let h = try await read(7, while: doing)
                stamp = h.be24(0); state.length = Int(h.be24(3)); state.type = h[6]
            case 2:
                stamp = try await read(3, while: doing).be24(0)
            default:
                break
            }
            if format < 3 { state.extended = stamp == 0xFFFFFF }
            if state.extended { _ = try await read(4, while: doing) }
            let n = min(inChunkSize, state.length - state.partial.count)
            if n > 0 { state.partial.append(try await read(n, while: doing)) }
            if state.partial.count >= state.length {
                let payload = state.partial
                state.partial = Data()
                inStates[csid] = state
                return (state.type, payload)
            }
            inStates[csid] = state
        }
    }

    /// Reads messages until a command matches. Handles the control messages in between.
    private func waitForCommand(_ doing: String, _ matches: @escaping ([Any?]) -> Bool) async throws -> [Any?] {
        try await withTimeout(10, doing) {
            while true {
                let message = try await self.readMessage(doing)
                guard let values = self.handle(message) else {
                    self.log("server sent control message type \(message.type) (\(message.payload.count) bytes)")
                    continue
                }
                let info = values.object(3)
                self.log("server said \(values.first as? String ?? "?") #\(values.number(1).map { String(Int($0)) } ?? "-")"
                         + " \(info?["level"] as? String ?? "") \(info?["code"] as? String ?? "")"
                         + " \(info?["description"] as? String ?? "")")
                if matches(values) { return values }
                if let error = Self.errorText(values) { throw RTMPError.rejected(error) }
            }
        }
    }

    /// Control messages: chunk size changes and pings. Returns decoded commands.
    private func handle(_ message: (type: UInt8, payload: Data)) -> [Any?]? {
        switch message.type {
        case 1 where message.payload.count >= 4:   // the server changed its chunk size
            inChunkSize = Int(message.payload.be32(0) & 0x7FFF_FFFF)
        case 4 where message.payload.count >= 6 && message.payload.be16(0) == 6:   // ping: answer with pong
            writeMessage(csid: 2, type: 4, streamID: 0, timestamp: 0,
                         payload: Data.be16(7) + message.payload.subdata(in: 2..<6))
        case 20:
            return AMF0.decode(message.payload)
        default:
            break
        }
        return nil
    }

    private static func errorText(_ values: [Any?]) -> String? {
        let name = values.first as? String
        let info = values.object(3)
        if name == "_error" || (name == "onStatus" && info?["level"] as? String == "error") {
            return [info?["code"] as? String, info?["description"] as? String].compactMap { $0 }.joined(separator: ": ")
        }
        return nil
    }

    private func keepReading() async {
        do {
            while true {
                if let values = handle(try await readMessage("streaming")), let error = Self.errorText(values) {
                    reportClosed(error)
                    return
                }
            }
        } catch {
            reportClosed(String(describing: error))
        }
    }

    private func reportClosed(_ reason: String) {
        guard !closedReported else { return }
        closedReported = true
        onClosed?(reason)
    }

    private func withTimeout<T>(_ seconds: Double, _ doing: String, _ work: @escaping () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await work() }
            group.addTask { [connection] in
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                // A network read can't be interrupted, so close the connection: that ends the
                // stuck read with an error and lets this function return the timeout right away.
                connection.cancel()
                throw RTMPError.timeout(doing)
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw RTMPError.timeout(doing) }
            return first
        }
    }
}

// MARK: - AMF0 (the small binary format RTMP commands are written in)

enum AMF0 {
    struct Object { let pairs: [(String, Any?)]; init(_ p: [(String, Any?)]) { pairs = p } }
    struct ECMAArray { let pairs: [(String, Any?)]; init(_ p: [(String, Any?)]) { pairs = p } }

    static func encode(_ values: [Any?]) -> Data {
        var out = Data()
        for value in values { write(value, into: &out) }
        return out
    }

    private static func write(_ value: Any?, into out: inout Data) {
        switch value {
        case nil: out.append(0x05)
        case let s as String:
            out.append(0x02); out.append(Data.be16(s.utf8.count)); out.append(Data(s.utf8))
        case let b as Bool: out.append(0x01); out.append(b ? 1 : 0)
        case let n as Int: write(Double(n), into: &out)
        case let d as Double: out.append(0x00); out.append(Data.be64(d.bitPattern))
        case let o as Object: out.append(0x03); writePairs(o.pairs, into: &out)
        case let a as ECMAArray: out.append(0x08); out.append(Data.be32(UInt32(a.pairs.count))); writePairs(a.pairs, into: &out)
        default: out.append(0x05)
        }
    }

    private static func writePairs(_ pairs: [(String, Any?)], into out: inout Data) {
        for (key, value) in pairs {
            out.append(Data.be16(key.utf8.count)); out.append(Data(key.utf8))
            write(value, into: &out)
        }
        out.append(contentsOf: [0, 0, 9])   // end of object
    }

    static func decode(_ data: Data) -> [Any?] {
        let bytes = [UInt8](data)
        var i = 0
        var values: [Any?] = []
        while i < bytes.count, let value = read(bytes, &i) { values.append(value.value) }
        return values
    }

    private struct Box { let value: Any? }

    private static func read(_ b: [UInt8], _ i: inout Int) -> Box? {
        guard i < b.count else { return nil }
        let marker = b[i]; i += 1
        func need(_ n: Int) -> Bool { i + n <= b.count }
        func u16() -> Int { let v = Int(b[i]) << 8 | Int(b[i + 1]); i += 2; return v }
        func u32() -> Int { let v = Int(b[i]) << 24 | Int(b[i + 1]) << 16 | Int(b[i + 2]) << 8 | Int(b[i + 3]); i += 4; return v }
        func string(_ n: Int) -> String { let s = String(decoding: b[i..<i + n], as: UTF8.self); i += n; return s }
        func pairs() -> [String: Any?] {
            var dict: [String: Any?] = [:]
            while need(3) {
                let n = u16()
                if n == 0 && b[i] == 9 { i += 1; break }
                guard need(n) else { break }
                let key = string(n)
                guard let v = read(b, &i) else { break }
                dict[key] = v.value
            }
            return dict
        }
        switch marker {
        case 0x00:
            guard need(8) else { return nil }
            var bits: UInt64 = 0
            for k in 0..<8 { bits = bits << 8 | UInt64(b[i + k]) }
            i += 8
            return Box(value: Double(bitPattern: bits))
        case 0x01: guard need(1) else { return nil }; i += 1; return Box(value: b[i - 1] != 0)
        case 0x02: guard need(2) else { return nil }; let n = u16(); guard need(n) else { return nil }; return Box(value: string(n))
        case 0x03: return Box(value: pairs())
        case 0x05, 0x06: return Box(value: nil)
        case 0x08: guard need(4) else { return nil }; _ = u32(); return Box(value: pairs())
        case 0x0A:
            guard need(4) else { return nil }
            var list: [Any?] = []
            for _ in 0..<u32() { guard let v = read(b, &i) else { break }; list.append(v.value) }
            return Box(value: list)
        case 0x0C: guard need(4) else { return nil }; let n = u32(); guard need(n) else { return nil }; return Box(value: string(n))
        default: return nil   // a type we don't need; stop here
        }
    }
}

// MARK: - Byte helpers

extension Data {
    static func be16(_ v: Int) -> Data { Data([UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)]) }
    static func be24(_ v: UInt32) -> Data { Data([UInt8(v >> 16 & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)]) }
    static func be32(_ v: UInt32) -> Data { Data([UInt8(v >> 24), UInt8(v >> 16 & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)]) }
    static func le32(_ v: UInt32) -> Data { Data([UInt8(v & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v >> 16 & 0xFF), UInt8(v >> 24)]) }
    static func be64(_ v: UInt64) -> Data { Data((0..<8).map { UInt8(v >> (56 - 8 * $0) & 0xFF) }) }

    func be16(_ at: Int) -> UInt16 { UInt16(self[startIndex + at]) << 8 | UInt16(self[startIndex + at + 1]) }
    func be24(_ at: Int) -> UInt32 {
        UInt32(self[startIndex + at]) << 16 | UInt32(self[startIndex + at + 1]) << 8 | UInt32(self[startIndex + at + 2])
    }
    func be32(_ at: Int) -> UInt32 { UInt32(be16(at)) << 16 | UInt32(be16(at + 2)) }
}

extension Array where Element == Any? {
    func number(_ i: Int) -> Double? { i < count ? self[i] as? Double : nil }
    func object(_ i: Int) -> [String: Any?]? { i < count ? self[i] as? [String: Any?] : nil }
}

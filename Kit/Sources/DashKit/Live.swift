import Foundation
#if canImport(Glibc)
import Glibc
private let streamType = Int32(SOCK_STREAM.rawValue)
private let quietFlag = Int32(MSG_NOSIGNAL)
#else
import Darwin
private let streamType = SOCK_STREAM
private let quietFlag: Int32 = 0
#endif

public enum VideoCodec: String, Sendable { case h264 = "H264", h265 = "H265" }

/// One picture from the live view, as raw pieces ready for the decoder.
public struct LiveFrame: Sendable {
    public let codec: VideoCodec, parts: [Data], sets: [Data], key: Bool
}

/// What the live view says about itself before it starts.
struct LiveDescription: Equatable {
    var codec: VideoCodec, control: String, sets: [Data], payload: Int
    init?(_ sdp: String) {
        let lines = sdp.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        guard let m = lines.firstIndex(where: { $0.hasPrefix("m=video") }) else { return nil }
        let part = lines[m...].dropFirst().prefix { !$0.hasPrefix("m=") }
        payload = lines[m].split(separator: " ").last.flatMap { Int($0) } ?? 96
        guard let map = part.first(where: { $0.hasPrefix("a=rtpmap:") })?.uppercased() else { return nil }
        if map.contains("H264") { codec = .h264 } else if map.contains("H265") || map.contains("HEVC") { codec = .h265 } else { return nil }
        control = part.first { $0.hasPrefix("a=control:") }.map { String($0.dropFirst(10)) } ?? ""
        sets = []
        if let f = part.first(where: { $0.hasPrefix("a=fmtp:") }), let sp = f.firstIndex(of: " ") {
            for kv in f[sp...].split(separator: ";") {
                let p = kv.trimmingCharacters(in: .whitespaces)
                guard p.lowercased().hasPrefix("sprop-"), let eq = p.firstIndex(of: "=") else { continue }
                sets += p[p.index(after: eq)...].split(separator: ",").compactMap { Data(base64Encoded: String($0)) }
            }
        }
    }
}

/// Puts video back together from the network packets.
struct Depacketizer {
    let codec: VideoCodec
    private var parts: [Data] = []
    private var piece: Data?
    private var stamp: UInt32?
    private var sets: [Int: Data] = [:]
    private var broken = false
    private var lastSeq: UInt16?
    init(codec: VideoCodec, sets: [Data]) { self.codec = codec; for s in sets { note(s) } }

    private func type(_ n: Data) -> Int { codec == .h264 ? Int(n.first ?? 0) & 0x1f : (Int(n.first ?? 0) >> 1) & 0x3f }
    private func isSet(_ t: Int) -> Bool { codec == .h264 ? (t == 7 || t == 8) : (32...34).contains(t) }
    private func isKey(_ t: Int) -> Bool { codec == .h264 ? t == 5 : (16...21).contains(t) }
    private mutating func note(_ n: Data) { sets[type(n)] = n }
    private mutating func add(_ n: Data) {
        guard !n.isEmpty else { return }
        let t = type(n)
        if isSet(t) { note(n) } else if codec == .h264 ? (t >= 1 && t <= 5) : t < 32 { parts.append(n) }
    }
    private mutating func finish() -> LiveFrame? {
        defer { parts = []; piece = nil; broken = false }
        let need = codec == .h264 ? [7, 8] : [32, 33, 34], s = need.compactMap { sets[$0] }
        guard !parts.isEmpty, !broken, s.count == need.count else { return nil }
        return LiveFrame(codec: codec, parts: parts, sets: s, key: parts.contains { isKey(type($0)) })
    }

    mutating func push(_ packet: Data) -> [LiveFrame] {
        let p = [UInt8](packet)
        guard p.count > 12, p[0] >> 6 == 2 else { return [] }
        var at = 12 + Int(p[0] & 0x0f) * 4, end = p.count
        if p[0] & 0x10 != 0, at + 4 <= p.count { at += 4 + (Int(p[at + 2]) << 8 | Int(p[at + 3])) * 4 }
        if p[0] & 0x20 != 0 { end -= Int(p[p.count - 1]) }
        guard at < end else { return [] }
        let seq = UInt16(p[2]) << 8 | UInt16(p[3]), ts = UInt32(p[4]) << 24 | UInt32(p[5]) << 16 | UInt32(p[6]) << 8 | UInt32(p[7])
        var out: [LiveFrame] = []
        if let l = lastSeq, seq != l &+ 1 { broken = true }
        lastSeq = seq
        if let s = stamp, s != ts, let f = finish() { out.append(f) }
        stamp = ts
        let b = Array(p[at..<end])
        func split(_ from: Int) -> [Data] {
            var i = from, r: [Data] = []
            while i + 2 <= b.count { let n = Int(b[i]) << 8 | Int(b[i + 1]); guard n > 0, i + 2 + n <= b.count else { break }; r.append(Data(b[i + 2..<i + 2 + n])); i += 2 + n }
            return r
        }
        if codec == .h264 {
            switch b[0] & 0x1f {
            case 24: for n in split(1) { add(n) }
            case 28 where b.count > 2:
                if b[1] & 0x80 != 0 { piece = Data([b[0] & 0xe0 | b[1] & 0x1f]) }
                piece?.append(contentsOf: b[2...])
                if b[1] & 0x40 != 0, let n = piece { add(n); piece = nil }
            default: add(Data(b))
            }
        } else if b.count > 2 {
            switch (b[0] >> 1) & 0x3f {
            case 48: for n in split(2) { add(n) }
            case 49 where b.count > 3:
                if b[2] & 0x80 != 0 { piece = Data([b[0] & 0x81 | (b[2] & 0x3f) << 1, b[1]]) }
                piece?.append(contentsOf: b[3...])
                if b[2] & 0x40 != 0, let n = piece { add(n); piece = nil }
            default: add(Data(b))
            }
        }
        if p[1] & 0x80 != 0, let f = finish() { out.append(f) }
        return out
    }
}

/// Opens the camera's live view and hands over pictures.
public final class LiveStream: @unchecked Sendable {
    private let host: String, port: Int, path: String
    private var fd: Int32 = -1
    private let lock = NSLock()
    private var stopped = false
    private var inbox: [UInt8] = []
    private var at = 0
    private var cseq = 0
    private var session = ""

    public init(host: String, port: Int = 554, path: String = "/livestream/12") { self.host = host; self.port = port; self.path = path }

    public func stop() {
        lock.lock(); stopped = true
        if fd >= 0 { shutdown(fd, Int32(SHUT_RDWR)) }
        lock.unlock()
    }
    private var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }

    public func frames() -> AsyncThrowingStream<LiveFrame, Error> {
        AsyncThrowingStream(bufferingPolicy: .bufferingNewest(60)) { c in
            c.onTermination = { _ in self.stop() }
            let t = Thread { do { try self.run { c.yield($0) }; c.finish() } catch { c.finish(throwing: self.isStopped ? nil : error) } }
            t.stackSize = 1 << 20; t.qualityOfService = .userInteractive
            t.start()
        }
    }

    private func connectSocket() throws {
        let s = socket(AF_INET, streamType, 0)
        guard s >= 0 else { throw CameraError.unreachable }
        var tv = timeval(tv_sec: 6, tv_usec: 0)
        setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        #if canImport(Darwin)
        var one: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        #endif
        lock.lock(); fd = s; let dead = stopped; lock.unlock()
        if dead { throw CameraError.cancelled }
        var a = sockaddr_in()
        a.sin_family = sa_family_t(AF_INET); a.sin_port = in_port_t(UInt16(port).bigEndian)
        guard inet_pton(AF_INET, host, &a.sin_addr) == 1 else { throw CameraError.unreachable }
        let ok = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard ok == 0 else { throw CameraError.unreachable }
    }

    private func fill() throws {
        if at > 1 << 18 { inbox.removeFirst(at); at = 0 }
        var buf = [UInt8](repeating: 0, count: 65536)
        let n = recv(fd, &buf, buf.count, 0)
        guard n > 0 else { throw CameraError.unreachable }
        inbox.append(contentsOf: buf[0..<n])
    }
    private func need(_ n: Int) throws { while inbox.count - at < n { try fill() } }

    private func send(_ method: String, _ url: String, _ extra: String = "") throws {
        cseq += 1
        let text = "\(method) \(url) RTSP/1.0\r\nCSeq: \(cseq)\r\n" + (session.isEmpty ? "" : "Session: \(session)\r\n") + extra + "User-Agent: Dashcam\r\n\r\n"
        let b = Array(text.utf8); var i = 0
        while i < b.count {
            let n = b[i...].withUnsafeBytes { Glibc_or_Darwin_send(fd, $0.baseAddress!, $0.count) }
            guard n > 0 else { throw CameraError.unreachable }
            i += n
        }
    }

    private struct Answer { var status = 0, headers: [String: String] = [:], body = "" }

    /// Reads one reply, passing over any video that arrives first.
    private func answer(_ video: (Data) -> Void = { _ in }) throws -> Answer {
        while true {
            try need(4)
            if inbox[at] == 0x24 { try packet(video); continue }
            var end = at
            while true {
                if end + 4 <= inbox.count { if inbox[end] == 13, inbox[end + 1] == 10, inbox[end + 2] == 13, inbox[end + 3] == 10 { break }; end += 1 }
                else { guard end - at < 65536 else { throw CameraError.badReply }; let k = end - at; try fill(); end = at + k }
            }
            var a = Answer()
            let lines = String(decoding: inbox[at..<end], as: UTF8.self).components(separatedBy: "\r\n")
            at = end + 4
            guard lines[0].hasPrefix("RTSP/") else { continue }
            a.status = lines[0].split(separator: " ").dropFirst().first.flatMap { Int($0) } ?? 0
            for l in lines.dropFirst() { if let c = l.firstIndex(of: ":") { a.headers[l[..<c].lowercased()] = l[l.index(after: c)...].trimmingCharacters(in: .whitespaces) } }
            if let n = a.headers["content-length"].flatMap({ Int($0) }), n > 0, n < 1 << 20 { try need(n); a.body = String(decoding: inbox[at..<at + n], as: UTF8.self); at += n }
            return a
        }
    }

    private func packet(_ video: (Data) -> Void) throws {
        try need(4)
        let channel = inbox[at + 1], n = Int(inbox[at + 2]) << 8 | Int(inbox[at + 3])
        try need(4 + n)
        let d = Data(inbox[at + 4..<at + 4 + n]); at += 4 + n
        if channel == 0 { video(d) }
    }

    private func run(_ out: @escaping (LiveFrame) -> Void) throws {
        try connectSocket()
        defer { lock.lock(); if fd >= 0 { close(fd) }; fd = -1; lock.unlock() }
        let url = "rtsp://\(host)\(port == 554 ? "" : ":\(port)")\(path)"
        try send("DESCRIBE", url, "Accept: application/sdp\r\n")
        let d = try answer()
        guard d.status == 200, let about = LiveDescription(d.body) else { throw d.status == 200 ? CameraError.notSupported : CameraError.refused(d.status) }
        // This camera hands out a fresh address each time and only plays if that exact address is used.
        let base = d.headers["content-base"] ?? url
        let trimmed = base.hasSuffix("/") ? String(base.dropLast()) : base
        let track = about.control.hasPrefix("rtsp://") ? about.control : about.control.isEmpty || about.control == "*" ? trimmed : trimmed + "/" + about.control
        try send("SETUP", track, "Transport: RTP/AVP/TCP;unicast;interleaved=0-1\r\n")
        let s = try answer()
        guard s.status == 200 else { throw CameraError.refused(s.status) }
        session = s.headers["session"].map { String($0.prefix { $0 != ";" }) } ?? ""
        var dep = Depacketizer(codec: about.codec, sets: about.sets)
        let take: (Data) -> Void = { for f in dep.push($0) { out(f) } }
        var play = base
        try send("PLAY", play, "Range: npt=0.000-\r\n")
        var p = try answer(take)
        if p.status != 200 { play = url; try send("PLAY", play, "Range: npt=0.000-\r\n"); p = try answer(take) }
        guard p.status == 200 else { throw CameraError.refused(p.status) }
        var hello = Date()
        while !isStopped {
            try need(4)
            if inbox[at] == 0x24 { try packet(take) } else { _ = try answer(take) }
            if hello.timeIntervalSinceNow < -20 { hello = Date(); try send("OPTIONS", play) }
        }
        try? send("TEARDOWN", play)
    }
}

private func Glibc_or_Darwin_send(_ fd: Int32, _ p: UnsafeRawPointer, _ n: Int) -> Int { send(fd, p, n, quietFlag) }

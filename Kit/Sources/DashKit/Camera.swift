import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

public enum CameraError: LocalizedError, Equatable {
    case unreachable, notPaired, declined, pairingTimedOut, refused(Int), notSupported, badReply, stillRecording, noVideo, mixedSettings, noSpace, cancelled

    public var errorDescription: String? {
        switch self {
        case .unreachable: return "Can't reach the camera. Check that your iPhone is on the camera's Wi-Fi."
        case .notPaired: return "The camera needs pairing again."
        case .declined: return "The request was declined on the camera."
        case .pairingTimedOut: return "Nobody pressed the button on the camera in time."
        case .refused(let c): return "The camera refused the request (\(c))."
        case .notSupported: return "This camera doesn't support that."
        case .badReply: return "The camera sent something unexpected."
        case .stillRecording: return "The camera is still recording this clip."
        case .noVideo: return "There is no video in this part."
        case .mixedSettings: return "The camera's video settings changed during this part. Save a shorter part."
        case .noSpace: return "There isn't enough space on your iPhone."
        case .cancelled: return "Stopped."
        }
    }
}

/// Talks to the dashcam over its own Wi-Fi.
public actor Camera {
    public nonisolated let host: String, httpPort: Int, rtspPort: Int
    public private(set) var token: String
    private let onToken: @Sendable (String) -> Void
    private let session: URLSession

    public init(host: String = "192.168.0.1", httpPort: Int = 80, rtspPort: Int = 554, token: String = "", onToken: @escaping @Sendable (String) -> Void = { _ in }) {
        self.host = host; self.httpPort = httpPort; self.rtspPort = rtspPort; self.token = token; self.onToken = onToken
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 8
        c.httpMaximumConnectionsPerHost = 8
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.urlCache = nil
        #if canImport(Darwin)
        c.allowsCellularAccess = false
        c.waitsForConnectivity = false
        #endif
        session = URLSession(configuration: c)
    }

    nonisolated func url(_ path: String) -> URL? { URL(string: "http://\(host):\(httpPort)\(path.hasPrefix("/") ? "" : "/")\(path)") }

    private nonisolated func get(_ path: String, range: Range<Int64>? = nil, timeout: TimeInterval? = nil) async throws -> (Data, HTTPURLResponse) {
        guard let u = url(path) else { throw CameraError.badReply }
        var r = URLRequest(url: u)
        if let t = timeout { r.timeoutInterval = t }
        if let g = range { r.setValue("bytes=\(g.lowerBound)-\(g.upperBound - 1)", forHTTPHeaderField: "Range") }
        do {
            let (d, resp) = try await session.data(for: r)
            guard let h = resp as? HTTPURLResponse else { throw CameraError.badReply }
            return (d, h)
        } catch let e as CameraError { throw e } catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled { throw CancellationError() }
            throw CameraError.unreachable
        }
    }

    /// For small things: tries again when this Wi-Fi drops one, but doesn't linger when the camera has gone.
    private nonisolated func sturdy(_ path: String, timeout: TimeInterval) async throws -> (Data, HTTPURLResponse) {
        var tries = 0
        while true {
            let began = Date()
            do { return try await get(path, timeout: timeout) }
            catch CameraError.unreachable where tries < 3 && -began.timeIntervalSinceNow < 3 { tries += 1; try await Task.sleep(nanoseconds: 250_000_000) }
        }
    }

    // MARK: Requests

    private func raw(_ cgi: String, _ query: String, timeout: TimeInterval = 6) async throws -> Reply {
        let (d, h) = try await sturdy("/cgi-bin/\(cgi)\(query)", timeout: timeout)
        guard h.statusCode == 200 else { throw h.statusCode == 404 ? CameraError.notSupported : CameraError.badReply }
        return Reply(String(decoding: d, as: UTF8.self))
    }

    @discardableResult
    public func call(_ cgi: String, _ params: [(String, String)] = []) async throws -> Reply {
        guard !token.isEmpty else { throw CameraError.notPaired }
        for attempt in 0..<2 {
            let r = try await raw(cgi, Signing.query(cgi, params, time: Int(Date().timeIntervalSince1970), token: token))
            switch r.code {
            case 0: return r
            case -6677 where attempt == 0 && cgi != "client.cgi": try? await register()
            case -6679: setToken(""); throw CameraError.notPaired
            case -6677, -6678: throw CameraError.notPaired
            case -5555, -4444: throw CameraError.notSupported
            case nil: throw CameraError.badReply
            case let c?: throw CameraError.refused(c)
            }
        }
        throw CameraError.notPaired
    }

    private func setToken(_ t: String) { token = t; onToken(t) }

    public func forget() { setToken("") }

    /// The app says hello every few seconds, as the official one does, so the camera keeps treating it as connected.
    public func register() async throws { try await call("client.cgi", [("operation", "register"), ("ip", Camera.localIP(near: host))]) }

    /// True when something that behaves like the camera answers.
    public func isThere() async -> Bool {
        guard let r = try? await raw("getdeviceattr.cgi", "?-act=get", timeout: 3) else { return false }
        return r.code != nil
    }

    /// Asks to pair. The person approves it with the button on the camera.
    public func pair(waiting: @escaping @Sendable () -> Void) async throws {
        let user = Signing.newUserID(), key = Signing.pairKey(user)
        var first: Reply?
        for q in ["?-usr=\(user)&-signkey=\(key)", "?&-usr=\(user)&-signkey=\(key)"] {
            let r = try await raw("BindByBanya.cgi", q)
            if r.code == -6675 { throw CameraError.declined }
            if r.value("Token") ?? r.value("token") ?? r.value("timestamp") != nil { first = r; break }
        }
        guard let bind = first else { throw CameraError.badReply }
        let early = bind.value("Token") ?? bind.value("token")
        // Newer firmware may hand over a working key straight away.
        if let t = early {
            token = t
            if (try? await register()) != nil { setToken(t); return }
            token = ""
        }
        guard let stamp = bind.value("timestamp") else { throw CameraError.badReply }
        waiting()
        let k = Signing.pairKey(stamp)
        for _ in 0..<40 {
            try Task.checkCancellation()
            for q in ["?-timestamp=\(stamp)&-signkey=\(k)", "?&-timestamp=\(stamp)&-signkey=\(k)"] {
                guard let r = try? await raw("UserconfirmByBanya.cgi", q) else { continue }
                if r.code == -6675 { throw CameraError.declined }
                if r.ok, let t = r.value("Token") ?? r.value("token") ?? early {
                    setToken(t); try? await register(); return
                }
            }
            try await Task.sleep(nanoseconds: 1_500_000_000)
        }
        throw CameraError.pairingTimedOut
    }

    // MARK: Recordings

    private func types() async throws -> [String] {
        let counts = try await call("getfilecount.cgi").objects
        let t = counts.compactMap { o -> String? in
            guard let t = Reply.field("type", in: o), let n = Reply.field("count", in: o).flatMap({ Int($0) }), n > 0, t != "3" else { return nil }
            return t
        }
        return t.isEmpty ? ["1", "2", "4", "6", "8"] : t
    }

    private func list(_ type: String) async throws -> [CamFile] {
        var out: [CamFile] = [], start = 0
        while start < 10_000 {
            let r: Reply
            do { r = try await call("getfilelist.cgi", [("start", "\(start)"), ("end", "\(start + 99)"), ("type", type)]) }
            catch CameraError.refused, CameraError.notSupported { break }
            let objs = r.objects
            out += objs.compactMap { CamFile(name: Reply.field("name", in: $0) ?? "", folder: Reply.field("path", in: $0) ?? "", size: Reply.field("size", in: $0).flatMap { Int64($0) }) }
            if objs.count < 100 { break }
            start += 100
        }
        return out
    }

    /// Everything on the card. Events come back first, because they're quick and matter most.
    public func files(partial: @escaping @Sendable ([CamFile]) -> Void = { _ in }) async throws -> [CamFile] {
        var all = Set<CamFile>()
        for t in try await types().sorted(by: { (Int($0) ?? 99) < (Int($1) ?? 99) }) where t != "0" {
            all.formUnion(try await list(t)); partial(Array(all))
        }
        if all.isEmpty { all.formUnion(try await list("0")) }
        return Array(all)
    }

    public nonisolated func thumbnail(_ f: CamFile) async throws -> Data {
        let (d, h) = try await sturdy(f.thumbnailPath, timeout: 8)
        guard h.statusCode == 200, d.starts(with: [0xff, 0xd8]) else { throw CameraError.notSupported }
        return d
    }

    /// 70mai's own app plays a small copy kept beside the thumbnail when the camera makes one. Nil when there isn't one.
    public nonisolated func previewSize(_ f: CamFile) async -> Int64? {
        guard let r = try? await bytes(f.previewPath, 0..<16), let t = r.total, t > 10_000, t < (f.size ?? .max), r.data.count >= 8, r.data.subdata(in: 4..<8) == Data("ftyp".utf8) else { return nil }
        return t
    }

    /// Part of a file, plus the file's full size when the camera says it.
    public nonisolated func bytes(_ path: String, _ range: Range<Int64>) async throws -> (data: Data, total: Int64?) {
        let (d, h) = try await get(path, range: range, timeout: 12)
        switch h.statusCode {
        case 206:
            let total = (h.value(forHTTPHeaderField: "Content-Range")).flatMap { $0.split(separator: "/").last }.flatMap { Int64($0) }
            return (d.prefix(range.count), total)
        case 200 where range.lowerBound == 0:
            if h.value(forHTTPHeaderField: "Content-Type")?.contains("json") == true { throw CameraError.badReply }
            return (d.prefix(range.count), Int64(d.count))
        case 200: throw CameraError.notSupported
        case 416: throw CameraError.stillRecording
        default: throw CameraError.badReply
        }
    }

    public nonisolated func size(_ f: CamFile) async throws -> Int64 {
        if let s = f.size, s > 0 { return s }
        guard let t = try await bytes(f.path, 0..<2).total else { throw CameraError.badReply }
        return t
    }

    // MARK: Live and extras

    /// The camera only sends one live view at a time, so switching means telling it which one.
    public func showLive(_ side: Side) async {
        _ = try? await call("setremoteliveenable.cgi", [("enable", "1")])
        let v = side == .rear ? "1" : "0"
        if (try? await call("setwifistream.cgi", [("sensor", v)])) == nil { _ = try? await call("setrearview.cgi", [("enable", v)]) }
    }

    /// Takes a full-quality photo on the camera and returns it.
    public func photo() async throws -> Data {
        let before = Set(try await photos())
        try await call("photo.cgi")
        for _ in 0..<8 {
            try await Task.sleep(nanoseconds: 700_000_000)
            if let new = try await photos().filter({ !before.contains($0) }).max() {
                let (d, h) = try await sturdy(new, timeout: 15)
                if h.statusCode == 200, d.count > 1000 { return d }
            }
        }
        throw CameraError.badReply
    }

    private func photos() async throws -> [String] {
        let n = try await call("getfilecount.cgi").objects.first { Reply.field("type", in: $0) == "3" }.flatMap { Reply.field("count", in: $0) }.flatMap { Int($0) } ?? 0
        // Newest may be at either end, so look at both.
        var out: [String] = []
        for s in Set([0, max(0, n - 50)]) {
            out += ((try? await call("getfilelist.cgi", [("start", "\(s)"), ("end", "\(s + 99)"), ("type", "3")]))?.objects ?? [])
                .compactMap { o in Reply.field("name", in: o).flatMap { n in Reply.field("path", in: o).map { "\($0)/\(n)" } } }
        }
        return out.filter { !$0.contains("/.s_") }
    }

    /// The camera's faster album mode. Recording pauses while it's on.
    public func setFastMode(_ on: Bool) async throws { try await call("setaccessalbum.cgi", [("enable", on ? "1" : "0")]) }

    public struct Card: Sendable {
        public let used: Double, total: Double, state: String
        /// The camera calls a healthy card a few different things, so only clear trouble words count.
        public var trouble: Bool { let t = state.lowercased(); return ["err", "abnormal", "none", "unformat", "slow", "full"].contains { t.contains($0) } }
    }
    /// "122000MB" or "122000".
    static func leadingNumber(_ s: String) -> Double? { Double(s.prefix { $0.isNumber || $0 == "." }) }
    public func card() async -> Card? {
        guard let r = try? await call("getsdstate.cgi"), let t = r.value("sdtotal").flatMap(Camera.leadingNumber), let u = r.value("sdused").flatMap(Camera.leadingNumber), t > 0 else { return nil }
        return Card(used: u, total: t, state: r.value("sdstate") ?? "")
    }

    /// Seconds the camera's clock is ahead of the phone. Whole half-hours are ignored: this model can report another time zone while naming files correctly.
    public func clockOffset() async -> TimeInterval {
        guard let r = try? await call("getsystime.cgi"), let d = (r.value("systime") ?? r.value("time") ?? r.value("Result")).flatMap({ CamFile.date($0) }) else { return 0 }
        let off = d.timeIntervalSinceNow
        return off - (off / 1800).rounded() * 1800
    }

    /// This phone's address on the camera's network.
    static func localIP(near host: String) -> String {
        let prefix = host.split(separator: ".").prefix(3).joined(separator: ".") + "."
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return prefix + "20" }
        defer { freeifaddrs(list) }
        var p = list
        while let a = p?.pointee {
            if let sa = a.ifa_addr, sa.pointee.sa_family == sa_family_t(AF_INET) {
                var name = [CChar](repeating: 0, count: 64)
                var sin = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
                inet_ntop(AF_INET, &sin, &name, 64)
                let ip = String(cString: name)
                if ip.hasPrefix(prefix) { return ip }
            }
            p = a.ifa_next
        }
        return prefix + "20"
    }
}

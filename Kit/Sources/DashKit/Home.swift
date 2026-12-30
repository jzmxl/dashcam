import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum LinkError: LocalizedError, Equatable {
    case address, unreachable, signIn, code, untrusted, refused(String)
    public var errorDescription: String? {
        switch self {
        case .address: return "That address doesn't look right."
        case .unreachable: return "Can't reach it. Check the address and that you're online."
        case .signIn: return "The sign-in was refused. Check the details."
        case .code: return "Enter the 6-digit code from your authenticator app."
        case .untrusted: return "Its security certificate has changed. Connect again to accept the new one."
        case .refused(let w): return w
        }
    }
}

func webURL(_ address: String, port: Int?, secure: Bool) -> URL? {
    var a = address.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !a.isEmpty else { return nil }
    if !a.lowercased().hasPrefix("http") { a = (secure ? "https://" : "http://") + a }
    while a.hasSuffix("/") { a.removeLast() }
    guard var c = URLComponents(string: a), let h = c.host, !h.isEmpty else { return nil }
    if c.port == nil, c.scheme == "http", let p = port { c.port = p }
    return c.url
}

private func fetch(_ s: URLSession, _ r: URLRequest) async throws -> (Data, Int) {
    do { let (d, h) = try await s.data(for: r); return (d, (h as? HTTPURLResponse)?.statusCode ?? 0) }
    catch { if error is CancellationError { throw error }; throw LinkError.unreachable }
}

/// Reads the car's past positions from Home Assistant. Never changes anything there.
public struct HomeAssistant: Sendable {
    public struct Tracker: Sendable, Hashable, Identifiable { public let id: String, name: String }
    let base: URL, token: String
    public init?(address: String, token: String) {
        guard let u = webURL(address, port: 8123, secure: false) else { return nil }
        base = u; self.token = token.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    private func get(_ path: String) async throws -> Any {
        guard let u = URL(string: base.absoluteString + path) else { throw LinkError.address }
        var r = URLRequest(url: u, timeoutInterval: 25); r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (d, c) = try await fetch(.shared, r)
        if c == 401 || c == 403 { throw LinkError.signIn }
        guard c == 200, let j = try? JSONSerialization.jsonObject(with: d) else { throw LinkError.refused("Home Assistant gave an unexpected answer (\(c)).") }
        return j
    }
    public func trackers() async throws -> [Tracker] {
        guard let all = try await get("/api/states") as? [[String: Any]] else { return [] }
        return all.compactMap { s in
            guard let id = s["entity_id"] as? String, id.hasPrefix("device_tracker."), let a = s["attributes"] as? [String: Any], a["latitude"] != nil else { return nil }
            return Tracker(id: id, name: a["friendly_name"] as? String ?? id)
        }.sorted { $0.name < $1.name }
    }
    public func route(_ tracker: String, from: Date, to: Date) async throws -> Route {
        let f = ISO8601DateFormatter()
        let start = f.string(from: from.addingTimeInterval(-60)), end = f.string(from: to.addingTimeInterval(60))
        let j = try await get("/api/history/period/\(start)?end_time=\(end)&filter_entity_id=\(tracker)&significant_changes_only=0")
        return Route(((j as? [[[String: Any]]])?.first ?? []).compactMap(Self.fix))
    }
    /// Every recorded state of several entities, by name.
    func history(_ ids: [String], from: Date, to: Date) async throws -> [String: [[String: Any]]] {
        let f = ISO8601DateFormatter(), start = f.string(from: from.addingTimeInterval(-60)), end = f.string(from: to.addingTimeInterval(60))
        let j = try await get("/api/history/period/\(start)?end_time=\(end)&filter_entity_id=\(ids.joined(separator: ","))&significant_changes_only=0")
        return Dictionary(((j as? [[[String: Any]]]) ?? []).compactMap { l in (l.first?["entity_id"] as? String).map { ($0, l) } }, uniquingKeysWith: { a, _ in a })
    }
    static func fix(_ s: [String: Any]) -> Fix? {
        guard let a = s["attributes"] as? [String: Any], let la = (a["latitude"] as? NSNumber)?.doubleValue, let lo = (a["longitude"] as? NSNumber)?.doubleValue,
              let t = (s["last_updated"] as? String ?? s["last_changed"] as? String).flatMap(date) else { return nil }
        // A position without its own speed gets one from the distance covered.
        return Fix(time: t, lat: la, lon: lo)
    }
    static func date(_ s: String) -> Date? {
        let f = ISO8601DateFormatter()
        // Its times carry microseconds, which the standard reader refuses.
        let whole = s.replacingOccurrences(of: "\\.\\d+", with: "", options: .regularExpression)
        guard let d = f.date(from: whole) else { return nil }
        let frac = s.range(of: "\\.\\d+", options: .regularExpression).flatMap { Double("0" + s[$0]) } ?? 0
        return d.addingTimeInterval(frac)
    }
}

/// Copies finished clips to a Synology NAS through File Station.
public actor NAS {
    public struct Details: Codable, Equatable, Sendable {
        public var address = "", user = "", password = "", folder = "/home/Dashcam", device = "", pin = ""
        public init() {}
        public var ready: Bool { !address.isEmpty && !user.isEmpty && !password.isEmpty && folder.hasPrefix("/") }
    }
    public private(set) var details: Details
    private let session: URLSession, guardian: Guardian
    private var sid = "", synoToken = ""

    public init(_ d: Details) {
        details = d; guardian = Guardian(pin: d.pin)
        let c = URLSessionConfiguration.ephemeral; c.timeoutIntervalForRequest = 15; c.timeoutIntervalForResource = 7200
        #if canImport(Darwin)
        c.waitsForConnectivity = false
        #endif
        session = URLSession(configuration: c, delegate: guardian, delegateQueue: nil)
    }

    private func form(_ q: [(String, String)]) -> Data {
        var ok = CharacterSet.alphanumerics; ok.insert(charactersIn: "-._~")
        return Data(q.map { "\($0.0)=\($0.1.addingPercentEncoding(withAllowedCharacters: ok) ?? "")" }.joined(separator: "&").utf8)
    }
    private func base() throws -> URL { guard let u = webURL(details.address, port: 5000, secure: false) else { throw LinkError.address }; return u }
    private func ask(_ q: [(String, String)], timeout: TimeInterval = 15) async throws -> [String: Any] {
        var r = URLRequest(url: try base().appendingPathComponent("webapi/entry.cgi"), timeoutInterval: timeout)
        r.httpMethod = "POST"; r.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        if !synoToken.isEmpty { r.setValue(synoToken, forHTTPHeaderField: "X-SYNO-TOKEN") }
        r.httpBody = form(q + (sid.isEmpty ? [] : [("_sid", sid)]))
        let (d, _) = try await fetchTrusted(r)
        guard let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { throw LinkError.refused("That address answered, but it isn't a Synology NAS.") }
        return j
    }
    private func fetchTrusted(_ r: URLRequest) async throws -> (Data, Int) {
        do { return try await fetch(session, r) } catch { if guardian.refused { throw LinkError.untrusted }; throw error }
    }
    private static func code(_ j: [String: Any]) -> Int? { ((j["error"] as? [String: Any])?["code"] as? NSNumber)?.intValue }

    /// Signs in. The returned details hold what's needed to stay signed in, so save them.
    @discardableResult public func signIn(code: String = "") async throws -> Details {
        sid = ""; synoToken = ""
        var q = [("api", "SYNO.API.Auth"), ("version", "6"), ("method", "login"), ("account", details.user), ("passwd", details.password), ("session", "FileStation"), ("format", "sid"), ("enable_syno_token", "yes")]
        if !code.isEmpty { q += [("otp_code", code), ("enable_device_token", "yes"), ("device_name", "Dashcam app")] }
        if !details.device.isEmpty { q += [("device_id", details.device), ("device_name", "Dashcam app")] }
        let j = try await ask(q)
        guard j["success"] as? Bool == true, let d = j["data"] as? [String: Any], let s = d["sid"] as? String else {
            switch Self.code(j) { case 403, 404, 406: throw LinkError.code; case 400, 401, 402: throw LinkError.signIn; case let c: throw LinkError.refused("The NAS refused the sign-in (\(c ?? 0)).") }
        }
        sid = s; synoToken = d["synotoken"] as? String ?? ""
        if let t = d["did"] as? String ?? d["device_id"] as? String, !t.isEmpty { details.device = t }
        details.pin = guardian.pin
        return details
    }

    /// The size of a file already there, or nil.
    public func size(_ folder: String, _ name: String) async throws -> Int64? {
        let path = "[\"\(folder)/\(name)\"]"
        let j = try await ask([("api", "SYNO.FileStation.List"), ("version", "2"), ("method", "getinfo"), ("path", path), ("additional", "[\"size\"]")])
        let f = ((j["data"] as? [String: Any])?["files"] as? [[String: Any]])?.first
        return ((f?["additional"] as? [String: Any])?["size"] as? NSNumber)?.int64Value
    }

    /// Sends a file, then reads its size back. It only counts as backed up when the two match.
    public func upload(_ file: URL, to sub: String, scratch: URL) async throws {
        if sid.isEmpty { try await signIn() }
        let name = file.lastPathComponent, folder = details.folder + (sub.isEmpty ? "" : "/" + sub)
        let want = Int64((try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value ?? -1)
        if try await size(folder, name) == want { return }
        let mark = "dash-\(UUID().uuidString)", body = scratch.appendingPathComponent("upload-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: body) }
        guard FileManager.default.createFile(atPath: body.path, contents: nil) else { throw CameraError.noSpace }
        let out = try FileHandle(forWritingTo: body), src = try FileHandle(forReadingFrom: file)
        func part(_ k: String, _ v: String) -> Data { Data("--\(mark)\r\nContent-Disposition: form-data; name=\"\(k)\"\r\n\r\n\(v)\r\n".utf8) }
        do {
            for (k, v) in [("path", folder), ("create_parents", "true"), ("overwrite", "true")] { try out.write(contentsOf: part(k, v)) }
            try out.write(contentsOf: Data("--\(mark)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(name)\"\r\nContent-Type: application/octet-stream\r\n\r\n".utf8))
            while let d = try src.read(upToCount: 4 << 20), !d.isEmpty { try out.write(contentsOf: d) }
            try out.write(contentsOf: Data("\r\n--\(mark)--\r\n".utf8)); try out.close(); try src.close()
        } catch { throw CameraError.noSpace }
        guard var c = URLComponents(url: try base().appendingPathComponent("webapi/entry.cgi"), resolvingAgainstBaseURL: false) else { throw LinkError.address }
        c.queryItems = [.init(name: "api", value: "SYNO.FileStation.Upload"), .init(name: "version", value: "2"), .init(name: "method", value: "upload"), .init(name: "_sid", value: sid)]
        var r = URLRequest(url: c.url!, timeoutInterval: 120); r.httpMethod = "POST"
        r.setValue("multipart/form-data; boundary=\(mark)", forHTTPHeaderField: "Content-Type")
        if !synoToken.isEmpty { r.setValue(synoToken, forHTTPHeaderField: "X-SYNO-TOKEN") }
        let d: Data
        do { d = try await session.upload(for: r, fromFile: body).0 } catch { if error is CancellationError { throw error }; throw guardian.refused ? LinkError.untrusted : LinkError.unreachable }
        let j = (try? JSONSerialization.jsonObject(with: d) as? [String: Any]) ?? [:]
        guard j["success"] as? Bool == true else {
            let e = Self.code(j) ?? 0
            if [105, 106, 107, 119].contains(e) { sid = "" }
            throw LinkError.refused(e == 407 || e == 105 ? "The NAS account isn't allowed to write to \(folder)." : e == 408 ? "The folder \(details.folder) isn't on the NAS." : e == 1805 || e == 414 ? "A different file with that name is already there." : "The NAS refused the file (\(e)).")
        }
        guard try await size(folder, name) == want else { throw LinkError.refused("The copy on the NAS isn't complete. It will be sent again.") }
    }
}

/// Home NASes often use their own certificate. The first one seen is remembered, and a different one is refused.
final class Guardian: NSObject, URLSessionDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var kept: String
    private var bad = false
    init(pin: String) { kept = pin }
    var pin: String { lock.lock(); defer { lock.unlock() }; return kept }
    var refused: Bool { lock.lock(); defer { lock.unlock() }; return bad }
    static func local(_ h: String) -> Bool {
        if !h.contains(".") || h.hasSuffix(".local") || h.hasSuffix(".lan") || h.hasSuffix(".home") { return true }
        let p = h.split(separator: ".").compactMap { Int($0) }
        guard p.count == 4 else { return false }
        return p[0] == 10 || p[0] == 127 || (p[0] == 192 && p[1] == 168) || (p[0] == 172 && (16...31).contains(p[1])) || (p[0] == 100 && (64...127).contains(p[1]))
    }
    #if canImport(Security)
    func urlSession(_ session: URLSession, didReceive c: URLAuthenticationChallenge, completionHandler done: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard c.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust, let t = c.protectionSpace.serverTrust else { return done(.performDefaultHandling, nil) }
        if SecTrustEvaluateWithError(t, nil) { return done(.performDefaultHandling, nil) }
        guard let cert = (SecTrustCopyCertificateChain(t) as? [SecCertificate])?.first else { return done(.cancelAuthenticationChallenge, nil) }
        let print = (SecCertificateCopyData(cert) as Data).base64EncodedString()
        lock.lock(); defer { lock.unlock() }
        // Only a machine on your own network may introduce itself this way. Out on the internet it needs a real certificate.
        if kept.isEmpty, Guardian.local(c.protectionSpace.host) { kept = print }
        if kept == print { bad = false; done(.useCredential, URLCredential(trust: t)) } else { bad = true; done(.cancelAuthenticationChallenge, nil) }
    }
    #endif
}
#if canImport(Security)
import Security
#endif

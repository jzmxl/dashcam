import Foundation

/// MD5, which the camera uses to sign requests. Written out because CryptoKit isn't available where the tests run.
public func md5Hex(_ text: String) -> String {
    let s: [UInt32] = [7,12,17,22,7,12,17,22,7,12,17,22,7,12,17,22,5,9,14,20,5,9,14,20,5,9,14,20,5,9,14,20,
                       4,11,16,23,4,11,16,23,4,11,16,23,4,11,16,23,6,10,15,21,6,10,15,21,6,10,15,21,6,10,15,21]
    let k = (0..<64).map { UInt32(truncatingIfNeeded: Int64(abs(sin(Double($0 + 1))) * 4294967296.0)) }
    var a0: UInt32 = 0x67452301
    var b0: UInt32 = 0xefcdab89
    var c0: UInt32 = 0x98badcfe
    var d0: UInt32 = 0x10325476
    var msg = Array(text.utf8)
    let bits = UInt64(msg.count) * 8
    msg.append(0x80)
    while msg.count % 64 != 56 { msg.append(0) }
    for i in 0..<8 { msg.append(UInt8((bits >> (8 * UInt64(i))) & 0xff)) }
    for chunk in stride(from: 0, to: msg.count, by: 64) {
        let m = (0..<16).map { i -> UInt32 in
            let p = chunk + i * 4
            var v = UInt32(msg[p])
            v |= UInt32(msg[p + 1]) << 8; v |= UInt32(msg[p + 2]) << 16; v |= UInt32(msg[p + 3]) << 24
            return v
        }
        var a = a0, b = b0, c = c0, d = d0
        for i in 0..<64 {
            var f: UInt32, g: Int
            switch i / 16 {
            case 0: f = (b & c) | (~b & d); g = i
            case 1: f = (d & b) | (~d & c); g = (5 * i + 1) % 16
            case 2: f = b ^ c ^ d; g = (3 * i + 5) % 16
            default: f = c ^ (b | ~d); g = (7 * i) % 16
            }
            f = f &+ a &+ k[i] &+ m[g]
            a = d; d = c; c = b
            b = b &+ ((f << s[i]) | (f >> (32 - s[i])))
        }
        a0 = a0 &+ a; b0 = b0 &+ b; c0 = c0 &+ c; d0 = d0 &+ d
    }
    var out = ""
    for word in [a0, b0, c0, d0] {
        for i in 0..<4 {
            let byte = UInt8(truncatingIfNeeded: word >> UInt32(8 * i))
            out += String(format: "%02x", byte)
        }
    }
    return out
}

/// How requests to the camera are written and signed.
enum Signing {
    static let pairingSalt = "73VpsAfdety8FDd0"
    static func pairKey(_ value: String) -> String { md5Hex(value + pairingSalt) }
    static func newUserID() -> String { (0..<16).map { _ in String(Int.random(in: 0..<16), radix: 16) }.joined() }

    static func query(_ cgi: String, _ params: [(String, String)], time: Int, token: String) -> String {
        let q = (params + [("source", "wifi")]).map { "-\($0.0)=\($0.1)" }.joined(separator: "&") + "&-timestamp=\(time)"
        return "?\(q)&-signkey=\(md5Hex("\(cgi)?\(q)\(token)"))"
    }
}

/// A reply from the camera. Its JSON is sometimes slightly broken, so everything is read leniently.
public struct Reply: Sendable {
    public let text: String
    public init(_ text: String) { self.text = text }

    public var code: Int? { Reply.field("ResultCode", in: text).flatMap { Int($0) } }
    public var ok: Bool { code == 0 }
    public func value(_ key: String) -> String? { Reply.field(key, in: text) }

    static func field(_ key: String, in text: String) -> String? {
        guard let r = text.range(of: "\"\(key)\"") else { return nil }
        var rest = text[r.upperBound...].drop { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" }
        guard rest.first == ":" else { return nil }
        rest = rest.dropFirst().drop { $0 == " " || $0 == "\t" }
        if rest.first == "\"" {
            var out = "", escaped = false
            for ch in rest.dropFirst() {
                if escaped { out.append(ch); escaped = false }
                else if ch == "\\" { escaped = true }
                else if ch == "\"" { return out }
                else { out.append(ch) }
            }
            return nil
        }
        let v = rest.prefix { $0.isNumber || $0 == "-" || $0 == "." }
        return v.isEmpty ? nil : String(v)
    }

    /// The flat objects inside "Result".
    var objects: [String] {
        guard let r = text.range(of: "\"Result\"") else { return [] }
        var out: [String] = [], start: String.Index?
        for i in text[r.upperBound...].indices {
            if text[i] == "{" { start = i }
            else if text[i] == "}", let s = start { out.append(String(text[s...i])); start = nil }
        }
        return out
    }
}

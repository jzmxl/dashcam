import Foundation

/// Where the car was at one moment. Speed is in metres per second.
public struct Fix: Codable, Hashable, Sendable {
    public var time: Date, lat: Double, lon: Double, speed: Double?
    public init(time: Date, lat: Double, lon: Double, speed: Double? = nil) { self.time = time; self.lat = lat; self.lon = lon; self.speed = speed }

    public func metres(to o: Fix) -> Double {
        let k = Double.pi / 180, a = (o.lat - lat) * k / 2, b = (o.lon - lon) * k / 2
        let h = sin(a) * sin(a) + cos(lat * k) * cos(o.lat * k) * sin(b) * sin(b)
        return 12_742_000 * asin(min(1, h.squareRoot()))
    }
}

/// A journey's path. Built from the phone (every second) or from Home Assistant (every 15 seconds or so).
public struct Route: Codable, Hashable, Sendable {
    public private(set) var fixes: [Fix]

    public init(_ raw: [Fix]) {
        var out: [Fix] = []
        for f in raw.sorted(by: { $0.time < $1.time }) where abs(f.lat) <= 90 && abs(f.lon) <= 180 && !(f.lat == 0 && f.lon == 0) {
            if let l = out.last {
                let dt = f.time.timeIntervalSince(l.time)
                if dt < 0.5 { continue }
                // Faster than 250 km/h means one of the two is wrong.
                if l.metres(to: f) / dt > 70 { continue }
            }
            out.append(f)
        }
        fixes = out
    }
    public var isEmpty: Bool { fixes.count < 2 }
    public var distance: Double { zip(fixes, fixes.dropFirst()).reduce(0) { $0 + $1.0.metres(to: $1.1) } }

    public func cut(_ from: Date, _ to: Date) -> Route {
        var r = self; r.fixes = fixes.filter { $0.time >= from.addingTimeInterval(-20) && $0.time <= to.addingTimeInterval(20) }; return r
    }

    /// The position at a moment, worked out between the two nearest reports. Nil in a gap of over two minutes.
    public func at(_ t: Date) -> Fix? {
        guard let i = fixes.firstIndex(where: { $0.time >= t }) else { return fixes.last.flatMap { t.timeIntervalSince($0.time) < 60 ? $0 : nil } }
        if i == 0 { return fixes[0].time.timeIntervalSince(t) < 60 ? fixes[0] : nil }
        let a = fixes[i - 1], b = fixes[i], gap = b.time.timeIntervalSince(a.time)
        guard gap <= 120 else { return nil }
        let k = t.timeIntervalSince(a.time) / gap
        return Fix(time: t, lat: a.lat + (b.lat - a.lat) * k, lon: a.lon + (b.lon - a.lon) * k, speed: speed(i))
    }
    /// Speed arriving at fix i: what was reported, or distance over time.
    private func speed(_ i: Int) -> Double? {
        if let s = fixes[i].speed, s >= 0 { return s }
        guard i > 0 else { return nil }
        let dt = fixes[i].time.timeIntervalSince(fixes[i - 1].time)
        return dt > 0 && dt <= 120 ? fixes[i - 1].metres(to: fixes[i]) / dt : nil
    }
    public var speeds: [(time: Date, speed: Double)] { fixes.indices.compactMap { i in speed(i).map { (fixes[i].time, $0) } } }
    public var topSpeed: Double { speeds.map(\.speed).max() ?? 0 }
    public var movingTime: TimeInterval {
        zip(fixes.indices, fixes.indices.dropFirst()).reduce(0) { t, p in
            let dt = fixes[p.1].time.timeIntervalSince(fixes[p.0].time)
            return t + (dt <= 120 && (speed(p.1) ?? 0) > 1 ? dt : 0)
        }
    }

    /// Stretches of 20 seconds or more where the car didn't move.
    public var stops: [DateInterval] {
        var out: [DateInterval] = [], from: Date?
        for i in fixes.indices {
            let still = (speed(i) ?? 0) < 0.8
            if still, from == nil, i > 0 { from = fixes[i - 1].time }
            if !still, let f = from { if fixes[i - 1].time > f { out.append(DateInterval(start: f, end: fixes[i - 1].time)) }; from = nil }
        }
        if let f = from, let l = fixes.last, l.time > f { out.append(DateInterval(start: f, end: l.time)) }
        return out.filter { $0.duration >= 20 }
    }

    /// Hard braking needs a reading about every second, so this only finds any on routes the phone recorded.
    public var hardBraking: [Date] {
        var out: [Date] = []
        for i in fixes.indices.dropFirst(2) {
            guard let a = fixes[i - 2].speed, let b = fixes[i].speed else { continue }
            let dt = fixes[i].time.timeIntervalSince(fixes[i - 2].time)
            guard dt <= 3.5, a > 5, (a - b) / dt >= 3.8 else { continue }
            if let l = out.last, fixes[i].time.timeIntervalSince(l) < 10 { continue }
            out.append(fixes[i - 2].time)
        }
        return out
    }

    /// The moment the car passed closest to a place, if it came within reach.
    public func closest(lat: Double, lon: Double, within: Double) -> (time: Date, metres: Double)? {
        let p = Fix(time: .distantPast, lat: lat, lon: lon)
        var best: (Date, Double)?
        for (a, b) in zip(fixes, fixes.dropFirst()) {
            let gap = b.time.timeIntervalSince(a.time)
            let steps = gap <= 120 ? max(1, min(40, Int(a.metres(to: b) / 25))) : 1
            for s in 0...steps {
                let k = Double(s) / Double(steps)
                let d = p.metres(to: Fix(time: a.time, lat: a.lat + (b.lat - a.lat) * k, lon: a.lon + (b.lon - a.lon) * k))
                if d < best?.1 ?? .infinity { best = (a.time.addingTimeInterval(gap * k), d) }
            }
        }
        return best.flatMap { $0.1 <= within ? $0 : nil }
    }
}

public struct LogRow: Sendable, Identifiable {
    public let id: String, start: Date, end: Date, metres: Double?, top: Double?, events: Int
    public init(_ d: Drive, _ r: Route?) {
        id = d.id; start = d.start; end = d.end; events = d.marks.count
        metres = r.flatMap { $0.isEmpty ? nil : $0.distance }; top = r.flatMap { $0.isEmpty ? nil : $0.topSpeed }
    }
    public static func csv(_ rows: [LogRow]) -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_GB"); f.dateFormat = "yyyy-MM-dd HH:mm"
        return "Start,End,Minutes,Miles,Top speed mph,Events\r\n" + rows.map { r in
            let miles = r.metres.map { String(format: "%.1f", $0 / 1609.344) } ?? "", top = r.top.map { String(format: "%.0f", $0 * 2.236936) } ?? ""
            return "\(f.string(from: r.start)),\(f.string(from: r.end)),\(Int((r.end.timeIntervalSince(r.start) / 60).rounded())),\(miles),\(top),\(r.events)\r\n"
        }.joined()
    }
}

/// A moment the person marked.
public struct Bookmark: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID, time: Date, note: String
    public init(time: Date, note: String) { id = UUID(); self.time = time; self.note = note }
}

public enum Plate {
    /// UK plates in what the camera read, allowing for letters and numbers that look alike.
    public static func uk(_ text: String) -> String? {
        let t = Array(text.uppercased().filter { $0.isLetter || $0.isNumber }.filter(\.isASCII))
        guard t.count == 7 else { return nil }
        let toLetter: [Character: Character] = ["0": "O", "1": "I", "5": "S", "8": "B", "2": "Z", "6": "G", "4": "A"]
        let toDigit: [Character: Character] = ["O": "0", "I": "1", "S": "5", "B": "8", "Z": "2", "G": "6", "Q": "0", "D": "0", "L": "1", "A": "4", "T": "7"]
        var out = "", swaps = 0
        for (i, c) in t.enumerated() {
            if i == 2 || i == 3 {
                if c.isNumber { out.append(c) } else if let d = toDigit[c] { out.append(d); swaps += 1 } else { return nil }
            } else if c.isLetter { out.append(c) } else if let l = toLetter[c] { out.append(l); swaps += 1 } else { return nil }
        }
        // Too many guesses means it probably wasn't a plate.
        guard swaps <= 2 else { return nil }
        return String(out.prefix(4)) + " " + out.suffix(3)
    }
    /// Loose test for hiding plates: better to hide a road sign than miss a plate.
    public static func maybe(_ text: String) -> Bool {
        let t = text.uppercased().filter { $0.isLetter || $0.isNumber }
        return (4...8).contains(t.count) && t.contains(where: \.isNumber) && t.contains(where: \.isLetter)
    }
}

/// Small grey pictures, compared to tell whether anything moved.
public enum Motion {
    /// 0 for the same picture, 1 for completely different. Ignores overall brightness changes.
    public static func difference(_ a: [UInt8], _ b: [UInt8]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 1 }
        let ma = a.reduce(0) { $0 + Int($1) } / a.count, mb = b.reduce(0) { $0 + Int($1) } / b.count
        var sum = 0
        for i in a.indices { sum += min(80, abs((Int(a[i]) - ma) - (Int(b[i]) - mb))) }
        return Double(sum) / Double(a.count * 80)
    }
}

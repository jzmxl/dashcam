import Foundation

/// A point on the map.
public struct Geo: Codable, Hashable, Sendable {
    public var lat: Double, lon: Double
    public init(lat: Double, lon: Double) { self.lat = lat; self.lon = lon }
    public init(_ f: Fix) { lat = f.lat; lon = f.lon }
    private static let r = 6_371_000.0 * Double.pi / 180
    /// Metres east and north from here. Good to a few parts in a thousand over a few miles.
    func offset(to o: Geo) -> (x: Double, y: Double) { ((o.lon - lon) * Geo.r * cos((lat + o.lat) / 2 * .pi / 180), (o.lat - lat) * Geo.r) }
    public func metres(to o: Geo) -> Double { let d = offset(to: o); return (d.x * d.x + d.y * d.y).squareRoot() }
    func toward(_ o: Geo, _ k: Double) -> Geo { Geo(lat: lat + (o.lat - lat) * k, lon: lon + (o.lon - lon) * k) }
}

/// The path of a drive, and how far along it the car was at each report.
public struct RoadLine: Codable, Equatable, Sendable {
    public struct Key: Codable, Equatable, Sendable { public var time: Date, metres: Double }
    public private(set) var line: [Geo] = []
    public private(set) var keys: [Key] = []
    /// The part of the drive that was placed on real roads, from 0 to 1.
    public internal(set) var placed = 0.0
    private var length = 0.0

    mutating func add(_ g: Geo) { if let l = line.last { let d = l.metres(to: g); if d < 0.05 { return }; length += d }; line.append(g) }
    mutating func mark(_ t: Date) {
        if let k = keys.last, t.timeIntervalSince(k.time) < 0.4 { return }
        keys.append(Key(time: t, metres: length))
    }

    /// Reports with a move in between, each with the times it was still there.
    struct Stop { var fix: Fix, times: [Date] }
    static func stops(_ r: Route) -> [Stop] {
        // Reports every second wander less than reports every quarter of a minute.
        let quick = r.fixes.count > 1 && r.fixes.last!.time.timeIntervalSince(r.fixes[0].time) / Double(r.fixes.count - 1) < 4, least = quick ? 5.0 : 15
        var out: [Stop] = []
        for f in r.fixes {
            if let l = out.last, Geo(l.fix).metres(to: Geo(f)) < least { out[out.count - 1].times.append(f.time) } else { out.append(Stop(fix: f, times: [f.time])) }
        }
        return out
    }
    mutating func arrive(_ s: Stop) {
        mark(s.times[0])
        // A second report from the same spot means it stood there. One alone, moments later, is only slow going.
        if let l = s.times.last, l.timeIntervalSince(s.times[0]) >= 3 { mark(l) }
    }

    /// A smooth line through the reports themselves.
    public static func curve(_ r: Route) -> RoadLine {
        let s = stops(r); var out = RoadLine()
        for i in s.indices {
            if i > 0 { for g in bend(s, i - 1) { out.add(g) } } else { out.add(Geo(s[0].fix)) }
            out.arrive(s[i])
        }
        return out
    }
    /// From one report to the next, leaning on the ones either side.
    static func bend(_ s: [Stop], _ i: Int) -> [Geo] {
        let a = Geo(s[i].fix), b = Geo(s[i + 1].fix), before = i > 0 ? Geo(s[i - 1].fix) : a, after = i + 2 < s.count ? Geo(s[i + 2].fix) : b
        let e = a.offset(to: b), d = (e.x * e.x + e.y * e.y).squareRoot()
        func lean(_ p: Geo, _ q: Geo) -> (x: Double, y: Double) {
            // Never lean harder than the step itself is long, or tight corners loop.
            let v = p.offset(to: q), n = (v.x * v.x + v.y * v.y).squareRoot(); return n < 1 ? (e.x, e.y) : (v.x / n * d * 0.75, v.y / n * d * 0.75)
        }
        let m = lean(before, b), n = lean(a, after), steps = max(1, min(60, Int(d / 8))), wide = 111_194.9 * cos((a.lat + b.lat) / 2 * Double.pi / 180)
        return (1...steps).map { j -> Geo in
            let t = Double(j) / Double(steps), t2 = t * t, t3 = t2 * t
            let h1 = t3 - 2 * t2 + t, h2 = 3 * t2 - 2 * t3, h3 = t3 - t2
            let x: Double = h1 * m.x + h2 * e.x + h3 * n.x, y: Double = h1 * m.y + h2 * e.y + h3 * n.y
            return Geo(lat: a.lat + y / 111_194.9, lon: a.lon + x / wide)
        }
    }
}

/// Puts a drive on real roads by asking for directions between points it passed, and refusing any that don't fit the rest.
public enum RoadMatcher {
    public typealias Ask = @Sendable (Geo, Geo) async -> [Geo]?

    public static func match(_ r: Route, limit: Int, ask: Ask) async -> RoadLine {
        let s = RoadLine.stops(r)
        guard s.count > 1 else { return .curve(r) }
        var out = RoadLine(), asked = 0, good = 0.0, all = 0.0
        out.add(Geo(s[0].fix)); out.arrive(s[0])
        let step = max(10, Int((Double(s.count) / Double(max(1, limit)) * 1.8).rounded(.up)))
        // Worked through from the front, so the pieces join in order.
        var todo: [(Int, Int)] = stride(from: 0, to: s.count - 1, by: step).map { ($0, min($0 + step, s.count - 1)) }.reversed()
        while let (i, j) = todo.popLast() {
            let chain = (i..<j).reduce(0.0) { $0 + Geo(s[$1].fix).metres(to: Geo(s[$1 + 1].fix)) }
            var split = (i + j) / 2
            if asked < limit, !Task.isCancelled, chain > 25 {
                asked += 1
                if let p = await ask(Geo(s[i].fix), Geo(s[j].fix)), p.count > 1 {
                    let f = fit(p, s, i, j, chain)
                    if let at = f.at {
                        lay(p, at, s, i, j, &out); good += chain; all += chain; continue
                    }
                    if f.worst > i, f.worst < j { split = f.worst }
                }
            }
            if j - i > 1, asked < limit, !Task.isCancelled { todo.append((split, j)); todo.append((i, split)); continue }
            for k in i..<j { for g in RoadLine.bend(s, k) { out.add(g) }; out.arrive(s[k + 1]) }
            all += chain
        }
        out.placed = all > 0 ? good / all : 0
        return out
    }

    /// How far along the road each report sits, or the report that fits worst.
    private static func fit(_ p: [Geo], _ s: [RoadLine.Stop], _ i: Int, _ j: Int, _ chain: Double) -> (at: [Double]?, worst: Int) {
        var sums = [0.0]; for (a, b) in zip(p, p.dropFirst()) { sums.append(sums.last! + a.metres(to: b)) }
        guard sums.last! <= chain * 1.4 + 80 else { return (nil, i) }
        var at: [Double] = [], worst = i, far = 0.0, from = 0.0
        for k in i...j {
            let g = Geo(s[k].fix), hop = k > i ? Geo(s[k - 1].fix).metres(to: g) : 0
            var best = (from, Double.infinity)
            for n in 0..<p.count - 1 where sums[n + 1] >= from && sums[n] <= from + hop * 2 + 90 {
                let e = p[n].offset(to: p[n + 1]), v = p[n].offset(to: g), l = max(0.01, e.x * e.x + e.y * e.y)
                let t = max(0, min(1, (v.x * e.x + v.y * e.y) / l)), d = p[n].toward(p[n + 1], t).metres(to: g), m = sums[n] + (sums[n + 1] - sums[n]) * t
                if m >= from, d < best.1 { best = (m, d) }
            }
            if best.1 > far { far = best.1; worst = k }
            at.append(best.0); from = best.0
        }
        return (far <= 40 ? at : nil, worst)
    }
    private static func lay(_ p: [Geo], _ at: [Double], _ s: [RoadLine.Stop], _ i: Int, _ j: Int, _ out: inout RoadLine) {
        var sum = 0.0, k = 1
        for (a, b) in zip(p, p.dropFirst()) {
            let d = a.metres(to: b)
            while k < at.count - 1, at[k] <= sum + d { out.add(a.toward(b, d > 0 ? max(0, (at[k] - sum) / d) : 0)); out.arrive(s[i + k]); k += 1 }
            if sum + d > at[at.count - 1] { out.add(a.toward(b, max(0, (at[at.count - 1] - sum) / d))); break }
            if sum + d > at[0] { out.add(b) }
            sum += d
        }
        while k < at.count - 1 { out.arrive(s[i + k]); k += 1 }
        out.arrive(s[j])
    }
}

public struct Moment: Sendable {
    /// Heading is in degrees from north, speed in metres per second.
    public var lat: Double, lon: Double, heading: Double, speed: Double, metres: Double
}

/// A drive that can be asked where the car was at any instant, with no jumps between reports.
public struct Track: Sendable {
    public let line: [Geo], start: Date, end: Date
    private let sums: [Double]
    /// How far along the car was, every half second.
    private let ticks: [Double]
    private static let tick = 0.5
    public var distance: Double { sums.last! }
    public var length: TimeInterval { end.timeIntervalSince(start) }

    public init?(_ r: RoadLine) {
        guard r.line.count > 1, r.keys.count > 1 else { return nil }
        line = r.line; start = r.keys[0].time; end = r.keys.last!.time
        var s = [0.0]; for (a, b) in zip(r.line, r.line.dropFirst()) { s.append(s.last! + a.metres(to: b)) }
        guard s.last! > 30 else { return nil }
        sums = s
        let t = r.keys.map { $0.time.timeIntervalSince(r.keys[0].time) }, d = r.keys.map { min($0.metres, s.last!) }
        // A curve that is smooth and never goes backwards (Fritsch and Carlson).
        let n = t.count
        var step = [Double](repeating: 0, count: n - 1), m = [Double](repeating: 0, count: n)
        for i in 0..<n - 1 { let rise = d[i + 1] - d[i], run = t[i + 1] - t[i]; step[i] = rise / run }
        m[0] = step[0]; m[n - 1] = step[n - 2]
        if n > 2 {
            for i in 1..<n - 1 where step[i - 1] > 0 && step[i] > 0 {
                let a: Double = t[i] - t[i - 1], b: Double = t[i + 1] - t[i]
                let w: Double = 2 * b + a, v: Double = b + 2 * a
                let under: Double = w / step[i - 1] + v / step[i]
                m[i] = (w + v) / under
            }
        }
        func raw(_ x: Double) -> Double {
            if x >= t[n - 1] { return d[n - 1] }
            let i = Track.index(t, x), h = t[i + 1] - t[i], u = (x - t[i]) / h, u2 = u * u, u3 = u2 * u
            let a: Double = (2 * u3 - 3 * u2 + 1) * d[i], b: Double = (u3 - 2 * u2 + u) * h * m[i]
            let c: Double = (3 * u2 - 2 * u3) * d[i + 1], e: Double = (u3 - u2) * h * m[i + 1]
            return a + b + c + e
        }
        let count = Int((t[n - 1] / Track.tick).rounded(.up)) + 1
        let rough = (0..<count).map { raw(Double($0) * Track.tick) }
        // Reports arrive a second or three out, which would make the car lurch. Averaging nearby moments evens that out
        // and still never goes backwards. The further apart the reports, the more it takes.
        let gaps = (0..<n - 1).map { t[$0 + 1] - t[$0] }.sorted(), wide = max(0.8, min(5, gaps[gaps.count / 2] * 0.32)) / Track.tick
        let reach = Int(wide * 3), weight = (0...reach).map { exp(-Double($0 * $0) / (2 * wide * wide)) }
        var smooth = rough
        for i in rough.indices {
            var sum = rough[i], all = 1.0
            for k in 1...max(1, reach) where k <= reach {
                // Past either end, mirrored, so the drive still starts and stops where it did.
                let lo = i - k >= 0 ? rough[i - k] : 2 * rough[0] - rough[min(count - 1, k - i)]
                let hi = i + k < count ? rough[i + k] : 2 * rough[count - 1] - rough[max(0, 2 * (count - 1) - i - k)]
                sum += (lo + hi) * weight[k]; all += 2 * weight[k]
            }
            smooth[i] = max(0, min(s.last!, sum / all))
        }
        ticks = smooth
    }

    private static func index(_ a: [Double], _ x: Double) -> Int {
        var lo = 0, hi = a.count - 1
        while hi - lo > 1 { let m = (lo + hi) / 2; if a[m] <= x { lo = m } else { hi = m } }
        return lo
    }
    private func metres(_ x: Double) -> Double {
        let k = max(0, x / Track.tick), i = Int(k)
        return i + 1 < ticks.count ? ticks[i] + (ticks[i + 1] - ticks[i]) * (k - Double(i)) : ticks.last!
    }
    public func point(_ m: Double) -> Geo {
        let m = max(0, min(distance, m)), i = Track.index(sums, m), d = sums[i + 1] - sums[i]
        return line[i].toward(line[i + 1], d > 0 ? (m - sums[i]) / d : 0)
    }
    /// The way the road runs, taken over a few metres either side.
    public func heading(_ m: Double, reach: Double = 9) -> Double {
        let a = max(0, min(distance - reach, m - reach * 0.6)), v = point(a).offset(to: point(min(distance, a + reach * 2)))
        let h = atan2(v.x, v.y) * 180 / .pi; return h < 0 ? h + 360 : h
    }
    public func moment(_ t: Date) -> Moment {
        let x = t.timeIntervalSince(start), m = metres(x), p = point(m), a = max(0, x - 1.5), b = min(length, x + 1.5)
        return Moment(lat: p.lat, lon: p.lon, heading: heading(m), speed: b > a ? (metres(b) - metres(a)) / (b - a) : 0, metres: m)
    }

    public func metres(at t: Date) -> Double { metres(t.timeIntervalSince(start)) }
    /// The road between two distances along the drive.
    public func part(_ a: Double, _ b: Double) -> [Geo] {
        guard b > a else { return [] }
        let i = Track.index(sums, max(0, a)) + 1, j = Track.index(sums, min(distance, b))
        return [point(a)] + (i <= j ? Array(line[i...j]) : []) + [point(b)]
    }
    /// Where it stood for a quarter of a minute or more, not counting before setting off or after arriving.
    public var stops: [DateInterval] {
        var out: [DateInterval] = [], from: Double?
        for x in stride(from: 0.0, through: length, by: 1) {
            let still = metres(x + 1) - metres(x - 1) < 1.2
            if still { if from == nil { from = x } } else if let f = from {
                if f > 3, x - f >= 15 { out.append(DateInterval(start: start.addingTimeInterval(f), end: start.addingTimeInterval(x))) }
                from = nil
            }
        }
        return out
    }

    /// The longest stretch that stays this far from where the drive began and ended.
    public func shareable(_ clear: Double) -> ClosedRange<Date>? {
        let a = line[0], b = line.last!, step = max(0.5, length / 6000)
        var best: (Double, Double)?, from: Double?
        func close(_ e: Double) { if let f = from, e - f > (best.map { $0.1 - $0.0 } ?? 0) { best = (f, e) }; from = nil }
        var x = 0.0
        while x <= length {
            let p = point(metres(x))
            if p.metres(to: a) > clear, p.metres(to: b) > clear { if from == nil { from = x } } else { close(x - step) }
            x += step
        }
        close(x - step)
        guard let r = best, metres(r.1) - metres(r.0) > 200 else { return nil }
        return start.addingTimeInterval(r.0)...start.addingTimeInterval(r.1)
    }
}

public enum Trips {
    /// Finds the journeys in a run of positions. Standing still for five minutes ends one.
    public static func split(_ raw: [Fix], pause: TimeInterval = 300, least: Double = 300) -> [Route] {
        let f = Route(raw).fixes
        var out: [Route] = [], run: [Fix] = [], anchor: Fix?, moved = Date.distantPast
        func close() {
            let r = Route(run.filter { $0.time <= moved }); run = []
            if r.fixes.count > 2, r.distance >= least { out.append(r) }
        }
        for (i, x) in f.enumerated() {
            guard let a = anchor else { anchor = x; continue }
            if Geo(a).metres(to: Geo(x)) < 25 { if !run.isEmpty { run.append(x) }; continue }
            if !run.isEmpty, x.time.timeIntervalSince(moved) > pause { close() }
            if run.isEmpty {
                // The last report before setting off can be minutes old. The car hadn't left yet.
                var p = f[i - 1]; p.time = max(p.time, x.time.addingTimeInterval(-max(20, Geo(a).metres(to: Geo(x)) / 8))); run = [p]
            }
            run.append(x); moved = x.time; anchor = x
        }
        close()
        return out
    }
}

/// What the car said about itself along the way.
public struct CarLog: Codable, Equatable, Sendable {
    public struct Reading: Codable, Equatable, Sendable { public var time: Date, value: Double; public init(time: Date, value: Double) { self.time = time; self.value = value } }
    /// Battery in percent, engine in turns a minute. Zero turns means it's running on the battery.
    public var battery: [Reading], engine: [Reading]
    public init(battery: [Reading] = [], engine: [Reading] = []) { self.battery = battery; self.engine = engine }

    private static func last(_ r: [Reading], _ t: Date) -> Double? { r.last { $0.time <= t }?.value }
    public func battery(at t: Date) -> Int? { CarLog.last(battery, t).map { Int($0.rounded()) } }
    public func petrol(at t: Date) -> Bool { (CarLog.last(engine, t) ?? 0) > 0 }
    public func petrolSpans(_ a: Date, _ b: Date) -> [DateInterval] {
        var out: [DateInterval] = [], from: Date? = petrol(at: a) ? a : nil
        for r in engine where r.time > a && r.time < b {
            if r.value > 0 { if from == nil { from = r.time } } else if let f = from { out.append(DateInterval(start: f, end: r.time)); from = nil }
        }
        if let f = from { out.append(DateInterval(start: f, end: b)) }
        return out
    }
}

public struct Visit: Codable, Sendable {
    public var fixes: [Fix], log: CarLog
    public init(fixes: [Fix], log: CarLog) { self.fixes = fixes; self.log = log }
}

extension HomeAssistant {
    /// Positions with the car's battery and engine readings, when the tracker's name leads to them.
    public func visit(_ tracker: String, from: Date, to: Date) async throws -> Visit {
        var stem = String(tracker.dropFirst("device_tracker.".count)); if stem.hasSuffix("_location") { stem = String(stem.dropLast(9)) }
        let ids = [tracker, "sensor.\(stem)_battery", "sensor.\(stem)_engine_speed", "sensor.\(stem)_car_reported_at"]
        return Self.read(try await history(ids, from: from, to: to), ids)
    }
    static func read(_ lists: [String: [[String: Any]]], _ ids: [String]) -> Visit {
        func readings(_ id: String) -> [CarLog.Reading] {
            (lists[id] ?? []).compactMap { s in
                guard let v = (s["state"] as? String).flatMap(Double.init), let t = Self.when(s) else { return nil }
                return CarLog.Reading(time: t, value: v)
            }
        }
        // The car's own time for a report beats the moment Home Assistant heard about it.
        let said = (lists[ids[3]] ?? []).compactMap { s -> (Date, Date)? in
            guard let heard = Self.when(s), let own = (s["state"] as? String).flatMap(Self.date), (0...60).contains(heard.timeIntervalSince(own)) else { return nil }
            return (heard, own)
        }
        var n = 0, fixes: [Fix] = [], last: Fix?
        for f in (lists[ids[0]] ?? []).compactMap(Self.fix) {
            while n < said.count, said[n].0 < f.time.addingTimeInterval(-1.5) { n += 1 }
            let own = n < said.count && said[n].0 <= f.time.addingTimeInterval(1.5) ? said[n].1 : nil
            defer { last = f }
            // The same place with no newer report is an old one heard again. Counting it would look like braking to a stop.
            if own == nil, !said.isEmpty, let l = last, l.lat == f.lat, l.lon == f.lon { continue }
            var g = f; g.time = own ?? f.time; fixes.append(g)
        }
        return Visit(fixes: Self.steady(fixes), log: CarLog(battery: readings(ids[1]), engine: readings(ids[2])))
    }
    /// Puts right a report whose time is plainly off: a crawl then a leap, or the reverse, in the middle of steady driving.
    /// The place is kept, as it's still somewhere the car went.
    static func steady(_ raw: [Fix]) -> [Fix] {
        var f = raw.sorted { $0.time < $1.time }
        guard f.count > 4 else { return f }
        func far(_ a: Int, _ b: Int) -> Double { Geo(f[a]).metres(to: Geo(f[b])) }
        func pace(_ a: Int, _ b: Int) -> Double { far(a, b) / max(0.5, f[b].time.timeIntervalSince(f[a].time)) }
        for _ in 0..<3 {
            for i in 2..<f.count - 2 {
                let one = far(i - 1, i), two = far(i, i + 1), gap = f[i + 1].time.timeIntervalSince(f[i - 1].time)
                guard gap < 70, one + two > 0 else { continue }
                let across = (one + two) / max(1, gap), before = pace(i - 1, i), after = pace(i, i + 1)
                let calm = across > 6 && min(abs(pace(i - 2, i - 1) - across), abs(pace(i + 1, i + 2) - across)) < across * 0.2
                if calm, min(before, after) < across * 0.8, max(before, after) > across * 1.2 { f[i].time = f[i - 1].time.addingTimeInterval(gap * one / (one + two)) }
            }
        }
        return f
    }
    static func when(_ s: [String: Any]) -> Date? { (s["last_updated"] as? String ?? s["last_changed"] as? String).flatMap(date) }
}

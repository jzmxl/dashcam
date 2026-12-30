import AVFoundation
import Combine
import DashKit
import MapKit
import SwiftUI

enum ReplayLook: String, CaseIterable, Identifiable {
    case chase, split, trip
    var id: String { rawValue }
    var name: String { switch self { case .chase: return "Behind the car"; case .split: return "Clip and map"; case .trip: return "Whole trip" } }
    var short: String { switch self { case .chase: return "Behind"; case .split: return "Clip"; case .trip: return "Trip" } }
    var icon: String { switch self { case .chase: return "car.rear"; case .split: return "rectangle.split.1x2"; case .trip: return "point.topleft.down.to.point.bottomright.curvepath" } }
}

/// What's needed to replay one journey, kept so it opens at once the next time.
struct ReplayFile: Codable {
    var road: RoadLine
    var log: CarLog
    var exact: Bool
    private static let folder: URL = { let u = Journal.folder.appendingPathComponent("Replays"); try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true); return u }()
    static func read(_ id: String) -> ReplayFile? { (try? Data(contentsOf: folder.appendingPathComponent(id + ".json"))).flatMap { try? JSONDecoder().decode(ReplayFile.self, from: $0) } }
    func write(_ id: String) { try? JSONEncoder().encode(self).write(to: Self.folder.appendingPathComponent(id + ".json")) }
    static func forgetAll() { for u in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] { try? FileManager.default.removeItem(at: u) } }
}

/// Saved clips, played wherever they fall in an old drive.
@MainActor final class Reel: ObservableObject {
    let player = AVPlayer()
    let clips: [SaveJob]
    @Published private(set) var current: SaveJob?
    private var seeking = false
    init(_ jobs: [SaveJob], from: Date, to: Date) {
        clips = Self.within(jobs, from, to)
    }
    static func within(_ jobs: [SaveJob], _ from: Date, _ to: Date) -> [SaveJob] {
        jobs.filter { $0.isDone && $0.edited != true && $0.cleared != true && $0.seconds > 0 && $0.recorded < to && $0.recorded.addingTimeInterval($0.seconds) > from }
            .sorted { $0.side == .front && $1.side == .rear }
    }
    func clip(at t: Date) -> SaveJob? { clips.first { $0.recorded <= t && t < $0.recorded.addingTimeInterval($0.seconds) } }
    func follow(_ t: Date, playing: Bool, rate: Double) {
        let c = clip(at: t)
        if c?.id != current?.id {
            current = c
            if let u = c?.url { player.replaceCurrentItem(with: AVPlayerItem(url: u)) } else { player.replaceCurrentItem(with: nil) }
        }
        guard let c = c else { return }
        let want = t.timeIntervalSince(c.recorded), slack = playing ? 0.5 * max(1, rate) : 0.05
        if !seeking, abs(player.currentTime().seconds - want) > slack {
            seeking = true
            player.seek(to: CMTime(seconds: want, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in DispatchQueue.main.async { self?.seeking = false } }
        }
        let r: Float = playing ? Float(rate) : 0
        if player.rate != r { player.rate = r }
    }
    func close() { player.pause(); player.replaceCurrentItem(with: nil) }
}

@MainActor final class ReplayModel: ObservableObject {
    struct Jump: Identifiable { let time: Date, title: String, icon: String, warm: Bool; var id: String { "\(time.timeIntervalSince1970)\(icon)" } }
    /// A drive with footage on the card, or a trip that Home Assistant remembers.
    enum Source { case drive(Drive, at: TimeInterval), trip(Visit) }

    @Published private(set) var track: Track?
    @Published private(set) var log = CarLog()
    @Published private(set) var problem: String?
    /// True when the phone recorded the route, so speed is measured and not worked out.
    @Published private(set) var exact = false
    @Published private(set) var now: Date
    @Published private(set) var playing = false
    @Published private(set) var jumps: [Jump] = []
    /// Speed along the way in mph, for the graph.
    @Published private(set) var graph: [Double] = []
    /// Goes up when the map has something new to draw.
    @Published private(set) var version = 0
    @Published var rate = 1.0 { didSet { player?.rate = Float(rate) } }
    @Published var satellite: Bool { didSet { UserDefaults.standard.set(satellite, forKey: "replaySatellite") } }
    /// Seconds to move the map ahead of the clip, for a camera clock that is off.
    @Published var shift: Double { didSet { UserDefaults.standard.set(shift, forKey: "replayShift") } }
    @Published private(set) var look: ReplayLook
    let source: Source, player: DrivePlayer?, reel: Reel?
    let start: Date, end: Date
    private var time: Date
    private var bag: Set<AnyCancellable> = []
    private var work: Task<Void, Never>?

    init(_ s: Source, hub: Hub, saver: Saver) {
        source = s
        let store = UserDefaults.standard
        satellite = store.bool(forKey: "replaySatellite"); shift = store.double(forKey: "replayShift")
        look = (Launch.value("-look") ?? store.string(forKey: "replayLook")).flatMap(ReplayLook.init(rawValue:)) ?? .chase
        switch s {
        case .drive(let d, let at):
            let p = DrivePlayer(d, hub: hub)
            player = p; reel = nil; start = d.start; end = d.end; time = d.start.addingTimeInterval(at); now = time
            p.seek(at)
        case .trip(let v):
            player = nil; start = v.fixes.first?.time ?? Date(); end = v.fixes.last?.time ?? Date(); time = start; now = start
            reel = Reel(saver.jobs, from: start, to: end)
        }
        player?.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &bag)
        reel?.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &bag)
    }
    func close() { work?.cancel(); player?.close(); reel?.close() }

    // MARK: Time

    /// The clip leads when there is one that can play. Otherwise the replay keeps its own time.
    private var led: Bool { player != nil && player?.problem == nil && look != .trip }
    private var pace: Double { look == .trip ? max(4, end.timeIntervalSince(start) / 40) * rate : rate }
    var length: TimeInterval { max(1, end.timeIntervalSince(start)) }

    /// Called for every picture the screen draws. Gives back the moment the map should show.
    func step(_ dt: Double) -> Date {
        if led, let p = player {
            time = start.addingTimeInterval(p.live)
            if playing, !p.playing { playing = false }
        } else if playing {
            time = min(end, time.addingTimeInterval(dt * pace))
            if time >= end { playing = false }
        }
        if look != .trip { reel?.follow(time, playing: playing, rate: rate) } else { reel?.follow(time, playing: false, rate: 1) }
        if abs(now.timeIntervalSince(time)) >= 0.1 * max(1, pace / 4) { now = time }
        return onMap(time)
    }
    func onMap(_ t: Date) -> Date { player == nil ? t : t.addingTimeInterval(shift) }
    func toggle() { playing ? pause() : play() }
    func play() {
        if time >= end.addingTimeInterval(-0.5) { seek(start) }
        playing = true
        if look != .trip { player?.rate = Float(rate); player?.play() }
    }
    func pause() { playing = false; player?.pause() }
    func seek(_ t: Date, exact: Bool = true) {
        time = max(start, min(end, t)); now = time
        if look != .trip { player?.seek(time.timeIntervalSince(start), exact: exact) }
    }
    func show(_ l: ReplayLook) {
        guard l != look else { return }
        let was = look; look = l
        UserDefaults.standard.set(l.rawValue, forKey: "replayLook")
        guard let p = player else { return }
        if l == .trip { p.pause() } else if was == .trip { p.seek(time.timeIntervalSince(start)); if playing { p.play() } }
    }

    // MARK: Reading off

    var here: Moment? { track?.moment(onMap(now)) }
    var mph: Int? { here.map { Int(($0.speed * 2.236936).rounded()) } }
    var battery: Int? { log.battery(at: onMap(now)) }
    var knowsEngine: Bool { !log.engine.isEmpty }
    var petrol: Bool { log.petrol(at: onMap(now)) }

    // MARK: Getting the route

    func load(_ routes: Routes) {
        guard work == nil else { return }
        work = Task { await find(routes) }
    }
    private func find(_ routes: Routes) async {
        var id = "", raw = Route([]), said = CarLog(), phone = false, settled = true
        switch source {
        case .drive(let d, _):
            id = d.id; settled = Date().timeIntervalSince(d.end) > 600
            if let f = ReplayFile.read(id) { use(f.road, f.log, f.exact); return }
            if routes.route(d) == nil { await routes.load([d]) }
            raw = routes.route(d) ?? raw
            phone = raw.fixes.count > 1 && raw.fixes.last!.time.timeIntervalSince(raw.fixes[0].time) / Double(raw.fixes.count) < 4
            if let h = routes.home, !routes.tracker.isEmpty {
                if let v = try? await h.visit(routes.tracker, from: d.start, to: d.end) { said = v.log; if !phone { raw = Route(v.fixes) } } else { settled = false }
            }
        case .trip(let v):
            id = "trip-\(Int(v.fixes.first?.time.timeIntervalSince1970 ?? 0))"
            if let f = ReplayFile.read(id) { use(f.road, f.log, f.exact); return }
            raw = Route(v.fixes); said = v.log
        }
        let rough = RoadLine.curve(raw)
        guard use(rough, said, phone) else { problem = "There's no route for this drive, so it can't be replayed."; return }
        var road = rough
        if !phone {
            // Plays along the rough line meanwhile, and moves onto the roads when they're found.
            road = await RoadMatcher.match(raw, limit: 45, ask: Directions.ask)
            guard !Task.isCancelled else { return }
            if road.placed > 0 { use(road, said, phone) } else { settled = false }
        }
        if settled { ReplayFile(road: road, log: said, exact: phone).write(id) }
    }
    @discardableResult private func use(_ r: RoadLine, _ l: CarLog, _ e: Bool) -> Bool {
        guard let t = Track(r) else { return false }
        track = t; log = l; exact = e; version += 1
        let n = 160
        graph = (0...n).map { t.moment(onMap(start.addingTimeInterval(length * Double($0) / Double(n)))).speed * 2.236936 }
        var j = t.stops.map { Jump(time: $0.start.addingTimeInterval(-shiftNow), title: "Stopped for \(Say.long($0.duration))", icon: "pause.circle", warm: false) }
        j += l.petrolSpans(t.start, t.end).filter { $0.start > t.start }.map { Jump(time: $0.start.addingTimeInterval(-shiftNow), title: "Petrol engine started", icon: "fuelpump", warm: true) }
        if case .drive(let d, _) = source { j += d.marks.map { Jump(time: $0.start, title: "Camera event", icon: "exclamationmark.triangle", warm: true) } }
        jumps = j.filter { $0.time >= start && $0.time <= end }.sorted { $0.time < $1.time }
        return true
    }
    private var shiftNow: Double { player == nil ? 0 : shift }
}

enum Directions {
    /// Apple's driving directions between two points. Waits its turn when Apple asks it to slow down.
    @Sendable static func ask(_ a: Geo, _ b: Geo) async -> [Geo]? {
        for _ in 0..<4 {
            let r = MKDirections.Request(); r.transportType = .automobile
            r.source = MKMapItem(placemark: MKPlacemark(coordinate: .init(latitude: a.lat, longitude: a.lon)))
            r.destination = MKMapItem(placemark: MKPlacemark(coordinate: .init(latitude: b.lat, longitude: b.lon)))
            do {
                guard let line = try await MKDirections(request: r).calculate().routes.first?.polyline else { return nil }
                var c = [CLLocationCoordinate2D](repeating: .init(), count: line.pointCount)
                line.getCoordinates(&c, range: NSRange(location: 0, length: line.pointCount))
                return c.map { Geo(lat: $0.latitude, lon: $0.longitude) }
            } catch {
                guard (error as? MKError)?.code == .loadingThrottled, !Task.isCancelled else { return nil }
                try? await Task.sleep(nanoseconds: 20_000_000_000)
            }
        }
        return nil
    }
}

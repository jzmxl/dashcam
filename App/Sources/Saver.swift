import BackgroundTasks
import DashKit
import Photos
import SwiftUI

struct SaveJob: Codable, Identifiable, Equatable {
    struct Piece: Codable, Equatable {
        var file: CamFile
        var from: TimeInterval
        var to: TimeInterval
    }
    enum State: Codable, Equatable { case queued, saving, waiting(String), done(String), failed(String) }
    var id: UUID
    var title: String
    var side: Side
    var recorded: Date
    var seconds: TimeInterval
    var pieces: [Piece]
    /// For "Save last 30 seconds": the moment wanted, before the camera has finished writing it.
    var window: DateInterval?
    var state: State
    var got: Int64
    var total: Int64
    var asked: Date
    /// Added later, so older saved lists still open.
    var locked: Bool?
    var backedUp: Date?
    var cleared: Bool?
    var edited: Bool?
    var fileName: String? { if case .done(let n) = state { return n }; return nil }
    var url: URL? { fileName.map(Saver.url) }

    init(title: String, side: Side, recorded: Date, seconds: TimeInterval, pieces: [Piece] = [], window: DateInterval? = nil) {
        id = UUID(); self.title = title; self.side = side; self.recorded = recorded; self.seconds = seconds
        self.pieces = pieces; self.window = window; state = .queued; got = 0; total = 0; asked = Date()
    }
    var isDone: Bool { if case .done = state { return true }; return false }
    var isFailed: Bool { if case .failed = state { return true }; return false }
    var part: Double { total > 0 ? min(1, Double(got) / Double(total)) : 0 }
}

/// Saves clips one after another and carries on after a dropped connection.
@MainActor final class Saver: ObservableObject {
    @Published private(set) var jobs: [SaveJob] = [] { didSet { try? JSONEncoder().encode(jobs).write(to: Self.file) } }
    @Published private(set) var history: [Double] = []
    @Published var paused = false { didSet { if paused { task?.cancel() } else { go() } } }
    @AppStorage("photos") var addToPhotos = true
    private static let file = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("saves.json")
    static let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Saved")
    private let hub: Hub
    private var task: Task<Void, Never>?
    private var grace = UIBackgroundTaskIdentifier.invalid
    private var onDone: [() -> Void] = []
    private var progress: Progress?

    init(hub: Hub) {
        self.hub = hub
        try? FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: Self.file.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let d = try? Data(contentsOf: Self.file), let j = try? JSONDecoder().decode([SaveJob].self, from: d) { jobs = j.map { var x = $0; if x.state == .saving { x.state = .queued }; return x } }
        registerLongTask()
    }

    var active: [SaveJob] { jobs.filter { !$0.isDone } }
    var running: [SaveJob] { jobs.filter { !$0.isDone && !$0.isFailed } }
    var bytesLeft: Int64 { running.reduce(0) { $0 + max(0, $1.total - $1.got) } }
    static func url(_ name: String) -> URL { folder.appendingPathComponent(name) }

    func add(_ j: [SaveJob]) { jobs.insert(contentsOf: j.reversed(), at: 0); go(); askForMoreTime() }
    func save(_ shot: Shot, title: String) {
        add(Side.allCases.compactMap { s in shot.file(s).map { SaveJob(title: title, side: s, recorded: shot.start, seconds: 0, pieces: [.init(file: $0, from: 0, to: 3600)]) } })
    }
    func save(_ d: Drive, _ range: ClosedRange<TimeInterval>, sides: [Side]) {
        add(sides.compactMap { s in
            let p = Self.pieces(d, range, s)
            return p.isEmpty ? nil : SaveJob(title: "Drive", side: s, recorded: d.start.addingTimeInterval(range.lowerBound), seconds: range.upperBound - range.lowerBound, pieces: p)
        })
    }
    static func pieces(_ d: Drive, _ r: ClosedRange<TimeInterval>, _ s: Side) -> [SaveJob.Piece] {
        d.shots.indices.compactMap { i in
            let a = d.position(of: i, offset: 0), b = i + 1 < d.shots.count ? min(d.position(of: i + 1, offset: 0), a + d.clipLength + 2) : a + d.clipLength + 2
            guard let f = d.shots[i].file(s), r.lowerBound < b, r.upperBound > a else { return nil }
            // Running to the end of a clip means all of it, even if it's a touch longer than the camera's usual minute.
            let lag = d.shots[i].lag(s)
            return .init(file: f, from: max(0, r.lowerBound - a - lag), to: r.upperBound >= b ? 3600 : max(0.1, r.upperBound - a - lag))
        }
    }
    func saveLast(_ s: TimeInterval, side: Side) {
        let now = hub.cameraNow
        add([SaveJob(title: "Last \(Int(s)) seconds", side: side, recorded: now.addingTimeInterval(-s), seconds: s, window: DateInterval(start: now.addingTimeInterval(-s), end: now))])
    }
    /// Saves events that turned up since this was switched on.
    func autoSave(_ l: Library) {
        guard autoEvents, hub.link == .ready else { return }
        if autoSince == 0 { autoSince = Date().timeIntervalSince1970; return }
        for e in l.events.reversed() where e.start.timeIntervalSince1970 > autoSince && !saved(e) && hub.events.contains(e) && !autoDone.contains(e.id) {
            autoDone = Array((autoDone + [e.id]).suffix(400)); save(e, title: e.title)
        }
    }
    @AppStorage("autoEvents") var autoEvents = true
    @AppStorage("autoSince") private var autoSince = 0.0
    private var autoDone: [String] { get { UserDefaults.standard.stringArray(forKey: "autoDone") ?? [] } set { UserDefaults.standard.set(newValue, forKey: "autoDone") } }

    /// Takes in a video made in the app: an edit, a merge or a time-lapse.
    func adopt(_ file: URL, title: String, from: SaveJob?, side: Side, recorded: Date, seconds: TimeInterval) throws {
        var name = "\(Say.fileName(recorded)) \(title).mp4", n = 2
        while FileManager.default.fileExists(atPath: Self.url(name).path) { name = "\(Say.fileName(recorded)) \(title) \(n).mp4"; n += 1 }
        try FileManager.default.moveItem(at: file, to: Self.url(name))
        var j = SaveJob(title: title, side: side, recorded: recorded, seconds: seconds, pieces: from?.pieces ?? [])
        j.state = .done(name); j.edited = true
        j.total = Int64((try? Self.url(name).resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0); j.got = j.total
        jobs.insert(j, at: 0)
        if addToPhotos { Task { await Self.toPhotos(Self.url(name)) } }
    }
    func lock(_ j: SaveJob, _ on: Bool) { change(j.id) { $0.locked = on } }
    func backedUp(_ id: UUID, clear: Bool) {
        change(id) { $0.backedUp = Date() }
        guard clear, let j = jobs.first(where: { $0.id == id }), j.locked != true, let u = j.url else { return }
        try? FileManager.default.removeItem(at: u); change(id) { $0.cleared = true }
    }

    func retry(_ j: SaveJob) { change(j.id) { $0.state = .queued; $0.asked = Date() }; go() }
    func remove(_ j: SaveJob) {
        guard j.locked != true else { return }
        let current = j.state == .saving
        if case .done(let n) = j.state { try? FileManager.default.removeItem(at: Self.url(n)) }
        jobs.removeAll { $0.id == j.id }
        if current { task?.cancel() }
    }
    private func change(_ id: UUID, _ f: (inout SaveJob) -> Void) { if let i = jobs.firstIndex(where: { $0.id == id }) { f(&jobs[i]) } }

    func go() {
        guard task == nil, !paused, !running.isEmpty else { return }
        if grace == .invalid { grace = UIApplication.shared.beginBackgroundTask { self.endGrace() } }
        task = Task {
            let meter = Task { while !Task.isCancelled { let s = await hub.traffic.speed(); history = (history + [s]).suffix(40); try? await Task.sleep(nanoseconds: 1_000_000_000) } }
            while !Task.isCancelled, let j = jobs.last(where: { $0.state == .queued || $0.state == .saving }) ?? jobs.last(where: { if case .waiting = $0.state { return true }; return false }) { await work(j) }
            meter.cancel(); task = nil
            if running.isEmpty { onDone.forEach { $0() }; onDone = []; endGrace() } else if !paused { go() }
        }
    }
    private func endGrace() { if grace != .invalid { UIApplication.shared.endBackgroundTask(grace); grace = .invalid } }

    private func work(_ start: SaveJob) async {
        var j = start
        func wait(_ why: String, _ s: UInt64) async { change(j.id) { $0.state = .waiting(why) }; try? await Task.sleep(nanoseconds: s * 1_000_000_000) }
        do {
            if let w = j.window, j.pieces.isEmpty {
                guard hub.link == .ready else { return await wait("Waiting for the camera", 2) }
                await hub.refresh()
                guard let d = hub.library.drive(containing: w.end.addingTimeInterval(-1)) ?? hub.library.drive(containing: w.start) else { throw CameraError.stillRecording }
                let a = max(0, w.start.timeIntervalSince(d.start)), b = w.end.timeIntervalSince(d.start)
                // The minute that was being recorded has to be finished before it can be read.
                guard let last = d.shots.last(where: { $0.start <= w.end }), last.id != d.shots.last?.id || hub.cameraNow.timeIntervalSince(last.start) > d.clipLength + 8 else { throw CameraError.stillRecording }
                j.pieces = Self.pieces(d, a...max(a + 1, b), j.side)
                guard !j.pieces.isEmpty else { throw CameraError.noVideo }
            }
            change(j.id) { $0.state = .saving; $0.got = 0 }
            var parts: [Cutter.Part] = []
            for p in j.pieces { let r = try await hub.reader(p.file), m = try await r.index(); parts.append(.init(reader: r, movie: m, from: p.from, to: min(p.to, m.duration))) }
            let size = await Cutter.measure(parts)
            if let free = try? Self.folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage, free > 0, free < size.total + size.toFetch + 200_000_000 { throw CameraError.noSpace }
            change(j.id) { $0.total = max(1, size.toFetch); if $0.seconds == 0 { $0.seconds = parts.reduce(0) { $0 + $1.to - $1.from } } }
            progress?.totalUnitCount = 1000
            let name = "\(Say.fileName(j.recorded)) \(j.side == .front ? "Front" : "Rear").mp4", id = j.id, began = Date()
            try await Cutter.save(parts, recorded: j.recorded, to: Self.url(name), lanes: hub.lanes) { n in Task { @MainActor in
                self.change(id) { $0.got = min($0.total, $0.got + n) }
                self.progress?.completedUnitCount = Int64((self.jobs.first { $0.id == id }?.part ?? 1) * 1000)
            } }
            let took = -began.timeIntervalSinceNow
            if size.toFetch > 10_000_000, took > 2 { hub.measured(Double(size.toFetch) / took, lanes: hub.lanes) }
            change(j.id) { $0.state = .done(name); $0.total = size.total; $0.got = size.total; $0.pieces = j.pieces }
            if addToPhotos { await Self.toPhotos(Self.url(name)) }
        } catch {
            if Task.isCancelled || error is CancellationError { change(j.id) { if $0.state == .saving { $0.state = .queued } }; return }
            switch error as? CameraError {
            case .unreachable, .notPaired: await wait("Waiting for the camera", 3)
            case .stillRecording where j.asked.timeIntervalSinceNow > -900: await wait("Ready when the camera finishes this minute", 6)
            default: change(j.id) { $0.state = .failed(error.localizedDescription) }
            }
        }
    }

    static func toPhotos(_ u: URL) async {
        guard await PHPhotoLibrary.requestAuthorization(for: .addOnly) == .authorized else { return }
        try? await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: u) }
    }
    static func toPhotos(_ d: Data) async throws {
        guard await PHPhotoLibrary.requestAuthorization(for: .addOnly) == .authorized else { throw CameraError.cancelled }
        try await PHPhotoLibrary.shared().performChanges { PHAssetCreationRequest.forAsset().addResource(with: .photo, data: d, options: nil) }
    }

    // MARK: Carrying on with the screen off (iOS 26 and later)

    private static let long = "uk.co.jzmxl.dashcam.saving"
    private func registerLongTask() {
        #if compiler(>=6.2)
        guard #available(iOS 26.0, *) else { return }
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.long, using: .main) { t in
            guard let t = t as? BGContinuedProcessingTask else { t.setTaskCompleted(success: true); return }
            MainActor.assumeIsolated {
                self.progress = t.progress; t.progress.totalUnitCount = 1000
                t.expirationHandler = { DispatchQueue.main.async { t.setTaskCompleted(success: false) } }
                self.onDone.append { self.progress = nil; t.setTaskCompleted(success: true) }
                if self.running.isEmpty { self.onDone.forEach { $0() }; self.onDone = [] } else { self.go() }
            }
        }
        #endif
    }
    private func askForMoreTime() {
        #if compiler(>=6.2)
        guard #available(iOS 26.0, *), progress == nil else { return }
        let r = BGContinuedProcessingTaskRequest(identifier: Self.long, title: "Saving dashcam clips", subtitle: "From your A810")
        try? BGTaskScheduler.shared.submit(r)
        #endif
    }
}

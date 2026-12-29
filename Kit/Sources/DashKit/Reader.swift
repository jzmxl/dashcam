import Foundation

/// Lets playback go first: saves wait while the player is asking for video.
public actor Traffic {
    private var urgent = 0
    private var last = Date.distantPast
    private var window: [(Date, Int)] = []
    public init() {}
    func begin() { urgent += 1 }
    func end() { urgent -= 1; last = Date() }
    func quiet() async throws {
        while urgent > 0 || Date().timeIntervalSince(last) < 0.35 { try await Task.sleep(nanoseconds: 120_000_000) }
    }
    func count(_ n: Int) { window.append((Date(), n)); window.removeAll { $0.0.timeIntervalSinceNow < -4 } }
    /// Bytes per second over the last few seconds.
    public func speed() -> Double {
        window.removeAll { $0.0.timeIntervalSinceNow < -4 }
        guard let f = window.first else { return 0 }
        return Double(window.reduce(0) { $0 + $1.1 }) / max(1, -f.0.timeIntervalSinceNow)
    }
}

/// Reads a clip in blocks and keeps every block, so watching, cutting and saving never fetch the same bytes twice.
public actor ClipReader {
    public typealias Fetch = @Sendable (Range<Int64>) async throws -> Data
    public static let block: Int64 = 512 * 1024

    public nonisolated let size: Int64
    private let fetch: Fetch, traffic: Traffic
    private let data: URL, map: URL
    private let file: FileHandle
    private var have: [UInt8]
    private var flying: [Int: Task<Void, Error>] = [:]
    private var movie: Movie?

    public init(folder: URL, name: String, size: Int64, traffic: Traffic, fetch: @escaping Fetch) throws {
        self.size = size; self.fetch = fetch; self.traffic = traffic
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // The size is part of the name, so a file that was still growing never mixes with its finished self.
        data = folder.appendingPathComponent("\(name).\(size)"); map = folder.appendingPathComponent("\(name).\(size).map")
        let n = Int((size + Self.block - 1) / Self.block)
        if let m = try? Data(contentsOf: map), m.count == n, FileManager.default.fileExists(atPath: data.path) { have = [UInt8](m) }
        else {
            have = [UInt8](repeating: 0, count: n)
            guard FileManager.default.createFile(atPath: data.path, contents: nil) else { throw CameraError.noSpace }
        }
        file = try FileHandle(forUpdating: data)
    }
    deinit { try? file.close() }

    public var cachedBytes: Int64 { have.indices.reduce(0) { $0 + (have[$1] == 1 ? length($1) : 0) } }
    private func length(_ b: Int) -> Int64 { min(Self.block, size - Int64(b) * Self.block) }
    private func blocks(_ r: Range<Int64>) -> Range<Int> { r.isEmpty ? 0..<0 : Int(r.lowerBound / Self.block)..<Int((r.upperBound - 1) / Self.block) + 1 }
    private func clamp(_ r: Range<Int64>) -> Range<Int64> { max(0, min(r.lowerBound, size))..<max(0, min(r.upperBound, size)) }

    /// Bytes still to fetch for these ranges.
    public func missing(_ ranges: [Range<Int64>]) -> Int64 {
        Set(ranges.flatMap { Array(blocks(clamp($0))) }).reduce(0) { $0 + (have[$1] == 1 ? 0 : length($1)) }
    }

    private func load(_ run: Range<Int>) async throws {
        let from = Int64(run.lowerBound) * Self.block, to = min(size, Int64(run.upperBound) * Self.block)
        var wait: UInt64 = 300_000_000
        for attempt in 0... {
            do {
                let d = try await fetch(from..<to)
                guard d.count == Int(to - from) else { throw CameraError.badReply }
                do {
                    try file.seek(toOffset: UInt64(from)); try file.write(contentsOf: d)
                    for b in run { have[b] = 1 }
                    try Data(have).write(to: map)
                } catch { throw CameraError.noSpace }
                await traffic.count(d.count)
                return
            } catch let e {
                if e is CancellationError || e as? CameraError == .noSpace || attempt >= 3 { throw e }
                try await Task.sleep(nanoseconds: wait); wait *= 2
            }
        }
    }

    private func task(_ run: Range<Int>) -> Task<Void, Error> {
        let t = Task { try await self.load(run) }
        for b in run { flying[b] = t }
        Task { _ = await t.result; self.landed(run, t) }
        return t
    }
    private func landed(_ run: Range<Int>, _ t: Task<Void, Error>) { for b in run where flying[b] == t { flying[b] = nil } }

    /// Fetches whatever is missing, a few pieces at a time.
    public func fill(_ ranges: [Range<Int64>], lanes: Int = 3, first: Bool = false, progress: (@Sendable (Int64) -> Void)? = nil) async throws {
        var runs: [Range<Int>] = [], waits: [Task<Void, Error>] = []
        let limit = first ? 1 : 4
        for b in Set(ranges.flatMap { Array(blocks(clamp($0))) }).sorted() where have[b] == 0 {
            if let t = flying[b] { waits.append(t); continue }
            if let l = runs.last, l.upperBound == b, l.count < limit { runs[runs.count - 1] = l.lowerBound..<b + 1 } else { runs.append(b..<b + 1) }
        }
        if first { await traffic.begin() }
        do {
            try await withThrowingTaskGroup(of: Int64.self) { g in
                var next = 0
                func add() {
                    guard next < runs.count else { return }
                    let run = runs[next]; next += 1
                    g.addTask {
                        if !first { try await self.traffic.quiet() }
                        try Task.checkCancellation()
                        return try await self.bring(run)
                    }
                }
                for _ in 0..<max(1, lanes) { add() }
                while let n = try await g.next() { progress?(n); add() }
            }
            for t in waits { try await t.value }
        } catch { if first { await traffic.end() }; throw error }
        if first { await traffic.end() }
    }

    private func bring(_ run: Range<Int>) async throws -> Int64 {
        let need = run.filter { have[$0] == 0 }
        let total = run.reduce(Int64(0)) { $0 + length($1) }
        guard !need.isEmpty else { return total }
        if let t = flying[need[0]] { try await t.value; if need.count > 1 { return try await bring(run) }; return total }
        // Another reader may have started part of this run meanwhile; fetch up to there, then look again.
        var end = need[0] + 1
        while end < run.upperBound, have[end] == 0, flying[end] == nil { end += 1 }
        try await task(need[0]..<end).value
        if end < run.upperBound { _ = try await bring(end..<run.upperBound) }
        return total
    }

    public func read(_ range: Range<Int64>, first: Bool = true) async throws -> Data {
        let r = clamp(range)
        guard !r.isEmpty else { return Data() }
        try await fill([r], lanes: 2, first: first)
        try file.seek(toOffset: UInt64(r.lowerBound))
        guard let d = try file.read(upToCount: r.count), d.count == r.count else { throw CameraError.badReply }
        return d
    }

    /// The clip's index. Also relabels HEVC the way iPhones expect, which changes four bytes in our copy and no video.
    public func index() async throws -> Movie {
        if let m = movie { return m }
        let m = try await Movie.load(size: size) { try await self.read($0) }
        for at in m.relabel { try file.seek(toOffset: UInt64(at)); try file.write(contentsOf: Data("hvc1".utf8)) }
        movie = m
        return m
    }

    public static func clear(_ folder: URL, keeping bytes: Int64) {
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .totalFileAllocatedSizeKey, .fileSizeKey]
        var files = ((try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys))) ?? []).filter { $0.pathExtension != "map" }.map { u -> (URL, Date, Int64) in
            let v = try? u.resourceValues(forKeys: keys)
            return (u, v?.contentModificationDate ?? .distantPast, Int64(v?.totalFileAllocatedSize ?? v?.fileSize ?? 0))
        }.sorted { $0.1 < $1.1 }
        var total = files.reduce(0) { $0 + $1.2 }
        while total > bytes, let f = files.first {
            try? fm.removeItem(at: f.0); try? fm.removeItem(at: f.0.appendingPathExtension("map")); total -= f.2; files.removeFirst()
        }
    }
}

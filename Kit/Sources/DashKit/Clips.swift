import Foundation

public enum ClipKind: String, Codable, Sendable { case drive = "NO", event = "EV", parked = "PA" }
public enum Side: String, Codable, Sendable, CaseIterable { case front = "F", rear = "R" }

/// One video file on the camera's card.
public struct CamFile: Codable, Hashable, Sendable, Identifiable {
    public let name: String, folder: String
    public let size: Int64?
    public let kind: ClipKind, side: Side
    public let start: Date
    public var id: String { name }

    public init?(name: String, folder: String, size: Int64?) {
        // NO20261218-165016-054150F.MP4
        let parts = name.split(separator: ".")
        guard parts.count == 2, parts[1].uppercased() == "MP4", !folder.contains("/.s_"), !folder.contains(".."), !name.contains("/") else { return nil }
        let stem = String(parts[0])
        guard stem.count >= 25, let kind = ClipKind(rawValue: String(stem.prefix(2))), let side = Side(rawValue: String(stem.suffix(1))),
              let start = CamFile.date(String(stem.dropFirst(2).prefix(15))) else { return nil }
        self.name = name; self.folder = folder; self.size = size; self.kind = kind; self.side = side; self.start = start
    }

    static func date(_ s: String, zone: TimeZone = .current) -> Date? {
        let d = s.filter(\.isNumber)
        guard d.count == 14 else { return nil }
        let n = Array(d)
        func v(_ a: Int, _ b: Int) -> Int { Int(String(n[a..<b])) ?? -1 }
        var cal = Calendar(identifier: .gregorian); cal.timeZone = zone
        guard (2015...2099).contains(v(0, 4)), (1...12).contains(v(4, 6)), (1...31).contains(v(6, 8)) else { return nil }
        return cal.date(from: DateComponents(year: v(0, 4), month: v(4, 6), day: v(6, 8), hour: v(8, 10), minute: v(10, 12), second: v(12, 14)))
    }

    var trimmedFolder: String { var f = folder; while f.hasSuffix("/") { f.removeLast() }; return f }
    public var path: String { trimmedFolder + "/" + name }
    /// The small picture the camera keeps beside each clip.
    public var thumbnailPath: String { beside("THM") }
    /// Where a small copy of the video would be, on cameras that make one.
    public var previewPath: String { beside("MP4") }
    private func beside(_ kind: String) -> String {
        let f = trimmedFolder
        guard let i = f.lastIndex(of: "/") else { return path }
        let parent = String(f[...i]), last = String(f[f.index(after: i)...]), stem = String(name.dropLast(4))
        return "\(parent).s_\(last)/\(stem).\(kind)"
    }
}

/// The same moment from the front and rear cameras.
public struct Shot: Hashable, Sendable, Identifiable, Codable {
    public var front: CamFile?, rear: CamFile?
    public init(front: CamFile?, rear: CamFile?) { self.front = front; self.rear = rear }
    public var main: CamFile { front ?? rear! }
    public var id: String { main.name }
    public var start: Date { main.start }
    public var kind: ClipKind { main.kind }
    public func file(_ side: Side) -> CamFile? { side == .front ? front : rear }
    /// How much later this side's file starts, going by the camera's own names.
    public func lag(_ side: Side) -> TimeInterval { file(side).map { $0.start.timeIntervalSince(start) } ?? 0 }
}

/// One journey: back-to-back clips.
public struct Drive: Hashable, Sendable, Identifiable {
    public let shots: [Shot]
    public let clipLength: TimeInterval
    public let marks: [Shot]
    public var id: String { shots[0].id }
    public var start: Date { shots[0].start }
    public var end: Date { shots.last!.start.addingTimeInterval(clipLength) }
    public var length: TimeInterval { end.timeIntervalSince(start) }

    /// Which clip holds this many seconds into the drive, and how far into that clip it is.
    public func locate(_ seconds: TimeInterval) -> (index: Int, offset: TimeInterval) {
        let t = start.addingTimeInterval(max(0, min(seconds, length)))
        let i = shots.lastIndex { $0.start <= t } ?? 0
        return (i, t.timeIntervalSince(shots[i].start))
    }
    public func position(of index: Int, offset: TimeInterval) -> TimeInterval { shots[index].start.timeIntervalSince(start) + offset }
}

public struct Library: Sendable {
    public var drives: [Drive] = []
    public var events: [Shot] = []
    public var clipLength: TimeInterval = 60
    public init() {}

    /// Front and rear files on this camera can differ by a second and a number, so pair by the nearest start.
    static func pair(_ files: [CamFile]) -> [Shot] {
        var out: [Shot] = []
        for (_, group) in Dictionary(grouping: files, by: \.kind) {
            let fronts = group.filter { $0.side == .front }.sorted { $0.start < $1.start }
            var rears = group.filter { $0.side == .rear }.sorted { $0.start < $1.start }
            for f in fronts {
                let best = rears.enumerated().prefix { $0.element.start.timeIntervalSince(f.start) <= 20 }
                    .min { abs($0.element.start.timeIntervalSince(f.start)) < abs($1.element.start.timeIntervalSince(f.start)) }
                if let b = best, abs(b.element.start.timeIntervalSince(f.start)) <= 20 {
                    out.append(Shot(front: f, rear: b.element)); rears.remove(at: b.offset)
                } else { out.append(Shot(front: f, rear: nil)) }
                // Anything well before this front clip can never match a later one.
                while let r = rears.first, f.start.timeIntervalSince(r.start) > 20 { out.append(Shot(front: nil, rear: r)); rears.removeFirst() }
            }
            out += rears.map { Shot(front: nil, rear: $0) }
        }
        return out.sorted { $0.start < $1.start }
    }

    public init(files: [CamFile]) {
        let shots = Library.pair(Array(Set(files)))
        events = shots.filter { $0.kind != .drive }.reversed()
        let normal = shots.filter { $0.kind == .drive }
        let gaps = zip(normal.dropFirst(), normal).map { $0.start.timeIntervalSince($1.start) }.filter { (20...310).contains($0) }.sorted()
        clipLength = gaps.isEmpty ? 60 : gaps[gaps.count / 2]
        var runs: [[Shot]] = []
        for s in normal {
            if let last = runs.last?.last, s.start.timeIntervalSince(last.start) <= clipLength + 90 { runs[runs.count - 1].append(s) }
            else { runs.append([s]) }
        }
        drives = runs.map { run in
            let end = run.last!.start.addingTimeInterval(clipLength)
            return Drive(shots: run, clipLength: clipLength, marks: shots.filter { $0.kind == .event && $0.start >= run[0].start && $0.start < end })
        }.reversed()
    }

    public func drive(containing date: Date) -> Drive? { drives.first { $0.start <= date && date < $0.end } }
}

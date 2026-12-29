import Foundation

struct Bytes {
    let d: [UInt8]
    init(_ data: Data) { d = [UInt8](data) }
    func u32(_ i: Int) -> Int {
        guard i >= 0, i + 4 <= d.count else { return 0 }
        var v = Int(d[i]) << 24
        v |= Int(d[i + 1]) << 16; v |= Int(d[i + 2]) << 8; v |= Int(d[i + 3])
        return v
    }
    func u64(_ i: Int) -> Int { u32(i) << 32 | u32(i + 4) }
    func tag(_ i: Int) -> String { i >= 0 && i + 4 <= d.count ? String(decoding: d[i..<i + 4], as: UTF8.self) : "" }
    /// The boxes directly inside a range.
    func boxes(_ r: Range<Int>) -> [(tag: String, body: Range<Int>, all: Range<Int>)] {
        var out: [(String, Range<Int>, Range<Int>)] = [], i = r.lowerBound
        while i + 8 <= r.upperBound {
            var size = u32(i), head = 8
            if size == 1 { size = u64(i + 8); head = 16 } else if size == 0 { size = r.upperBound - i }
            guard size >= head, i + size <= r.upperBound else { break }
            out.append((tag(i + 4), i + head..<i + size, i..<i + size)); i += size
        }
        return out
    }
}

/// An MP4's index: where every frame sits in the file.
public struct Movie: Sendable {
    struct Sample: Sendable { var offset: Int64, size: Int, time: Int64, length: Int, shift: Int, key: Bool }
    struct Track: Sendable {
        var kind: String, scale: Int, samples: [Sample]
        var tkhd: Data, hdlr: Data, media: Data, dinf: Data, stsd: Data, codec: String, language: Data
        var end: Int64 { samples.last.map { $0.time + Int64($0.length) } ?? 0 }
    }
    var tracks: [Track]
    var relabel: [Int64] = []
    public let indexAtEnd: Bool
    public var codec: String { video?.codec ?? "?" }
    var video: Track? { tracks.first { $0.kind == "vide" } }
    public var duration: TimeInterval { video.map { Double($0.end) / Double($0.scale) } ?? 0 }
    public var keyframes: [TimeInterval] { video.map { t in t.samples.filter(\.key).map { Double($0.time) / Double(t.scale) } } ?? [] }

    static func load(size: Int64, read: (Range<Int64>) async throws -> Data) async throws -> Movie {
        var at: Int64 = 0, sawVideo = false
        while at + 16 <= size {
            let h = Bytes(try await read(at..<at + 16))
            var n = Int64(h.u32(0))
            if n == 1 { n = Int64(h.u64(8)) } else if n == 0 { n = size - at }
            let tag = h.tag(4)
            guard n >= 8, tag.utf8.allSatisfy({ $0 >= 32 }) else { break }
            if tag == "mdat" { sawVideo = true }
            if tag == "moov" {
                guard at + n <= size, n < 64 << 20 else { throw CameraError.stillRecording }
                return try parse(try await read(at..<at + n), at: at, atEnd: sawVideo)
            }
            at += n
        }
        throw CameraError.stillRecording
    }

    static func parse(_ data: Data, at base: Int64, atEnd: Bool) throws -> Movie {
        let b = Bytes(data)
        func sub(_ r: Range<Int>) -> Data { Data(b.d[r]) }
        var out = Movie(tracks: [], indexAtEnd: atEnd)
        guard let moov = b.boxes(0..<b.d.count).first else { throw CameraError.stillRecording }
        for trak in b.boxes(moov.body) where trak.tag == "trak" {
            let t = b.boxes(trak.body)
            guard let tkhd = t.first(where: { $0.tag == "tkhd" }), let mdia = t.first(where: { $0.tag == "mdia" }) else { continue }
            let m = b.boxes(mdia.body)
            guard let mdhd = m.first(where: { $0.tag == "mdhd" }), let hdlr = m.first(where: { $0.tag == "hdlr" }), let minf = m.first(where: { $0.tag == "minf" }) else { continue }
            let kind = b.tag(hdlr.body.lowerBound + 8)
            guard kind == "vide" || kind == "soun" else { continue }
            let v1 = b.d[mdhd.body.lowerBound] == 1
            let scale = b.u32(mdhd.body.lowerBound + (v1 ? 20 : 12))
            let lang = mdhd.body.lowerBound + (v1 ? 32 : 20)
            let i = b.boxes(minf.body)
            guard scale > 0, let stbl = i.first(where: { $0.tag == "stbl" }) else { continue }
            var s: [String: Range<Int>] = [:]
            for x in b.boxes(stbl.body) { s[x.tag] = x.body }
            guard let stsd = s["stsd"], let stsz = s["stsz"], let stsc = s["stsc"], let stts = s["stts"], let co = s["stco"] ?? s["co64"] else { continue }
            let entry = stsd.lowerBound + 8
            var codec = b.tag(entry + 4)
            var stsdData = sub(stsd)
            if codec == "hev1" {
                out.relabel.append(base + Int64(entry + 4)); codec = "hvc1"
                stsdData.replaceSubrange(12..<16, with: Data("hvc1".utf8))
            }
            // Sizes
            let fixed = b.u32(stsz.lowerBound + 4)
            let n = min(b.u32(stsz.lowerBound + 8), fixed > 0 ? Int.max : max(0, (stsz.count - 12) / 4))
            guard n < 5_000_000 else { continue }
            var samples = (0..<n).map { Sample(offset: 0, size: fixed > 0 ? fixed : b.u32(stsz.lowerBound + 12 + $0 * 4), time: 0, length: 0, shift: 0, key: s["stss"] == nil) }
            // Places
            let wide = s["stco"] == nil, chunks = b.u32(co.lowerBound + 4), rules = b.u32(stsc.lowerBound + 4)
            var k = 0
            for r in 0..<rules {
                let p = stsc.lowerBound + 8 + r * 12
                guard p + 12 <= stsc.upperBound else { break }
                let first = b.u32(p) - 1, per = b.u32(p + 4), last = r + 1 < rules ? b.u32(p + 12) - 1 : chunks
                guard first >= 0, first <= last else { break }
                for c in first..<min(last, chunks) {
                    var o = wide ? Int64(b.u64(co.lowerBound + 8 + c * 8)) : Int64(b.u32(co.lowerBound + 8 + c * 4))
                    for _ in 0..<per where k < n { samples[k].offset = o; o += Int64(samples[k].size); k += 1 }
                }
            }
            samples.removeLast(n - k)
            // Times
            var j = 0, time: Int64 = 0
            for e in 0..<b.u32(stts.lowerBound + 4) {
                let p = stts.lowerBound + 8 + e * 8, len = b.u32(p + 4)
                guard p + 8 <= stts.upperBound else { break }
                for _ in 0..<b.u32(p) where j < samples.count { samples[j].time = time; samples[j].length = len; time += Int64(len); j += 1 }
            }
            if let c = s["ctts"] {
                j = 0
                for e in 0..<b.u32(c.lowerBound + 4) {
                    let p = c.lowerBound + 8 + e * 8
                    guard p + 8 <= c.upperBound else { break }
                    for _ in 0..<b.u32(p) where j < samples.count { samples[j].shift = Int(Int32(truncatingIfNeeded: b.u32(p + 4))); j += 1 }
                }
            }
            if let y = s["stss"] { for e in 0..<b.u32(y.lowerBound + 4) { let q = b.u32(y.lowerBound + 8 + e * 4) - 1; if samples.indices.contains(q) { samples[q].key = true } } }
            guard !samples.isEmpty, let dinf = i.first(where: { $0.tag == "dinf" }) else { continue }
            let head = i.first { ["vmhd", "smhd", "nmhd"].contains($0.tag) }
            out.tracks.append(Track(kind: kind, scale: scale, samples: samples, tkhd: sub(tkhd.all), hdlr: sub(hdlr.all), media: head.map { sub($0.all) } ?? Data(),
                                    dinf: sub(dinf.all), stsd: stsdData, codec: codec, language: lang + 2 <= mdhd.body.upperBound ? sub(lang..<lang + 2) : Data([0x55, 0xc4])))
        }
        guard let v = out.video, v.samples.contains(where: \.key) else { throw CameraError.stillRecording }
        return out
    }
}

/// Cuts MP4s without re-encoding: picks whole frames and writes a new index for them.
public enum Cutter {
    public struct Part: Sendable {
        public let reader: ClipReader, movie: Movie, from: TimeInterval, to: TimeInterval
        public init(reader: ClipReader, movie: Movie, from: TimeInterval, to: TimeInterval) { self.reader = reader; self.movie = movie; self.from = from; self.to = to }
        public init(reader: ClipReader, from: TimeInterval, to: TimeInterval) async throws { self.init(reader: reader, movie: try await reader.index(), from: from, to: to) }

        /// Frames per track. Starts on the last full frame at or before the asked start, because later ones depend on it.
        func pick() -> [String: [Movie.Sample]] {
            guard let v = movie.video else { return [:] }
            let vs = v.samples, a = Int64(from * Double(v.scale)), z = Int64((to * Double(v.scale)).rounded(.up))
            let begin = vs.lastIndex { $0.key && $0.time <= a } ?? vs.firstIndex(where: \.key) ?? 0
            let end = vs.firstIndex { $0.time >= z } ?? vs.count
            guard begin < end else { return [:] }
            var out = ["vide": Array(vs[begin..<end])]
            let t0 = Double(vs[begin].time) / Double(v.scale)
            if let s = movie.tracks.first(where: { $0.kind == "soun" }) {
                out["soun"] = s.samples.filter { let t = Double($0.time) / Double(s.scale); return t >= t0 && t < to }
            }
            return out
        }
        /// The bytes to fetch, joined where they nearly touch.
        func runs(_ p: [String: [Movie.Sample]]) -> [Range<Int64>] {
            var out: [Range<Int64>] = []
            for s in p.values.flatMap({ $0 }).sorted(by: { $0.offset < $1.offset }) {
                let e = s.offset + Int64(s.size)
                if let l = out.last, s.offset <= l.upperBound + 65536 { out[out.count - 1] = l.lowerBound..<max(l.upperBound, e) } else { out.append(s.offset..<e) }
            }
            return out
        }
        public var ranges: [Range<Int64>] { runs(pick()) }
    }

    public struct Size: Sendable { public let total: Int64, toFetch: Int64 }
    public static func measure(_ parts: [Part]) async -> Size {
        var t: Int64 = 0, f: Int64 = 0
        for p in parts { let r = p.ranges; t += r.reduce(0) { $0 + Int64($1.count) }; f += await p.reader.missing(r) }
        return Size(total: t, toFetch: f)
    }

    public static func save(_ parts: [Part], recorded: Date, to url: URL, lanes: Int = 3, progress: (@Sendable (Int64) -> Void)? = nil) async throws {
        guard let first = parts.first?.movie else { throw CameraError.noVideo }
        struct Out { var track: Movie.Track; var samples: [Movie.Sample] = []; var clock: Int64 = 0 }
        var outs: [Out] = [], copy: [(ClipReader, Range<Int64>)] = [], place: Int64 = 0
        for t in first.tracks where !outs.contains(where: { $0.track.kind == t.kind }) { outs.append(Out(track: t)) }
        for p in parts {
            let picked = p.pick()
            guard picked["vide"]?.isEmpty == false else { continue }
            let runs = p.runs(picked)
            var starts: [(Range<Int64>, Int64)] = []
            for r in runs { starts.append((r, place)); copy.append((p.reader, r)); place += Int64(r.count) }
            for i in outs.indices {
                let kind = outs[i].track.kind
                guard let src = p.movie.tracks.first(where: { $0.kind == kind }) else { continue }
                guard src.stsd == outs[i].track.stsd, src.scale == outs[i].track.scale else { throw CameraError.mixedSettings }
                var r = 0
                for var s in (picked[kind] ?? []).sorted(by: { $0.time < $1.time }) {
                    // Frames of one track are nearly always in file order, so the search rarely moves far.
                    if !starts[r].0.contains(s.offset) { r = starts.firstIndex { $0.0.contains(s.offset) } ?? 0 }
                    s.offset = s.offset - starts[r].0.lowerBound + starts[r].1
                    s.time = outs[i].clock; outs[i].clock += Int64(s.length); outs[i].samples.append(s)
                }
            }
        }
        outs.removeAll { $0.samples.isEmpty }
        guard !outs.isEmpty else { throw CameraError.noVideo }
        for (reader, r) in copy { try await reader.fill([r], lanes: lanes, progress: progress) }

        let tracks = outs.map { o -> Movie.Track in var t = o.track; t.samples = o.samples; return t }
        let ftyp = box("ftyp", Data("isom".utf8), be32(512), Data("isomiso2mp41".utf8))
        let wide = place > 0xF000_0000
        let headSize = Int64(ftyp.count + moov(tracks, base: 0, wide: wide, recorded: recorded).count + (wide ? 16 : 8))
        let fm = FileManager.default, tmp = url.appendingPathExtension("part")
        try? fm.removeItem(at: tmp)
        guard fm.createFile(atPath: tmp.path, contents: nil) else { throw CameraError.noSpace }
        let h = try FileHandle(forWritingTo: tmp)
        do {
            try h.write(contentsOf: ftyp)
            try h.write(contentsOf: moov(tracks, base: headSize, wide: wide, recorded: recorded))
            let mdat = Data("mdat".utf8)
            try h.write(contentsOf: wide ? join([be32(1), mdat, be64(place + 16)]) : join([be32(Int(place) + 8), mdat]))
            for (reader, r) in copy {
                var at = r.lowerBound
                while at < r.upperBound {
                    try Task.checkCancellation()
                    let end = min(r.upperBound, at + 4 << 20)
                    try h.write(contentsOf: try await reader.read(at..<end, first: false)); at = end
                }
            }
            try h.close()
        } catch {
            try? h.close(); try? fm.removeItem(at: tmp)
            throw (error is CameraError || error is CancellationError) ? error : CameraError.noSpace
        }
        try? fm.removeItem(at: url)
        try fm.moveItem(at: tmp, to: url)
    }

    // MARK: Writing the index

    static func be32(_ v: Int) -> Data { Data([24, 16, 8, 0].map { UInt8(truncatingIfNeeded: v >> $0) }) }
    static func be64(_ v: Int64) -> Data { join([be32(Int(v >> 32)), be32(Int(v & 0xffffffff))]) }
    static func join(_ parts: [Data]) -> Data { var d = Data(); for p in parts { d.append(p) }; return d }
    static func box(_ tag: String, _ parts: Data...) -> Data {
        let body = join(parts)
        return join([be32(body.count + 8), Data(tag.utf8), body])
    }
    private static func table(_ rows: [[Int]]) -> Data { var d = join([be32(0), be32(rows.count)]); d.reserveCapacity(8 + rows.count * 12); for r in rows { for v in r { d.append(be32(v)) } }; return d }
    private static func runs(_ v: [Int]) -> [[Int]] {
        var out: [[Int]] = []
        for x in v { if let l = out.last, l[1] == x { out[out.count - 1][0] += 1 } else { out.append([1, x]) } }
        return out
    }

    private static func moov(_ tracks: [Movie.Track], base: Int64, wide: Bool, recorded: Date) -> Data {
        let when = Int(recorded.timeIntervalSince1970) + 2_082_844_800
        func ms(_ t: Movie.Track) -> Int { Int(Double(t.end) / Double(t.scale) * 1000) }
        let longest = tracks.map(ms).max() ?? 0
        let matrix: [Int] = [0x10000, 0, 0, 0, 0x10000, 0, 0, 0, 0x40000000]
        let unity = join(matrix.map(be32))
        var body = box("mvhd", be32(0), be32(when), be32(when), be32(1000), be32(longest), be32(0x10000), Data([1, 0]), Data(count: 10), unity, Data(count: 24), be32(tracks.count + 1))
        for (n, t) in tracks.enumerated() {
            // Keep the original header (size, rotation) but with our number, date and length.
            let old = Bytes(t.tkhd), v1 = old.d.count > 8 && old.d[8] == 1
            let tkhd = box("tkhd", be32(7), be32(when), be32(when), be32(n + 1), be32(0), be32(ms(t)), Data(old.d[(v1 ? 44 : 32)...]))
            let mdhd = box("mdhd", be32(0), be32(when), be32(when), be32(t.scale), be32(Int(t.end)), t.language, Data(count: 2))
            // One chunk per unbroken stretch, up to 64 frames.
            var chunks: [(Int64, Int)] = [], next: Int64 = -1
            for s in t.samples {
                if s.offset == next, chunks[chunks.count - 1].1 < 64 { chunks[chunks.count - 1].1 += 1 } else { chunks.append((s.offset, 1)) }
                next = s.offset + Int64(s.size)
            }
            var stsc: [[Int]] = []
            for (i, c) in chunks.enumerated() where stsc.last?[1] != c.1 { stsc.append([i + 1, c.1, 1]) }
            var stbl = join([box("stsd", t.stsd), box("stts", table(runs(t.samples.map(\.length))))])
            if t.samples.contains(where: { $0.shift != 0 }) {
                var c = table(runs(t.samples.map(\.shift))); if t.samples.contains(where: { $0.shift < 0 }) { c[0] = 1 }
                stbl.append(box("ctts", c))
            }
            if !t.samples.allSatisfy(\.key) {
                let keys: [[Int]] = t.samples.indices.filter { t.samples[$0].key }.map { [$0 + 1] }
                stbl.append(box("stss", table(keys)))
            }
            stbl.append(box("stsc", table(stsc)))
            var sizes = join([be32(0), be32(0), be32(t.samples.count)]); for s in t.samples { sizes.append(be32(s.size)) }
            stbl.append(box("stsz", sizes))
            var off = join([be32(0), be32(chunks.count)]); for c in chunks { off.append(wide ? be64(c.0 + base) : be32(Int(c.0 + base))) }
            stbl.append(box(wide ? "co64" : "stco", off))
            let minf = box("minf", t.media, t.dinf, box("stbl", stbl))
            body.append(box("trak", tkhd, box("mdia", mdhd, t.hdlr, minf)))
        }
        return box("moov", body)
    }
}

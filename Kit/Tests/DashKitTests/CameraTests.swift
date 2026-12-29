import XCTest
@testable import DashKit
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Runs against test/fakecam.py. Set DASH_CAM=1 with it running.
final class CameraTests: XCTestCase {
    static var token = ""
    var dir: URL!
    override func setUp() async throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment["DASH_CAM"] == nil, "needs the pretend camera")
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    func camera() async throws -> Camera {
        let c = Camera(host: "127.0.0.1", httpPort: 8099, rtspPort: 8554, token: Self.token) { Self.token = $0 }
        if Self.token.isEmpty { try await c.pair {} } else { try await c.register() }
        return c
    }
    func reader(_ c: Camera, _ f: CamFile, _ t: Traffic = Traffic()) async throws -> ClipReader {
        let size = try await c.size(f)
        return try ClipReader(folder: dir, name: f.name, size: size, traffic: t) { try await c.bytes(f.path, $0).data }
    }
    func stats() async throws -> (sent: Int, album: String) {
        let j = try JSONSerialization.jsonObject(with: try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:8099/stats")!).0) as! [String: Any]
        return (j["sent"] as! Int, j["album"] as! String)
    }
    func probe(_ u: URL) throws -> (frames: Int, seconds: Double, codec: String, audio: Bool) {
        func run(_ a: [String]) throws -> (String, Int32) {
            let p = Process(), o = Pipe(); p.executableURL = URL(fileURLWithPath: "/usr/bin/env"); p.arguments = a; p.standardOutput = o; p.standardError = o
            try p.run(); let d = o.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit(); return (String(decoding: d, as: UTF8.self), p.terminationStatus)
        }
        let bad = try run(["ffmpeg", "-v", "warning", "-xerror", "-i", u.path, "-f", "null", "-"])
        XCTAssertEqual(bad.0, "", "plays from start to finish without a complaint"); XCTAssertEqual(bad.1, 0)
        let j = try JSONSerialization.jsonObject(with: Data(try run(["ffprobe", "-v", "error", "-count_frames", "-show_streams", "-of", "json", u.path]).0.utf8)) as! [String: Any]
        let s = j["streams"] as! [[String: Any]], v = s.first { $0["codec_type"] as? String == "video" }!
        return (Int(v["nb_read_frames"] as! String)!, Double(v["duration"] as! String)!, v["codec_tag_string"] as! String, s.contains { $0["codec_type"] as? String == "audio" })
    }

    func testPairAndList() async throws {
        Self.token = ""
        let c = try await camera()
        XCTAssertFalse(Self.token.isEmpty); XCTAssertNotEqual(Self.token, "temporary")
        let there = await c.isThere(); XCTAssertTrue(there)
        let l = Library(files: try await c.files())
        XCTAssertEqual(l.drives.dropFirst().map(\.shots.count), [29, 34, 31, 52]); XCTAssertGreaterThanOrEqual(l.drives[0].shots.count, 7); XCTAssertEqual(l.events.count, 4)
        XCTAssertTrue(l.drives.allSatisfy { $0.shots.allSatisfy { $0.rear != nil } }); XCTAssertEqual(l.drives[1].marks.count, 1)
        let t = try await c.thumbnail(l.events[0].main); XCTAssertGreaterThan(t.count, 1000)
        let off = await c.clockOffset(); XCTAssertTrue(abs(off - 12) < 2 || abs(off) < 2, "ignores the time zone, keeps the drift")
        let card = await c.card(); XCTAssertEqual(card!.used / card!.total, 0.71, accuracy: 0.01)
        let photo = try await c.photo(); XCTAssertTrue(photo.starts(with: [0xff, 0xd8]))
        try await c.setFastMode(true); var s = try await stats(); XCTAssertEqual(s.album, "1")
        try await c.setFastMode(false); s = try await stats(); XCTAssertEqual(s.album, "0")
    }
    func testWrongTokenAsksToPairAgain() async throws {
        _ = try await camera()
        do { _ = try await Camera(host: "127.0.0.1", httpPort: 8099, token: "wrong").files(); XCTFail() } catch { XCTAssertEqual(error as? CameraError, .notPaired) }
        do { _ = try await Camera(host: "127.0.0.1", httpPort: 1, token: "x").files(); XCTFail() } catch { XCTAssertEqual(error as? CameraError, .unreachable) }
    }
    func testCutFetchesOnlyWhatItNeeds() async throws {
        let c = try await camera(), l = Library(files: try await c.files()), shot = l.drives[1].shots[3]
        for side in Side.allCases {
            let f = shot.file(side)!, r = try await reader(c, f), size = try await c.size(f), before = try await stats().sent
            let p = try await Cutter.Part(reader: r, from: 20.5, to: 30.5)
            XCTAssertEqual(p.movie.duration, 60, accuracy: 0.2); XCTAssertEqual(p.movie.indexAtEnd, side == .front)
            let m = await Cutter.measure([p]); XCTAssertLessThan(m.total, size / 4)
            let out = dir.appendingPathComponent("cut\(side.rawValue).mp4")
            try await Cutter.save([p], recorded: f.start, to: out)
            let used = try await stats().sent - before
            let v = try probe(out)
            XCTAssertEqual(v.frames, 126, "20.0 to 30.5 at 12 a second"); XCTAssertEqual(v.seconds, 10.5, accuracy: 0.1); XCTAssertTrue(v.audio)
            XCTAssertEqual(v.codec, side == .front ? "hvc1" : "avc1", "labelled so iPhones play it")
            print("CUT \(side): \(used) of \(size) bytes fetched")
            XCTAssertLessThan(used, Int(size) * 17 / 20)
            // Again: everything is already here.
            let again = try await stats().sent
            try await Cutter.save([p], recorded: f.start, to: out)
            let after = try await stats().sent; XCTAssertEqual(again, after)
        }
    }
    func testCutAcrossMinutesAndWholeClip() async throws {
        let c = try await camera(), l = Library(files: try await c.files()), d = l.drives[1]
        let a = try await reader(c, d.shots[0].front!), b = try await reader(c, d.shots[1].front!)
        let out = dir.appendingPathComponent("join.mp4")
        try await Cutter.save([try await .init(reader: a, from: 50, to: 60), try await .init(reader: b, from: 0, to: 12)], recorded: d.start, to: out)
        let v = try probe(out); XCTAssertEqual(v.frames, 264); XCTAssertEqual(v.seconds, 22, accuracy: 0.2)
        let whole = dir.appendingPathComponent("whole.mp4")
        try await Cutter.save([try await .init(reader: a, from: 0, to: 60)], recorded: d.start, to: whole)
        XCTAssertEqual(try probe(whole).frames, 720)
        do { try await Cutter.save([try await .init(reader: a, from: 1, to: 3), try await .init(reader: try await reader(c, d.shots[0].rear!), from: 1, to: 3)], recorded: d.start, to: out); XCTFail() }
        catch { XCTAssertEqual(error as? CameraError, .mixedSettings) }
        XCTAssertEqual(try probe(out).frames, 264, "a failed save leaves the old file alone")
    }
    func testClipBeingRecorded() async throws {
        let c = try await camera(), l = Library(files: try await c.files()), f = l.drives[0].shots.last!.front!
        do { _ = try await reader(c, f).index(); XCTFail() } catch { XCTAssertEqual(error as? CameraError, .stillRecording) }
    }
    func testManyReadersFetchOnce() async throws {
        let c = try await camera(), l = Library(files: try await c.files()), f = l.drives[2].shots[4].front!, r = try await reader(c, f), size = r.size, before = try await stats().sent
        let whole = try Data(contentsOf: URL(fileURLWithPath: "/tmp/footage/drive-F.mp4"))
        try await withThrowingTaskGroup(of: Void.self) { g in
            g.addTask { try await r.fill([0..<size], lanes: 3) }
            for i in 0..<12 { g.addTask { let a = Int64(i) * 190_000, d = try await r.read(a..<min(size, a + 300_000)); XCTAssertEqual(d, whole.subdata(in: Int(a)..<Int(min(size, a + 300_000)))) } }
            try await g.waitForAll()
        }
        let used = try await stats().sent - before; XCTAssertEqual(used, Int(size))
        let back = try ClipReader(folder: dir, name: f.name, size: size, traffic: Traffic()) { _ in throw CameraError.unreachable }
        let missing = await back.missing([0..<size]); XCTAssertEqual(missing, 0, "still here after closing the app")
        ClipReader.clear(dir, keeping: 0); XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).count, 0)
    }
    func testControls() async throws {
        let c = try await camera(), menu = try await c.menu()
        XCTAssertEqual(Control.all.first { $0.id == "crash" }!.current(in: menu), "2"); XCTAssertNil(Control.all.first { $0.id == "motionsens" }!.current(in: menu))
        for (id, v) in [("split", "180"), ("wifi", "1"), ("park", "0")] { let r = try await c.set(Control.all.first { $0.id == id }!, v); guard case .confirmed = r else { XCTFail(id); continue } }
        do { _ = try await c.set(Control.all.first { $0.id == "motionsens" }!, "3"); XCTFail() } catch { XCTAssertEqual(error as? CameraError, .notSupported) }
        let r = await c.resolutions(); XCTAssertEqual(r.now, "3840x2160P30"); XCTAssertEqual(r.choices.count, 3)
        guard case .confirmed = try await c.setResolution("2560x1440P30") else { return XCTFail() }
        do { _ = try await c.setResolution("9999x9999P99"); XCTFail() } catch { XCTAssertEqual(error as? CameraError, .notSupported, "never sends one the camera didn't list") }
        _ = try await c.setResolution("3840x2160P30")
        let rec = await c.isRecording(); XCTAssertEqual(rec, true)
        try await c.syncClock(); let off = await c.clockOffset(); XCTAssertEqual(off, 0, accuracy: 2)
        let card = await c.card(); XCTAssertFalse(card!.trouble)
        XCTAssertTrue(Camera.Card(used: 1, total: 2, state: "SDERR").trouble)
    }
    func testDeleteAndPreview() async throws {
        let c = try await camera(), l = Library(files: try await c.files()), f = l.drives.last!.shots[9].front!
        let small = await c.previewSize(f), big = try await c.size(f); XCTAssertLessThan(small!, big / 2)
        let r = try ClipReader(folder: dir, name: "small", size: small!, traffic: Traffic()) { try await c.bytes(f.previewPath, $0).data }
        let m = try await r.index(); XCTAssertEqual(m.duration, 60, accuracy: 0.2)
        try await c.delete(f)
        let after = Library(files: try await c.files()); XCTAssertNil(after.drives.last!.shots[9].front); XCTAssertNotNil(after.drives.last!.shots[9].rear, "only the one asked for")
        do { try await c.delete(f); XCTFail() } catch {}
    }
    func testLive() async throws {
        let c = try await camera()
        for (side, codec) in [(Side.front, VideoCodec.h265), (.rear, .h264)] {
            await c.showLive(side)
            let s = LiveStream(host: "127.0.0.1", port: 8554)
            var raw = Data(), n = 0, keys = 0
            for try await f in s.frames() {
                XCTAssertEqual(f.codec, codec); n += 1; if f.key { keys += 1; for x in f.sets { raw += [0, 0, 0, 1] + x } }
                for x in f.parts { raw += [0, 0, 0, 1] + x }
                if n == 30 { break }
            }
            XCTAssertEqual(n, 30); XCTAssertGreaterThanOrEqual(keys, 2)
            let u = dir.appendingPathComponent("live.\(codec == .h264 ? "h264" : "hevc")"); try raw.write(to: u)
            let p = Process(), o = Pipe(); p.executableURL = URL(fileURLWithPath: "/usr/bin/env"); p.arguments = ["ffmpeg", "-v", "error", "-i", u.path, "-f", "null", "-"]; p.standardError = o
            try p.run(); let e = o.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit(); XCTAssertEqual(String(decoding: e, as: UTF8.self), "", "every live picture decodes")
        }
        do { for try await _ in LiveStream(host: "127.0.0.1", port: 1).frames() {}; XCTFail() } catch { XCTAssertEqual(error as? CameraError, .unreachable) }
    }
}

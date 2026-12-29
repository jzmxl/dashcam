import XCTest
@testable import DashKit

final class RouteTests: XCTestCase {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    /// Heading north, one reading a second, at these speeds.
    func drive(_ v: [Double], every: Double = 1, say: Bool = true) -> Route {
        var lat = 52.9
        return Route(v.enumerated().map { i, s in if i > 0 { lat += s * every / 111_195 }; return Fix(time: t0.addingTimeInterval(Double(i) * every), lat: lat, lon: -1.15, speed: say ? s : nil) })
    }
    func testDistanceSpeedAndStops() {
        let r = drive(Array(repeating: 13, count: 20) + Array(repeating: 0, count: 5) + Array(repeating: 13, count: 20), every: 15, say: false)
        XCTAssertEqual(r.distance, 13 * 15 * 39, accuracy: 30); XCTAssertEqual(r.topSpeed, 13, accuracy: 0.1)
        XCTAssertEqual(r.stops.count, 1); XCTAssertEqual(r.stops[0].duration, 75, accuracy: 1); XCTAssertEqual(r.movingTime, 39 * 15, accuracy: 1)
        XCTAssertEqual(r.at(t0.addingTimeInterval(7.5))!.lat, 52.9 + 13 * 7.5 / 111_195, accuracy: 0.00001)
    }
    func testRubbishIsLeftOut() {
        var f = drive(Array(repeating: 10, count: 10)).fixes; f.insert(Fix(time: t0.addingTimeInterval(4.6), lat: 10, lon: 10), at: 5); f.append(Fix(time: t0.addingTimeInterval(20), lat: 0, lon: 0))
        XCTAssertEqual(Route(f).fixes.count, 10); XCTAssertTrue(Route([]).isEmpty); XCTAssertNil(Route([]).at(t0)); XCTAssertEqual(Route([]).stops.count, 0)
        XCTAssertNil(drive([10, 10], every: 600).at(t0.addingTimeInterval(300)), "doesn't invent a position across a long gap")
    }
    func testHardBraking() {
        XCTAssertEqual(drive([15, 15, 15, 11, 6, 2, 0, 0, 0]).hardBraking.count, 1)
        XCTAssertEqual(drive([15, 14, 13, 12, 11, 10, 9, 8, 7, 6, 5, 4]).hardBraking.count, 0, "ordinary slowing")
        XCTAssertEqual(drive([15, 0, 0], every: 15).hardBraking.count, 0, "too far apart to tell")
    }
    func testPlaceAndLog() {
        let r = drive(Array(repeating: 13, count: 40), every: 15)
        let p = r.closest(lat: 52.9 + 13 * 15 * 10.5 / 111_195, lon: -1.1505, within: 100)
        XCTAssertEqual(p!.time.timeIntervalSince(t0), 157, accuracy: 4); XCTAssertNil(r.closest(lat: 53.5, lon: -1.15, within: 200))
        let d = Library(files: (0..<4).map { CamFile(name: String(format: "NO20260304-10%02d00-%06dF.MP4", $0, $0), folder: "/n", size: 1)! }).drives[0]
        XCTAssertTrue(LogRow.csv([LogRow(d, r), LogRow(d, nil)]).contains("2026-03-04 10:00,2026-03-04 10:04,4,4.7,29,0"))
    }
    func testPlates() {
        XCTAssertEqual(Plate.uk("AB12 CDE"), "AB12 CDE"); XCTAssertEqual(Plate.uk("ABI2 C0E"), "AB12 COE"); XCTAssertNil(Plate.uk("PARKING")); XCTAssertNil(Plate.uk("M1 NORTH")); XCTAssertNil(Plate.uk("08:26:14"))
        XCTAssertTrue(Plate.maybe("AB12CDE")); XCTAssertFalse(Plate.maybe("STOP"))
    }
    func testMotion() {
        let a = (0..<256).map { UInt8($0 % 200) }; XCTAssertEqual(Motion.difference(a, a), 0); XCTAssertLessThan(Motion.difference(a, a.map { $0 + 20 }), 0.02, "just darker")
        XCTAssertGreaterThan(Motion.difference(a, a.reversed()), 0.3)
    }
    func testAddresses() {
        XCTAssertEqual(webURL("192.168.1.5", port: 5000, secure: false)?.absoluteString, "http://192.168.1.5:5000"); XCTAssertEqual(webURL(" https://ha.example.com/ ", port: 8123, secure: false)?.absoluteString, "https://ha.example.com"); XCTAssertNil(webURL("", port: 1, secure: false))
        XCTAssertTrue(Guardian.local("192.168.1.5")); XCTAssertTrue(Guardian.local("nas.local")); XCTAssertFalse(Guardian.local("nas.example.com")); XCTAssertFalse(Guardian.local("8.8.8.8"))
        XCTAssertEqual(HomeAssistant.date("2026-12-28T10:00:00.500000+00:00")!.timeIntervalSince1970, 1_798_452_000.5, accuracy: 0.01)
    }
}

final class HomeTests: XCTestCase {
    override func setUp() async throws { try XCTSkipIf(ProcessInfo.processInfo.environment["DASH_CAM"] == nil, "needs the pretend home") }
    func testHomeAssistant() async throws {
        let h = HomeAssistant(address: "127.0.0.1", token: " good\n")!
        let t = try await h.trackers(); XCTAssertEqual(t.map(\.name), ["Test Car Location"])
        let end = Date().addingTimeInterval(-3600), r = try await h.route(t[0].id, from: end.addingTimeInterval(-1800), to: end)
        XCTAssertGreaterThan(r.fixes.count, 100); XCTAssertGreaterThan(r.distance, 8000); XCTAssertEqual(r.stops.count, 1)
        do { _ = try await HomeAssistant(address: "127.0.0.1", token: "bad")!.trackers(); XCTFail() } catch { XCTAssertEqual(error as? LinkError, .signIn) }
        do { _ = try await HomeAssistant(address: "127.0.0.1:1", token: "good")!.trackers(); XCTFail() } catch { XCTAssertEqual(error as? LinkError, .unreachable) }
    }
    func testNAS() async throws {
        var d = NAS.Details(); d.address = "127.0.0.1"; d.user = "otp"; d.password = "wrong"; d.folder = "/home/Dash cam"
        do { _ = try await NAS(d).signIn(); XCTFail() } catch { XCTAssertEqual(error as? LinkError, .signIn) }
        d.password = "p&ss word"
        do { _ = try await NAS(d).signIn(); XCTFail() } catch { XCTAssertEqual(error as? LinkError, .code) }
        d = try await NAS(d).signIn(code: "123456"); XCTAssertEqual(d.device, "D1", "no code needed next time")
        let tmp = FileManager.default.temporaryDirectory, f = tmp.appendingPathComponent("2026-12-28 08.25.48 Front.mp4"), data = Data((0..<9_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31) }); try data.write(to: f)
        let n = NAS(d); try await n.upload(f, to: "2026-12", scratch: tmp); try await n.upload(f, to: "2026-12", scratch: tmp)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: "/tmp/fakenas/home/Dash cam/2026-12/2026-12-28 08.25.48 Front.mp4")), data, "arrives exactly as it was")
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: tmp.path).contains { $0.hasPrefix("upload-") }, "tidies up after itself")
        d.folder = "/nowhere/x"
        do { try await NAS(d).upload(f, to: "", scratch: tmp); XCTFail() } catch { XCTAssertTrue(error.localizedDescription.contains("isn't on the NAS"), error.localizedDescription) }
    }
}

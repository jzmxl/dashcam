import XCTest
@testable import DashKit

final class ReplayTests: XCTestCase {
    let t0 = Date(timeIntervalSince1970: 1_798_000_000), home = Geo(lat: 52.95, lon: -1.15)
    /// Metres east and north of a made-up start.
    func geo(_ x: Double, _ y: Double) -> Geo { Geo(lat: home.lat + y / 111_195, lon: home.lon + x / (111_195 * cos(home.lat * .pi / 180))) }
    func fix(_ t: Double, _ x: Double, _ y: Double) -> Fix { let g = geo(x, y); return Fix(time: t0.addingTimeInterval(t), lat: g.lat, lon: g.lon) }
    func at(_ t: Double) -> Date { t0.addingTimeInterval(t) }
    func off(_ m: Moment, _ x: Double, _ y: Double) -> Double { Geo(lat: m.lat, lon: m.lon).metres(to: geo(x, y)) }

    func testSteadyRoad() {
        let t = Track(.curve(Route((0...20).map { fix(Double($0) * 16, 0, Double($0) * 200) })))!
        for s in stride(from: 20.0, through: 300, by: 3.7) {
            let m = t.moment(at(s))
            XCTAssertEqual(m.speed, 12.5, accuracy: 1.25); XCTAssertEqual(m.metres, s * 12.5, accuracy: 8); XCTAssertEqual(m.heading, 0, accuracy: 1)
        }
        XCTAssertEqual(t.distance, 4000, accuracy: 10); XCTAssertEqual(t.moment(at(-50)).metres, 0); XCTAssertEqual(t.moment(at(9999)).metres, t.distance, accuracy: 0.01)
    }
    func testPassesThroughEveryPositionAndNeverRunsBackwards() {
        let p = [fix(0, 0, 0), fix(16, 30, 180), fix(32, 210, 230), fix(48, 380, 210), fix(62, 390, 40), fix(80, 600, 10)], t = Track(.curve(Route(p)))!
        // On the line exactly, and there within a couple of seconds.
        for f in p { XCTAssertLessThan(t.line.map { $0.metres(to: Geo(f)) }.min()!, 3); let m = t.moment(f.time); XCTAssertLessThan(Geo(lat: m.lat, lon: m.lon).metres(to: Geo(f)), 30) }
        var last = -1.0
        for s in stride(from: 0.0, through: 80, by: 0.25) { let m = t.moment(at(s)).metres; XCTAssertGreaterThanOrEqual(m, last); last = m }
    }
    func testParkedWithWanderStandsStill() {
        var p = (0...5).map { fix(Double($0) * 16, Double($0) * 150, 0) }
        for i in 1...20 { p.append(fix(80 + Double(i) * 16, 750 + Double(i % 3) * 5, Double(i % 2) * 6)) }
        p.append(fix(416, 900, 0))
        let t = Track(.curve(Route(p)))!
        XCTAssertLessThan(t.moment(at(390)).metres - t.moment(at(100)).metres, 12)
        XCTAssertEqual(t.stops.count, 1); XCTAssertGreaterThan(t.stops[0].duration, 250)
        XCTAssertLessThan(t.moment(at(250)).speed, 0.3); XCTAssertLessThan(t.distance, 930)
    }
    func testLateReportsDontMakeItLurch() {
        // A steady 30 mph, heard up to three seconds late.
        let late = [0.0, 2.5, 0, 0.5, 3, 0, 1, 2.8, 0, 0, 3, 0.2, 0, 2, 0, 1]
        let t = Track(.curve(Route(late.enumerated().map { fix(Double($0) * 16 + $1, 0, Double($0) * 214) })))!
        for s in stride(from: 10.0, through: 230, by: 1) { XCTAssertEqual(t.moment(at(s)).speed * 2.237, 30, accuracy: 8) }
    }
    func testPhonePositionsEverySecond() {
        let t = Track(.curve(Route((0...120).map { i in var f = fix(Double(i), Double(i) * 13 + Double(i % 2), 0); f.speed = 13; return f })))!
        for s in stride(from: 5.0, through: 115, by: 1) { XCTAssertEqual(t.moment(at(s)).speed, 13, accuracy: 1.3) }
    }
    func testTooLittleToReplay() {
        XCTAssertNil(Track(.curve(Route([])))); XCTAssertNil(Track(.curve(Route([fix(0, 0, 0)])))); XCTAssertNil(Track(.curve(Route((0...9).map { fix(Double($0) * 16, 0, 0) }))))
        XCTAssertNotNil(Track(.curve(Route([fix(0, 0, 0), fix(16, 0, 200)]))))
    }

    /// Roads that only run north, then east.
    func corner() -> Route { Route((0...10).map { i in let d = Double(i) * 160; return d <= 800 ? fix(Double(i) * 16, 4, d) : fix(Double(i) * 16, d - 800, 804) }) }
    func testRoadsAreFollowed() async {
        let r = corner()
        let l = await RoadMatcher.match(r, limit: 10) { a, b in
            if abs(a.lat - b.lat) < 0.0002 || abs(a.lon - b.lon) < 0.0002 { return [a, b] }
            return [a, self.geo(0, 800), b]
        }
        let t = Track(l)!
        XCTAssertEqual(l.placed, 1, accuracy: 0.001)
        XCTAssertLessThan(l.line.map { $0.metres(to: geo(0, 800)) }.min()!, 6, "goes through the corner")
        XCTAssertEqual(t.distance, 1600, accuracy: 25)
        for f in r.fixes { let m = t.moment(f.time); XCTAssertLessThan(Geo(lat: m.lat, lon: m.lon).metres(to: Geo(f)), 16) }
    }
    func testDetoursAreRefused() async {
        let l = await RoadMatcher.match(corner(), limit: 50) { a, b in [a, self.geo(-900, -900), b] }
        XCTAssertEqual(l.placed, 0); XCTAssertLessThan(Track(l)!.distance, 1700)
    }
    func testLimitAndNoAnswer() async {
        actor Count { var n = 0; func up() { n += 1 } }
        let c = Count()
        let l = await RoadMatcher.match(corner(), limit: 3) { _, _ in await c.up(); return nil }
        let n = await c.n; XCTAssertEqual(n, 3); XCTAssertNotNil(Track(l)); XCTAssertEqual(l.placed, 0)
    }
    func testPartOfTheRoad() {
        let t = Track(.curve(corner()))!, p = t.part(300, 900)
        XCTAssertEqual(zip(p, p.dropFirst()).reduce(0) { $0 + $1.0.metres(to: $1.1) }, 600, accuracy: 0.5)
        XCTAssertTrue(t.part(5, 5).isEmpty); XCTAssertEqual(t.part(0, t.distance).count, t.line.count + 1, accuracy: 1)
    }
    func testRoadLineSurvivesSaving() throws {
        let l = RoadLine.curve(corner()); XCTAssertEqual(try JSONDecoder().decode(RoadLine.self, from: JSONEncoder().encode(l)), l)
    }

    func testTrips() {
        var p: [Fix] = [], t = 0.0
        func still(_ x: Double, _ s: Double, every: Double) { let e = t + s; while t < e { p.append(fix(t, x + Double(Int(t) % 3) * 4, 0)); t += every } }
        func go(_ from: Double, _ to: Double) { var x = from; while x < to { x += 180; t += 16; p.append(fix(t, x, 0)) } }
        still(0, 3000, every: 300); go(0, 1800); still(1800, 120, every: 16); go(1800, 3600); still(3600, 900, every: 300); go(3600, 5400); still(5400, 4000, every: 300)
        let r = Trips.split(p)
        XCTAssertEqual(r.count, 2, "a red light doesn't split a trip, a quarter of an hour does")
        XCTAssertEqual(r[0].distance, 3600, accuracy: 60); XCTAssertEqual(r[1].distance, 1800, accuracy: 40)
        XCTAssertLessThan(r[0].fixes.last!.time.timeIntervalSince(r[0].fixes[0].time), 500, "doesn't include the parked time")
        XCTAssertTrue(Trips.split((0...60).map { fix(Double($0) * 300, Double($0 % 4) * 12, 0) }).isEmpty)
        XCTAssertTrue(Trips.split([]).isEmpty)
    }

    func testReadings() {
        let l = CarLog(battery: [.init(time: at(0), value: 90), .init(time: at(100), value: 88)], engine: [.init(time: at(0), value: 0), .init(time: at(60), value: 2640), .init(time: at(180), value: 0), .init(time: at(240), value: 1400)])
        XCTAssertEqual(l.battery(at: at(50)), 90); XCTAssertEqual(l.battery(at: at(100)), 88); XCTAssertNil(l.battery(at: at(-10)))
        XCTAssertFalse(l.petrol(at: at(59))); XCTAssertTrue(l.petrol(at: at(61))); XCTAssertFalse(l.petrol(at: at(200)))
        XCTAssertEqual(l.petrolSpans(at(100), at(300)), [DateInterval(start: at(100), end: at(180)), DateInterval(start: at(240), end: at(300))])
        XCTAssertTrue(CarLog().petrolSpans(at(0), at(10)).isEmpty); XCTAssertNil(CarLog().battery(at: at(0)))
    }
    func testSharingKeepsItsDistance() {
        // Out and back: the start and end are the same place.
        let p = (0...40).map { i in fix(Double(i) * 16, 0, Double(i <= 20 ? i : 40 - i) * 150) }, t = Track(.curve(Route(p)))!
        let w = t.shareable(250)!
        for s in stride(from: w.lowerBound.timeIntervalSince(t0), through: w.upperBound.timeIntervalSince(t0), by: 1) { XCTAssertGreaterThan(off(t.moment(at(s)), 0, 0), 245) }
        XCTAssertGreaterThan(w.upperBound.timeIntervalSince(w.lowerBound), 500)
        // Passing home again on the way must not be shown either: only one side of it is offered.
        let q = [0, 200, 400, 600, 400, 200, 0, -200, -400, -600, -800, -1000, -1200].enumerated().map { fix(Double($0) * 16, 0, Double($1)) }, u = Track(.curve(Route(q)))!, v = u.shareable(250)!
        for s in stride(from: v.lowerBound.timeIntervalSince(t0), through: v.upperBound.timeIntervalSince(t0), by: 1) { XCTAssertGreaterThan(off(u.moment(at(s)), 0, 0), 245) }
        XCTAssertNil(Track(.curve(Route([fix(0, 0, 0), fix(16, 0, 200), fix(32, 0, 400)])))!.shareable(250))
    }

    func testOldPositionsHeardAgain() {
        let f = ISO8601DateFormatter()
        func place(_ heard: Double, _ y: Double) -> [String: Any] { let g = geo(0, y); return ["entity_id": "device_tracker.car", "state": "not_home", "attributes": ["latitude": g.lat, "longitude": g.lon], "last_updated": f.string(from: at(heard))] }
        func said(_ heard: Double, _ own: Double) -> [String: Any] { ["state": f.string(from: at(own)), "last_updated": f.string(from: at(heard))] }
        // 30 m/s throughout. The report at 32 never arrived, so the one from 16 was heard twice, and 48 was heard late.
        let v = HomeAssistant.read(["a": [place(0, 0), place(16, 480), place(32, 480), place(60, 1440), place(64, 1920), place(80, 2400)], "d": [said(0, 0), said(16, 16), said(60, 48), said(64, 64), said(80, 80)]], ["a", "b", "c", "d"])
        XCTAssertEqual(v.fixes.map { $0.time.timeIntervalSince(t0) }, [0, 16, 48, 64, 80])
        let t = Track(.curve(Route(v.fixes)))!
        for s in stride(from: 3.0, through: 77, by: 1) { XCTAssertEqual(t.moment(at(s)).speed, 30, accuracy: 1) }
        // With no report times at all, what was heard is all there is.
        XCTAssertEqual(HomeAssistant.read(["a": [place(0, 0), place(16, 480), place(32, 480)]], ["a", "b", "c", "d"]).fixes.count, 3)
    }
    func testWrongTimesArePutRight() {
        var p = (0...8).map { fix(Double($0) * 16, 0, Double($0) * 480) }
        p[4].time = at(4 * 16 + 11)
        XCTAssertEqual(HomeAssistant.steady(p)[4].time.timeIntervalSince(t0), 64, accuracy: 0.5)
        // A real stop at lights stays.
        let stop = [0.0, 200, 400, 400, 400, 600, 800].enumerated().map { fix(Double($0) * 16, 0, $1) }
        XCTAssertEqual(HomeAssistant.steady(stop), stop)
        XCTAssertTrue(HomeAssistant.steady([]).isEmpty); XCTAssertEqual(HomeAssistant.steady([fix(0, 0, 0)]).count, 1)
    }
    func testVisit() async throws {
        guard ProcessInfo.processInfo.environment["DASH_CAM"] != nil else { throw XCTSkip("needs the pretend home") }
        let end = Date().addingTimeInterval(-3600), from = end.addingTimeInterval(-1500), h = HomeAssistant(address: "127.0.0.1", token: "good")!
        let v = try await h.visit("device_tracker.car", from: from, to: end)
        XCTAssertGreaterThan(v.fixes.count, 80); XCTAssertFalse(v.log.battery.isEmpty); XCTAssertTrue(v.log.engine.contains { $0.value > 0 })
        // The pretend car reports four seconds before Home Assistant hears it.
        let heard = try await h.route("device_tracker.car", from: from, to: end)
        XCTAssertEqual(v.fixes[5].time.timeIntervalSince(heard.fixes[5].time), -4, accuracy: 0.1)
        let other = try await h.visit("device_tracker.phone", from: from, to: end)
        XCTAssertTrue(other.fixes.isEmpty); XCTAssertTrue(other.log.battery.isEmpty)
    }
}

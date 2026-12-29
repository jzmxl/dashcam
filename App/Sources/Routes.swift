import CoreLocation
import DashKit
import SwiftUI

/// Finds where each drive went: from this phone if it was recording, otherwise from the car's tracker in Home Assistant.
@MainActor final class Routes: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published private(set) var routes: [String: Route] = [:]
    @Published private(set) var problem: String?
    @Published private(set) var recording = false
    @Published private(set) var permission = CLAuthorizationStatus.notDetermined
    @AppStorage("phoneRoutes") var usePhone = false { didSet { usePhone ? begin() : end() } }
    @AppStorage("haAddress") var address = ""
    @AppStorage("haTracker") var tracker = ""
    @AppStorage("haName") var trackerName = ""
    private let manager = CLLocationManager()
    private var busy = false
    private var tried: [String: Date] = [:]
    private var stillSince: Date?
    private static let folder: URL = { let u = Journal.folder.appendingPathComponent("Routes"); try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true); return u }()

    override init() {
        super.init()
        manager.delegate = self; manager.desiredAccuracy = kCLLocationAccuracyBest; manager.activityType = .automotiveNavigation; manager.pausesLocationUpdatesAutomatically = false
        permission = manager.authorizationStatus
        if usePhone { begin() }
    }

    var token: String { get { Vault.read("home") } set { Vault.write(newValue, "home") } }
    var home: HomeAssistant? { token.isEmpty ? nil : HomeAssistant(address: address, token: token) }
    var ready: Bool { usePhone || (home != nil && !tracker.isEmpty) }

    // MARK: Looking up

    private static func file(_ id: String) -> URL { folder.appendingPathComponent(id + ".json") }
    func load(_ drives: [Drive]) async {
        guard !busy else { return }
        busy = true; defer { busy = false }
        for d in drives {
            if routes[d.id] == nil, let x = try? Data(contentsOf: Self.file(d.id)), let r = try? JSONDecoder().decode(Route.self, from: x) { routes[d.id] = r }
        }
        for d in drives.prefix(80) {
            let growing = Date().timeIntervalSince(d.end) < 300
            if routes[d.id] != nil, !growing { continue }
            if let t = tried[d.id], Date().timeIntervalSince(t) < (growing ? 60 : 1800) { continue }
            tried[d.id] = Date()
            var r = Route(Self.recorded(d.start, d.end)).cut(d.start, d.end)
            if r.fixes.count < 20, let h = home, !tracker.isEmpty {
                do { r = try await h.route(tracker, from: d.start, to: d.end); problem = nil }
                catch { problem = error.localizedDescription; tried[d.id] = nil; return }
            }
            guard !r.isEmpty else { continue }
            routes[d.id] = r
            if !growing { try? JSONEncoder().encode(r).write(to: Self.file(d.id)) }
        }
    }
    func forgetTries() { tried = [:] }
    func route(_ d: Drive) -> Route? { routes[d.id].flatMap { $0.isEmpty ? nil : $0 } }
    func place(_ t: Date, _ drives: [Drive]) -> Fix? {
        for d in drives where d.start <= t && t < d.end { if let f = route(d)?.at(t) { return f } }
        return Route(Self.recorded(t.addingTimeInterval(-90), t.addingTimeInterval(90))).at(t)
    }
    /// As above, but fetches the route first if it isn't here yet.
    func find(_ t: Date, _ drives: [Drive]) async -> Fix? {
        for _ in 0..<20 where busy && place(t, drives) == nil { try? await Task.sleep(nanoseconds: 500_000_000) }
        if place(t, drives) == nil { await load(drives.filter { $0.start <= t && t < $0.end }) }
        return place(t, drives)
    }
    static func name(_ f: Fix) async -> String? {
        guard let p = try? await CLGeocoder().reverseGeocodeLocation(CLLocation(latitude: f.lat, longitude: f.lon)).first else { return nil }
        let s = [p.thoroughfare, p.locality, p.postalCode].compactMap { $0 }
        return s.isEmpty ? nil : s.joined(separator: ", ")
    }

    // MARK: Recording with this phone

    private static func day(_ d: Date) -> URL { let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyyMMdd"; return folder.appendingPathComponent("phone-\(f.string(from: d)).csv") }
    private static func recorded(_ a: Date, _ b: Date) -> [Fix] {
        Set([day(a), day(b)]).flatMap { u in
            ((try? String(contentsOf: u, encoding: .utf8)) ?? "").split(separator: "\n").compactMap { l -> Fix? in
                let p = l.split(separator: ",").compactMap { Double($0) }
                guard p.count == 4, p[0] > a.timeIntervalSince1970 - 30, p[0] < b.timeIntervalSince1970 + 30 else { return nil }
                return Fix(time: Date(timeIntervalSince1970: p[0]), lat: p[1], lon: p[2], speed: p[3] >= 0 ? p[3] : nil)
            }
        }
    }
    func askPermission() { permission == .notDetermined ? manager.requestWhenInUseAuthorization() : manager.requestAlwaysAuthorization() }
    private func begin() {
        guard permission == .authorizedAlways || permission == .authorizedWhenInUse else { askPermission(); return }
        if permission == .authorizedAlways { manager.startMonitoringSignificantLocationChanges() }
        watch()
    }
    private func watch() {
        guard usePhone, !recording else { return }
        manager.allowsBackgroundLocationUpdates = true; manager.showsBackgroundLocationIndicator = false
        stillSince = Date(); recording = true; manager.startUpdatingLocation()
    }
    private func end() { manager.stopUpdatingLocation(); manager.stopMonitoringSignificantLocationChanges(); recording = false }
    /// The camera being in reach means you're in the car.
    func inCar() { if usePhone, permission == .authorizedAlways || permission == .authorizedWhenInUse { watch() } }

    nonisolated func locationManagerDidChangeAuthorization(_ m: CLLocationManager) {
        let s = m.authorizationStatus
        Task { @MainActor in self.permission = s; if self.usePhone, s == .authorizedAlways || s == .authorizedWhenInUse { self.begin() } }
    }
    nonisolated func locationManager(_ m: CLLocationManager, didUpdateLocations l: [CLLocation]) { Task { @MainActor in self.take(l) } }
    nonisolated func locationManager(_ m: CLLocationManager, didFailWithError error: Error) {}
    private func take(_ l: [CLLocation]) {
        guard usePhone else { return }
        // A big move wakes the app; from there it follows along until the car has stood still for five minutes.
        if !recording { watch(); return }
        var out = ""
        for x in l where x.horizontalAccuracy >= 0 && x.horizontalAccuracy < 65 {
            if x.speed > 3 { stillSince = nil } else if stillSince == nil { stillSince = x.timestamp }
            out += String(format: "%.1f,%.6f,%.6f,%.2f\n", x.timestamp.timeIntervalSince1970, x.coordinate.latitude, x.coordinate.longitude, x.speed)
        }
        if let s = stillSince, Date().timeIntervalSince(s) > 300 { manager.stopUpdatingLocation(); recording = false }
        guard !out.isEmpty else { return }
        let u = Self.day(l[0].timestamp)
        if let h = try? FileHandle(forWritingTo: u) { _ = try? h.seekToEnd(); try? h.write(contentsOf: Data(out.utf8)); try? h.close() } else { try? Data(out.utf8).write(to: u) }
    }
    func forgetAll() {
        routes = [:]; tried = [:]
        for u in (try? FileManager.default.contentsOfDirectory(at: Self.folder, includingPropertiesForKeys: nil)) ?? [] { try? FileManager.default.removeItem(at: u) }
    }
}

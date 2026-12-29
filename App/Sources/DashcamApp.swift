import DashKit
import SwiftUI

@main struct DashcamApp: App {
    @StateObject private var hub: Hub
    @StateObject private var saver: Saver
    @StateObject private var door: Door
    @Environment(\.scenePhase) private var phase
    @State private var camera = false
    private let engine = Engine.shared

    init() {
        let e = Engine.shared
        _hub = StateObject(wrappedValue: e.hub); _saver = StateObject(wrappedValue: e.saver); _door = StateObject(wrappedValue: e.door)
        #if DEBUG
        Practice.begin(e)
        #endif
        let bar = UITabBarAppearance(); bar.configureWithOpaqueBackground(); bar.backgroundColor = UIColor(Color.night)
        UITabBar.appearance().standardAppearance = bar; UITabBar.appearance().scrollEdgeAppearance = bar
        let nav = UINavigationBarAppearance(); nav.configureWithOpaqueBackground(); nav.backgroundColor = UIColor(Color.night); nav.shadowColor = .clear
        UINavigationBar.appearance().standardAppearance = nav; UINavigationBar.appearance().scrollEdgeAppearance = nav
    }
    var body: some Scene {
        WindowGroup {
            Locked { tabs }
                .shared(engine)
                .onOpenURL { u in if u.host == "events" { door.tab = 1 } }
                .onChange(of: phase) { p in
                    if p == .active { hub.start(); saver.go(); engine.backup.run(); Task { await engine.routes.load(hub.library.drives) }; if hub.link == .ready { engine.routes.inCar() } }
                    else if p == .background, saver.running.isEmpty { hub.rest() }
                }
                .onChange(of: hub.link) { l in if l == .ready { engine.routes.inCar(); saver.go() } }
                .onChange(of: saver.running.count) { n in if n == 0 { engine.backup.run() } }
                .onAppear(perform: begin)
        }
    }
    private var tabs: some View {
        TabView(selection: $door.tab) {
            DrivesView(camera: $camera, tab: $door.tab).tabItem { Label("Drives", systemImage: "road.lanes") }.tag(0)
            EventsView(camera: $camera).tabItem { Label("Events", systemImage: "exclamationmark.triangle") }.tag(1).badge(hub.events.filter(hub.isNew).count)
            LiveView(tab: $door.tab, camera: $camera).tabItem { Label("Live", systemImage: "dot.radiowaves.left.and.right") }.tag(2)
            SavedView().tabItem { Label("Saved", systemImage: "arrow.down.circle") }.tag(3).badge(saver.running.count)
        }
        .sheet(isPresented: $camera) { CameraView().shared(engine) }
    }
    private func begin() {
        hub.start(); saver.go()
        #if DEBUG
        if ["check", "settings", "controls", "nas", "routes"].contains(Launch.value("-screen") ?? "") { camera = true }
        if Launch.value("-pair") != nil { Task { for _ in 0..<30 where hub.link != .needsPairing { try? await Task.sleep(nanoseconds: 300_000_000) }; hub.pair() } }
        #endif
    }
}

extension View {
    @MainActor func shared(_ e: Engine) -> some View {
        environmentObject(e.hub).environmentObject(e.saver).environmentObject(e.journal).environmentObject(e.routes)
            .environmentObject(e.backup).environmentObject(e.detective).preferredColorScheme(.dark).tint(.sky)
    }
}

#if DEBUG
/// Sets things up when the app is run against the pretend camera and home.
@MainActor enum Practice {
    static func begin(_ e: Engine) {
        e.door.tab = ["events": 1, "event": 1, "live": 2, "saved": 3, "edit": 3, "evidence": 3, "join": 3][Launch.value("-screen") ?? ""] ?? 0
        if let h = Launch.value("-home") { e.routes.address = h; e.routes.token = "good"; e.routes.tracker = "device_tracker.car"; e.routes.trackerName = "Test Car Location" }
        if let n = Launch.value("-nas") { var d = NAS.Details(); d.address = n; d.user = "me"; d.password = "p&ss word"; e.backup.details = d; e.backup.on = true }
        if Launch.value("-marks") != nil, e.journal.bookmarks.isEmpty, let d = Calendar.current.date(bySettingHour: 8, minute: 19, second: 40, of: Date().addingTimeInterval(-86400)) { e.journal.add(d, "Nice view over the river") }
    }
}
#endif

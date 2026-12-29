import SwiftUI

@main struct DashcamApp: App {
    @StateObject private var hub: Hub
    @StateObject private var saver: Saver
    @Environment(\.scenePhase) private var phase
    @State private var tab: Int
    @State private var camera = false

    init() {
        let h = Hub()
        _hub = StateObject(wrappedValue: h); _saver = StateObject(wrappedValue: Saver(hub: h))
        let s = Launch.value("-screen") ?? ""
        _tab = State(initialValue: ["events": 1, "event": 1, "live": 2, "saved": 3][s] ?? 0)
        let bar = UITabBarAppearance(); bar.configureWithOpaqueBackground(); bar.backgroundColor = UIColor(Color.night)
        UITabBar.appearance().standardAppearance = bar; UITabBar.appearance().scrollEdgeAppearance = bar
        let nav = UINavigationBarAppearance(); nav.configureWithOpaqueBackground(); nav.backgroundColor = UIColor(Color.night); nav.shadowColor = .clear
        UINavigationBar.appearance().standardAppearance = nav; UINavigationBar.appearance().scrollEdgeAppearance = nav
    }
    var body: some Scene {
        WindowGroup {
            TabView(selection: $tab) {
                DrivesView(camera: $camera, tab: $tab).tabItem { Label("Drives", systemImage: "road.lanes") }.tag(0)
                EventsView(camera: $camera).tabItem { Label("Events", systemImage: "exclamationmark.triangle") }.tag(1).badge(hub.events.filter(hub.isNew).count)
                LiveView(tab: $tab, camera: $camera).tabItem { Label("Live", systemImage: "dot.radiowaves.left.and.right") }.tag(2)
                SavedView().tabItem { Label("Saved", systemImage: "arrow.down.circle") }.tag(3).badge(saver.running.count)
            }
            .tint(.sky).preferredColorScheme(.dark).environmentObject(hub).environmentObject(saver)
            .sheet(isPresented: $camera) { CameraView().environmentObject(hub).environmentObject(saver).preferredColorScheme(.dark).tint(.sky) }
            .onChange(of: phase) { p in if p == .active { hub.start(); saver.go() } else if p == .background, saver.running.isEmpty { hub.rest() } }
            .onAppear {
                hub.start(); saver.go()
                if Launch.value("-screen") == "check" { camera = true }
                #if DEBUG
                if Launch.value("-pair") != nil { Task { for _ in 0..<30 where hub.link != .needsPairing { try? await Task.sleep(nanoseconds: 300_000_000) }; hub.pair() } }
                #endif
            }
        }
    }
}

/// What to show when there's no camera, and the way to pair.
struct ConnectCard: View {
    @EnvironmentObject private var hub: Hub
    var body: some View {
        switch hub.link {
        case .ready: EmptyView()
        case .looking: HStack(spacing: 12) { ProgressView(); Text("Looking for your camera").foregroundStyle(Color.soft) }.frame(maxWidth: .infinity, alignment: .leading).padding(16).background(Color.panel, in: RoundedRectangle(cornerRadius: 16))
        case .away:
            VStack(alignment: .leading, spacing: 12) {
                Text("Join the camera's Wi-Fi").font(.head(24))
                VStack(alignment: .leading, spacing: 8) {
                    Text("1. Turn on Wi-Fi in the camera's menu.")
                    Text("2. On your iPhone, open Settings, then Wi-Fi, and join the network starting 70mai_A810.")
                    Text("3. If iPhone says there's no internet, choose to stay connected, then come back here.")
                }.font(.subheadline).foregroundStyle(Color.soft)
                if let p = hub.problem { Text(p).font(.footnote).foregroundStyle(Color.coral) }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(16).background(Color.panel, in: RoundedRectangle(cornerRadius: 16))
        case .needsPairing, .pairing:
            VStack(alignment: .leading, spacing: 14) {
                Text("Camera found").font(.head(24))
                if case .pairing(let press) = hub.link {
                    HStack(spacing: 12) { ProgressView(); Text(press ? "Now press the button on the camera to allow this iPhone." : "Asking the camera") }
                    Button("Cancel") { hub.stopPairing() }.buttonStyle(Pill(wide: true))
                } else {
                    Text("Pair once and the app remembers it. Do this while parked, because you'll need to press a button on the camera.").font(.subheadline).foregroundStyle(Color.soft)
                    if let p = hub.problem { Text(p).font(.footnote).foregroundStyle(Color.coral) }
                    Button("Pair with the camera") { hub.pair() }.buttonStyle(Pill(fill: .sky, ink: .ink, wide: true))
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(16).background(Color.panel, in: RoundedRectangle(cornerRadius: 16))
        }
    }
}

struct Header: View {
    let title: String
    @Binding var camera: Bool
    @EnvironmentObject private var hub: Hub
    private var status: String {
        switch hub.link {
        case .ready: return hub.loading && hub.library.drives.isEmpty ? "Reading the card" : hub.speed > 100_000 ? "A810 connected, \(Say.speed(hub.speed))" : "A810 connected"
        case .looking: return "Looking for the camera"
        case .away: return hub.library.drives.isEmpty ? "Not connected" : "Not connected, showing the last list"
        default: return "Needs pairing"
        }
    }
    var body: some View {
        HStack(alignment: .bottom) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.head(36)).accessibilityAddTraits(.isHeader)
                HStack(spacing: 6) { Circle().fill(hub.link == .ready ? Color.sky : Color.coral).frame(width: 8, height: 8); Text(status) }.font(.subheadline).foregroundStyle(Color.soft)
            }
            Spacer()
            Button { camera = true } label: { RoundIcon(name: "slider.horizontal.3", size: 44) }.accessibilityLabel("Camera and settings")
        }.padding(.top, 12)
    }
}

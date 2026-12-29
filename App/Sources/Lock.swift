import LocalAuthentication
import SwiftUI

/// Asks for Face ID when the lock is on, and hides everything in the app switcher.
struct Locked<Content: View>: View {
    @ViewBuilder var content: () -> Content
    @AppStorage("lock") private var lock = false
    @Environment(\.scenePhase) private var phase
    @State private var open = false
    @State private var asking = false
    var body: some View {
        Group {
            if lock && (!open || phase == .background) {
                VStack(spacing: 20) {
                    Image(systemName: "lock.fill").font(.largeTitle).foregroundStyle(Color.soft)
                    Text("Dashcam is locked").font(.head(24))
                    Button("Unlock", action: ask).buttonStyle(Pill(fill: .sky, ink: .ink))
                }.frame(maxWidth: .infinity, maxHeight: .infinity).background(Color.night.ignoresSafeArea())
            } else { content() }
        }
        .onAppear { if lock { ask() } }
        .onChange(of: lock) { if $0 { open = true } }
        .onChange(of: phase) { p in if p == .background { open = false }; if p == .active, lock, !open { ask() } }
    }
    private func ask() {
        guard !asking else { return }
        asking = true
        Task { @MainActor in open = await Self.check("Open your dashcam footage"); asking = false }
    }
    static func check(_ why: String) async -> Bool {
        let c = LAContext()
        // With no passcode on the phone there's nothing to ask for, so it can't lock you out.
        guard c.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else { return true }
        return (try? await c.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: why)) ?? false
    }
}

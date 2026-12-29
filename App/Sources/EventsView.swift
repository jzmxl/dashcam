import DashKit
import SwiftUI

extension Shot {
    var title: String { kind == .parked ? "While parked" : "Emergency clip" }
}

struct EventsView: View {
    @Binding var camera: Bool
    @EnvironmentObject private var hub: Hub
    @EnvironmentObject private var saver: Saver
    @State private var filter = 0
    @State private var path: [Shot] = []
    private var shown: [Shot] { hub.events.filter { filter == 0 || (filter == 1) == ($0.kind == .event) } }

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    Header(title: headline, camera: $camera)
                    ConnectCard()
                    if !hub.library.events.isEmpty {
                        HStack(spacing: 8) { ForEach(Array(["All", "Driving", "Parked"].enumerated()), id: \.offset) { i, n in Button(n) { filter = i }.buttonStyle(Pill(fill: filter == i ? .white : .raised, ink: filter == i ? .night : .white, height: 44)).accessibilityAddTraits(filter == i ? .isSelected : []) } }
                    }
                    if let e = shown.first { top(e) }
                    ForEach(shown.dropFirst()) { e in NavigationLink(value: e) { row(e) }.buttonStyle(.plain) }
                    if shown.isEmpty, hub.link == .ready || !hub.library.drives.isEmpty { Text(hub.loading ? "Reading the card" : "No events here.").foregroundStyle(Color.soft).frame(maxWidth: .infinity).padding(40) }
                    if hub.hiddenCount > 0 { Button("Show \(hub.hiddenCount) hidden") { hub.unhideAll() }.font(.subheadline.weight(.semibold)).frame(minHeight: 44) }
                }.padding(.horizontal, 20).padding(.bottom, 24)
            }
            .refreshable { await hub.refresh() }
            .background(Color.night).toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: Shot.self) { EventView(shot: $0) }
        }
        #if DEBUG
        .task {
            guard Launch.value("-screen") == "event" else { return }
            while hub.events.isEmpty || hub.link != .ready { try? await Task.sleep(nanoseconds: 200_000_000) }
            path = [hub.events[0]]
        }
        #endif
    }
    private var headline: String { let n = hub.events.filter(hub.isNew).count; return n == 0 ? "Events" : n == 1 ? "1 new event" : "\(n) new events" }

    private func top(_ e: Shot) -> some View {
        VStack(spacing: 10) {
            NavigationLink(value: e) {
                Picture(file: e.main).frame(height: 220)
                    .overlay(alignment: .bottom) {
                        HStack { VStack(alignment: .leading, spacing: 2) { Text(e.title).font(.head(24)); Text(Say.moment(e.start)).font(.subheadline) }; Spacer(); RoundIcon(name: "play.fill", size: 50, fill: .white, ink: .night) }.padding(14).background(Color.night.opacity(0.72))
                    }.clipShape(RoundedRectangle(cornerRadius: 18)).contentShape(Rectangle())
            }.buttonStyle(.plain)
            HStack(spacing: 10) {
                if saver.saved(e) { Label("Saved", systemImage: "checkmark").font(.headline).frame(maxWidth: .infinity, minHeight: 48) }
                else { Button("Save to phone") { saver.save(e, title: e.title); hub.markSeen(e) }.buttonStyle(Pill(fill: .coral, ink: .ink, wide: true)) }
                Button("Hide") { withAnimation { hub.hide(e) } }.buttonStyle(Pill(wide: true))
            }
        }
    }
    private func row(_ e: Shot) -> some View {
        HStack(spacing: 14) {
            Picture(file: e.main).frame(width: 108, height: 62).clipShape(RoundedRectangle(cornerRadius: 10))
            VStack(alignment: .leading, spacing: 2) { Text(e.title).font(.head(18, .semibold)); Text(Say.moment(e.start)).font(.subheadline).foregroundStyle(Color.soft) }
            Spacer(minLength: 0)
            if saver.saved(e) { Text("Saved").font(.subheadline).foregroundStyle(Color.sky) } else if hub.isNew(e) { Text("New").font(.subheadline.weight(.semibold)).foregroundStyle(Color.coral) }
        }.contentShape(Rectangle())
        .contextMenu { Button { saver.save(e, title: e.title) } label: { Label("Save to phone", systemImage: "arrow.down") }; Button { hub.hide(e) } label: { Label("Hide", systemImage: "eye.slash") } }
    }
}
extension Saver {
    func saved(_ s: Shot) -> Bool { jobs.contains { !$0.isFailed && $0.pieces.contains { $0.file.name == s.front?.name || $0.file.name == s.rear?.name } && $0.recorded == s.start } }
}

struct EventView: View {
    let shot: Shot
    @EnvironmentObject private var hub: Hub
    var body: some View { EventScreen(shot: shot, hub: hub) }
}
private struct EventScreen: View {
    let shot: Shot
    @EnvironmentObject private var saver: Saver
    @ObservedObject private var hub: Hub
    @StateObject private var p: PairPlayer
    @State private var big: Side?
    @Environment(\.dismiss) private var dismiss
    init(shot: Shot, hub: Hub) { self.shot = shot; self.hub = hub; _p = StateObject(wrappedValue: PairPlayer(shot, hub: hub)) }
    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 3) {
                ForEach(Side.allCases.filter { big == nil || big == $0 }, id: \.self) { s in
                    if let player = p.players[s] {
                        Screen(player: player).aspectRatio(16 / 9, contentMode: .fit)
                            .overlay(alignment: .topLeading) { Text(s == .front ? "Front" : "Rear").font(.footnote.weight(.semibold)).padding(.horizontal, 10).padding(.vertical, 5).background(Color.night, in: RoundedRectangle(cornerRadius: 6)).padding(10) }
                            .overlay { if p.opening, player.currentItem == nil { ProgressView().tint(.white) } }
                            .onTapGesture { withAnimation { big = big == nil ? s : nil } }.accessibilityHint("Double tap to make this view larger or smaller")
                    }
                }
            }
            VStack(spacing: 16) {
                if let e = p.problem { Text(e).font(.subheadline).foregroundStyle(Color.coral) }
                VStack(spacing: 4) {
                    Slider(value: Binding(get: { min(p.position, p.length) }, set: { p.seek($0, exact: false) }), in: 0...p.length) { on in if on { p.pause() } else { p.seek(p.position) } }.accessibilityLabel("Position")
                    HStack { Text(Say.clock(shot.start.addingTimeInterval(p.position))); Spacer(); Text(Say.clock(shot.start.addingTimeInterval(p.length))) }.font(.subheadline).monospacedDigit().foregroundStyle(Color.soft)
                }
                HStack(spacing: 14) {
                    Button("Slow") { p.slow.toggle() }.buttonStyle(Pill(fill: p.slow ? .white : .raised, ink: p.slow ? .night : .white)).accessibilityAddTraits(p.slow ? .isSelected : [])
                    Button { p.step(-1) } label: { RoundIcon(name: "backward.frame.fill") }.accessibilityLabel("Back one frame")
                    Button { p.toggle() } label: { RoundIcon(name: p.playing ? "pause.fill" : "play.fill", size: 60, fill: .white, ink: .night) }.accessibilityLabel(p.playing ? "Pause" : "Play")
                    Button { p.step(1) } label: { RoundIcon(name: "forward.frame.fill") }.accessibilityLabel("Forward one frame")
                }
                Spacer(minLength: 0)
                HStack(spacing: 10) {
                    if saver.saved(shot) { Label("Saved", systemImage: "checkmark").font(.headline).frame(maxWidth: .infinity, minHeight: 54) }
                    else { Button(shot.front != nil && shot.rear != nil ? "Save both views" : "Save to phone") { saver.save(shot, title: shot.title) }.buttonStyle(Pill(fill: .coral, ink: .ink, height: 54, wide: true)) }
                    Button("Hide") { hub.hide(shot); dismiss() }.buttonStyle(Pill(height: 54))
                }
            }.padding(20)
        }
        .frame(maxHeight: .infinity, alignment: .top).background(Color.night)
        .navigationTitle("\(shot.title), \(Say.time(shot.start))").navigationBarTitleDisplayMode(.inline).toolbar(.hidden, for: .tabBar)
        .onAppear { p.start() }.onDisappear { p.close() }
    }
}

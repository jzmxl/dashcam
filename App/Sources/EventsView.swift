import DashKit
import SwiftUI

extension Shot {
    var title: String { kind == .parked ? "While parked" : "Emergency clip" }
}
extension Saver {
    /// Every side of this event is safely on the phone or the NAS.
    func finished(_ s: Shot) -> Bool {
        [s.front, s.rear].compactMap { $0 }.allSatisfy { f in jobs.contains { $0.isDone && $0.edited != true && $0.recorded == s.start && $0.pieces.contains { $0.file.name == f.name && $0.from == 0 && $0.to >= 3600 } } }
    }
    func saved(_ s: Shot) -> Bool {
        jobs.contains { j in !j.isFailed && j.edited != true && j.recorded == s.start && j.pieces.contains { $0.file.name == s.front?.name || $0.file.name == s.rear?.name } }
    }
}

struct EventsView: View {
    @Binding var camera: Bool
    @EnvironmentObject private var hub: Hub
    @EnvironmentObject private var saver: Saver
    @EnvironmentObject private var journal: Journal
    @EnvironmentObject private var detective: Detective
    @State private var filter = 0
    @State private var path: [Shot] = []
    @State private var deleting: Shot?
    @AppStorage("hideNothing") private var hideNothing = false
    private var quiet: Int { hub.events.filter { journal.seen[$0.id] == .nothing }.count }
    private var shown: [Shot] {
        hub.events.filter { e in
            if hideNothing, journal.seen[e.id] == .nothing { return false }
            return filter == 0 || (filter == 1) == (e.kind == .event)
        }
    }

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    Header(title: headline, camera: $camera)
                    ConnectCard()
                    if !hub.library.events.isEmpty { HStack(spacing: 8) { choice(0, "All"); choice(1, "Driving"); choice(2, "Parked") } }
                    if quiet > 0 { Toggle("Hide \(quiet) where nothing moved", isOn: $hideNothing).font(.subheadline).tint(.sky) }
                    if detective.busy { HStack(spacing: 10) { ProgressView(); Text("Looking through parking clips").font(.subheadline).foregroundStyle(Color.soft) } }
                    if let e = shown.first { top(e) }
                    ForEach(shown.dropFirst()) { e in NavigationLink(value: e) { row(e) }.buttonStyle(.plain) }
                    if shown.isEmpty, hub.link == .ready || !hub.library.drives.isEmpty { Text(hub.loading ? "Reading the card" : "No events here.").foregroundStyle(Color.soft).frame(maxWidth: .infinity).padding(40) }
                    if hub.hiddenCount > 0 { Button("Show \(hub.hiddenCount) hidden") { hub.unhideAll() }.font(.subheadline.weight(.semibold)).frame(minHeight: 44) }
                }.padding(.horizontal, 20).padding(.bottom, 24)
            }
            .refreshable { await hub.refresh() }
            .background(Color.night).toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: Shot.self) { EventView(shot: $0) }
            .deleteFromCamera($deleting)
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
    private func choice(_ i: Int, _ n: String) -> some View {
        Button(n) { filter = i }.buttonStyle(Pill(fill: filter == i ? .white : .raised, ink: filter == i ? .night : .white, height: 44)).accessibilityAddTraits(filter == i ? .isSelected : [])
    }
    private func about(_ e: Shot) -> String {
        let when = Say.moment(e.start)
        switch journal.seen[e.id] {
        case .person: return when + ". Person seen"
        case .movement: return when + ". Something moved"
        case .nothing: return when + ". Nothing moved"
        case nil: return when
        }
    }
    private func top(_ e: Shot) -> some View {
        VStack(spacing: 10) {
            NavigationLink(value: e) {
                Picture(file: e.main).frame(height: 220)
                    .overlay(alignment: .bottom) {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) { Text(e.title).font(.head(24)); Text(about(e)).font(.subheadline) }
                            Spacer(); RoundIcon(name: "play.fill", size: 50, fill: .white, ink: .night)
                        }.padding(14).background(Color.night.opacity(0.72))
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
            VStack(alignment: .leading, spacing: 2) { Text(e.title).font(.head(18, .semibold)); Text(about(e)).font(.subheadline).foregroundStyle(Color.soft) }
            Spacer(minLength: 0)
            if saver.saved(e) { Text("Saved").font(.subheadline).foregroundStyle(Color.sky) } else if hub.isNew(e) { Text("New").font(.subheadline.weight(.semibold)).foregroundStyle(Color.coral) }
        }.contentShape(Rectangle())
        .contextMenu {
            Button { saver.save(e, title: e.title) } label: { Label("Save to phone", systemImage: "arrow.down") }
            Button { hub.hide(e) } label: { Label("Hide", systemImage: "eye.slash") }
            Button(role: .destructive) { deleting = e } label: { Label("Delete from camera", systemImage: "trash") }
        }
    }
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
    @State private var zoomed = false
    @State private var deleting: Shot?
    @State private var still: UIImage?
    @State private var reading = false
    @State private var fetching = false
    @Environment(\.dismiss) private var dismiss
    init(shot: Shot, hub: Hub) { self.shot = shot; self.hub = hub; _p = StateObject(wrappedValue: PairPlayer(shot, hub: hub)) }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 3) { ForEach(Side.allCases.filter { big == nil || big == $0 }, id: \.self) { view($0) } }
            VStack(spacing: 16) {
                if let e = p.problem { Text(e).font(.subheadline).foregroundStyle(Color.coral) }
                scrubber; buttons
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
        .toolbar { ToolbarItem(placement: .navigationBarTrailing) { more } }
        .sheet(isPresented: $reading) { PlateSheet(picture: still, time: shot.start.addingTimeInterval(p.position)) }
        .deleteFromCamera($deleting) { dismiss() }
        .onAppear { p.start() }.onDisappear { p.close() }
    }
    @ViewBuilder private func view(_ s: Side) -> some View {
        if let player = p.players[s] {
            Zoomable(zoomed: $zoomed, tap: { withAnimation { big = big == nil ? s : nil } }) { Screen(player: player) }
                .aspectRatio(16 / 9, contentMode: .fit)
                .overlay(alignment: .topLeading) { Text(s == .front ? "Front" : "Rear").font(.footnote.weight(.semibold)).padding(.horizontal, 10).padding(.vertical, 5).background(Color.night, in: RoundedRectangle(cornerRadius: 6)).padding(10).allowsHitTesting(false) }
                .overlay { if p.opening, player.currentItem == nil { ProgressView().tint(.white) } }
                .accessibilityElement(children: .combine).accessibilityLabel(s == .front ? "Front view" : "Rear view").accessibilityHint("Double tap to make this view larger or smaller")
        }
    }
    private var scrubber: some View {
        VStack(spacing: 4) {
            Slider(value: Binding(get: { min(p.position, p.length) }, set: { p.seek($0, exact: false) }), in: 0...p.length) { on in if on { p.pause() } else { p.seek(p.position) } }.accessibilityLabel("Position")
            HStack { Text(Say.clock(shot.start.addingTimeInterval(p.position))); Spacer(); Text(Say.clock(shot.start.addingTimeInterval(p.length))) }.font(.subheadline).monospacedDigit().foregroundStyle(Color.soft)
        }
    }
    private var buttons: some View {
        HStack(spacing: 14) {
            Button("Slow") { p.slow.toggle() }.buttonStyle(Pill(fill: p.slow ? .white : .raised, ink: p.slow ? .night : .white)).accessibilityAddTraits(p.slow ? .isSelected : [])
            Button { p.step(-1) } label: { RoundIcon(name: "backward.frame.fill") }.accessibilityLabel("Back one frame")
            Button { p.toggle() } label: { RoundIcon(name: p.playing ? "pause.fill" : "play.fill", size: 60, fill: .white, ink: .night) }.accessibilityLabel(p.playing ? "Pause" : "Play")
            Button { p.step(1) } label: { RoundIcon(name: "forward.frame.fill") }.accessibilityLabel("Forward one frame")
        }
    }
    private var more: some View {
        Menu {
            Toggle(isOn: $p.bright) { Label("Brighten", systemImage: "sun.max") }
            Button { readPlate() } label: { Label("Read number plate", systemImage: "text.viewfinder") }
            Divider()
            Button(role: .destructive) { deleting = shot } label: { Label("Delete from camera", systemImage: "trash") }
        } label: { if fetching { ProgressView() } else { Image(systemName: "ellipsis.circle").font(.title3) } }.accessibilityLabel("More")
    }
    private func readPlate() {
        p.pause(); fetching = true
        let side = big ?? (shot.front == nil ? .rear : .front)
        Task {
            let f = Frames(hub); defer { f.stop(); fetching = false }
            guard let file = shot.file(side) else { return }
            still = await f.image(file, at: p.position - shot.lag(side), width: 3840, full: true, exact: true); reading = still != nil
        }
    }
}

extension View {
    /// Asks first, and says plainly that there's no way back.
    func deleteFromCamera(_ s: Binding<Shot?>, done: @escaping () -> Void = {}) -> some View { modifier(Deleter(shot: s, done: done)) }
}
private struct Deleter: ViewModifier {
    @Binding var shot: Shot?
    let done: () -> Void
    @EnvironmentObject private var hub: Hub
    @EnvironmentObject private var saver: Saver
    private var warning: String {
        guard let s = shot else { return "" }
        let copy = saver.finished(s) ? "Your saved copy stays." : saver.saved(s) ? "It's still being saved, and deleting it now would lose it." : "You haven't saved a copy."
        return "\(Say.moment(s.start)), front and rear. This can't be undone. \(copy)"
    }
    func body(content: Content) -> some View {
        content.confirmationDialog("Delete this clip from the camera?", isPresented: Binding(get: { shot != nil }, set: { if !$0 { shot = nil } }), titleVisibility: .visible) {
            if let s = shot, saver.saved(s), !saver.finished(s) { } else { Button("Delete from camera", role: .destructive) {
                if let s = shot { Task { await hub.delete([s.front, s.rear].compactMap { $0 }); done() } }
                shot = nil
            } }
        } message: { Text(warning) }
    }
}

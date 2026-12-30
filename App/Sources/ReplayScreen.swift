import DashKit
import SwiftUI

struct ReplayScreen: View {
    @StateObject private var m: ReplayModel
    @EnvironmentObject private var routes: Routes
    @EnvironmentObject private var saver: Saver
    @EnvironmentObject private var hub: Hub
    @Environment(\.dismiss) private var dismiss
    @Environment(\.verticalSizeClass) private var tall
    @State private var lining = false
    @State private var sharing = false

    init(_ s: ReplayModel.Source, hub: Hub, saver: Saver) { _m = StateObject(wrappedValue: ReplayModel(s, hub: hub, saver: saver)) }
    private var wide: Bool { tall == .compact }

    var body: some View {
        VStack(spacing: 0) {
            bar
            stage.frame(maxHeight: .infinity)
            panel
        }
        .background(Color.night.ignoresSafeArea()).preferredColorScheme(.dark).statusBarHidden(wide)
        .onAppear(perform: open).onDisappear { if sharing { return }; m.close(); UIApplication.shared.isIdleTimerDisabled = false }
        .sheet(isPresented: $lining) { LineUp(shift: $m.shift).presentationDetents([.height(300)]) }
        .fullScreenCover(isPresented: $sharing) { ShareReplay(model: m, hub: hub).shared(Engine.shared) }
    }
    private func open() {
        UIApplication.shared.isIdleTimerDisabled = true
        m.load(routes); if Launch.value("-still") == nil { m.play() }
        #if DEBUG
        if Launch.value("-satellite") != nil { m.satellite = true }
        if Launch.value("-share") != nil { Task { try? await Task.sleep(nanoseconds: 12_000_000_000); m.pause(); sharing = true } }
        #endif
    }

    // MARK: Top

    private var bar: some View {
        HStack(spacing: 8) {
            Button { dismiss() } label: { RoundIcon(name: "xmark", size: 44) }.accessibilityLabel("Close")
            HStack(spacing: 2) { ForEach(ReplayLook.allCases) { l in choice(l) } }
                .padding(3).background(Color.panel, in: Capsule()).accessibilityElement(children: .contain).accessibilityLabel("Look")
            more
        }.padding(.horizontal, 14).padding(.vertical, 8)
    }
    private func choice(_ l: ReplayLook) -> some View {
        let on = m.look == l
        return Button { withAnimation(.easeInOut(duration: 0.25)) { m.show(l) } } label: {
            Label(l.short, systemImage: l.icon).labelStyle(.titleAndIcon).font(.subheadline.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.7)
                .foregroundStyle(on ? Color.night : .white).padding(.horizontal, 6).frame(maxWidth: .infinity, minHeight: 38).background(on ? Color.white : .clear, in: Capsule()).contentShape(Capsule())
        }.buttonStyle(.plain).accessibilityLabel(l.name).accessibilityAddTraits(on ? .isSelected : [])
    }
    private var more: some View {
        Menu {
            if !m.jumps.isEmpty {
                Menu { ForEach(m.jumps.prefix(40)) { j in Button { m.seek(j.time.addingTimeInterval(-3)) } label: { Label("\(Say.clock(j.time)) \(j.title)", systemImage: j.icon) } } } label: { Label("Jump to", systemImage: "arrow.right.to.line") }
            }
            Picker("Speed", selection: $m.rate) { Text("Half speed").tag(0.5); Text("Normal").tag(1.0); Text("Double speed").tag(2.0); if m.player == nil { Text("4 times").tag(4.0); Text("8 times").tag(8.0) } }.pickerStyle(.menu)
            Toggle(isOn: $m.satellite) { Label("Satellite view", systemImage: "globe.europe.africa") }
            if m.player != nil { Button { lining = true } label: { Label("Line up map and clip", systemImage: "arrow.left.arrow.right") } }
            if let p = m.player, m.look != .trip { Button { p.show(p.side == .front ? .rear : .front) } label: { Label(p.side == .front ? "Show rear camera" : "Show front camera", systemImage: "arrow.triangle.2.circlepath.camera") } }
            Divider()
            Button { m.pause(); sharing = true } label: { Label("Share as video", systemImage: "square.and.arrow.up") }.disabled(m.track == nil)
        } label: { RoundIcon(name: "ellipsis", size: 44) }.accessibilityLabel("More")
    }

    // MARK: Middle

    private var hasClip: Bool { m.player != nil || !(m.reel?.clips.isEmpty ?? true) }
    /// One arrangement for all three looks, so the map and the clip carry on when the look changes.
    private var stage: some View {
        GeometryReader { g in
            let z = g.size, split = m.look == .split, clip = clipBox(z)
            ZStack(alignment: .topLeading) {
                map.frame(width: split && wide ? z.width - clip.width : z.width, height: split && !wide ? max(0, z.height - clip.height) : z.height)
                    .offset(x: split && wide ? clip.width : 0, y: split && !wide ? clip.height : 0)
                if m.look != .trip, split || hasClip {
                    footage(corner: !split).frame(width: clip.width, height: clip.height)
                        .clipShape(RoundedRectangle(cornerRadius: split ? 0 : 12)).overlay { if !split { RoundedRectangle(cornerRadius: 12).stroke(.white, lineWidth: 2) } }
                        .offset(x: clip.minX, y: clip.minY)
                }
                if m.look == .trip { key.padding(12) }
            }
        }.clipped()
    }
    private func clipBox(_ z: CGSize) -> CGRect {
        if m.look == .split { return wide ? CGRect(x: 0, y: 0, width: min(z.width * 0.6, z.height * 16 / 9), height: z.height) : CGRect(x: 0, y: 0, width: z.width, height: min(z.height * 0.5, z.width * 9 / 16)) }
        let w = min(210, z.width * 0.44); return CGRect(x: z.width - w - 12, y: 12, width: w, height: w * 9 / 16)
    }
    private var map: some View {
        ZStack {
            StageView(model: m).accessibilityElement().accessibilityLabel("3D map of the drive").accessibilityHint("Pinch to zoom, drag sideways to turn, double tap to go back")
            if m.track == nil {
                VStack(spacing: 14) {
                    if let p = m.problem { Text(p).multilineTextAlignment(.center) } else { ProgressView().controlSize(.large).tint(.white); Text("Finding the route") }
                }.padding(24).frame(maxWidth: .infinity, maxHeight: .infinity).background(Color.night)
            }
        }
    }
    @ViewBuilder private func footage(corner: Bool) -> some View {
        ZStack {
            Color.black
            if let p = m.player {
                Screen(player: p.player)
                if p.problem != nil {
                    if corner { Image(systemName: "video.slash").font(.title2).foregroundStyle(Color.soft) }
                    else { VStack(spacing: 12) { Text(p.problem ?? "").multilineTextAlignment(.center).font(.subheadline); Button("Try again") { p.play(); m.play() }.buttonStyle(Pill(height: 44)) }.padding(16) }
                } else if p.waiting { ProgressView().tint(.white) }
            } else if let r = m.reel {
                Screen(player: r.player).opacity(r.current == nil ? 0 : 1)
                if r.current == nil { Text(corner ? "No clip here" : r.clips.isEmpty ? "No clips were saved from this drive." : "No clip was saved from this part.").font(corner ? .footnote : .subheadline).foregroundStyle(Color.soft).multilineTextAlignment(.center).padding(10) }
            }
        }
        .contentShape(Rectangle()).onTapGesture { if corner { withAnimation(.easeInOut(duration: 0.25)) { m.show(.split) } } else { m.toggle() } }
        .accessibilityElement(children: .contain).accessibilityLabel(corner ? "Dashcam clip. Tap to enlarge" : "Dashcam clip")
    }
    private var key: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let t = m.track { Text(String(format: "%.1f miles, ", t.distance / 1609.344) + Say.long(t.length)).font(.head(20)) }
            HStack(spacing: 12) {
                if m.knowsEngine { swatch(.sky, "Battery"); swatch(.coral, "Petrol") }
                Text("Taller is faster").foregroundStyle(Color.soft)
            }.font(.footnote)
        }.padding(12).background(Color.night.opacity(0.85), in: RoundedRectangle(cornerRadius: 14))
    }
    private func swatch(_ c: Color, _ n: String) -> some View { HStack(spacing: 5) { RoundedRectangle(cornerRadius: 3).fill(c).frame(width: 10, height: 10); Text(n) } }

    // MARK: Bottom

    private var panel: some View {
        VStack(spacing: wide ? 6 : 12) {
            HStack(alignment: .center, spacing: 16) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(m.mph.map(String.init) ?? "–").font(.head(wide ? 30 : 44)).monospacedDigit().frame(minWidth: wide ? 40 : 56, alignment: .trailing)
                    Text("mph").font(.subheadline).foregroundStyle(Color.soft)
                }.accessibilityElement(children: .combine)
                if let b = m.battery { charge(b) } else { Spacer(minLength: 0) }
                Button { m.toggle() } label: { RoundIcon(name: m.playing ? "pause.fill" : "play.fill", size: wide ? 44 : 54, fill: .white, ink: .night) }.accessibilityLabel(m.playing ? "Pause" : "Play").disabled(m.track == nil)
            }
            Timeline(m: m).frame(height: wide ? 30 : 52)
            HStack {
                Text(Say.clock(m.now)).monospacedDigit()
                Spacer()
                if !m.exact, m.track != nil, !wide { Text("Speed is approximate") }
                Spacer()
                Text(Say.time(m.end)).monospacedDigit()
            }.font(.footnote).foregroundStyle(Color.soft)
        }.padding(.horizontal, 18).padding(.top, 12).padding(.bottom, 6).background(Color.night)
    }
    private func charge(_ b: Int) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                if m.knowsEngine { Text(m.petrol ? "Petrol engine on" : "On battery").foregroundStyle(m.petrol ? Color.coral : .white) } else { Text("Battery") }
                Spacer(); Text("\(b)%").monospacedDigit()
            }.font(.subheadline).lineLimit(1).minimumScaleFactor(0.7)
            GeometryReader { g in ZStack(alignment: .leading) { Capsule().fill(Color.raised); Capsule().fill(Color.sky).frame(width: g.size.width * CGFloat(max(0, min(100, b))) / 100) } }.frame(height: 7)
        }.accessibilityElement(children: .combine)
    }
}

/// The drive's speed from start to finish. Drag along it to move.
private struct Timeline: View {
    @ObservedObject var m: ReplayModel
    var body: some View {
        let v = m.graph, start = m.start, length = m.length, now = m.now
        let petrol = m.knowsEngine ? m.log.petrolSpans(m.start, m.end) : [], events = m.jumps.filter { $0.icon == "exclamationmark.triangle" }.map(\.time)
        return GeometryReader { g in
            Canvas { c, z in
                let top = max(20, v.max() ?? 20), w = z.width, h = z.height
                func x(_ t: Date) -> CGFloat { CGFloat(max(0, min(1, t.timeIntervalSince(start) / length))) * w }
                var area = Path(); area.move(to: CGPoint(x: 0, y: h))
                if v.count > 1 { for (i, s) in v.enumerated() { area.addLine(to: CGPoint(x: w * CGFloat(i) / CGFloat(v.count - 1), y: h - 3 - (h - 10) * CGFloat(s / top))) } }
                area.addLine(to: CGPoint(x: w, y: h)); area.closeSubpath()
                c.fill(area, with: .color(.deepSky))
                for s in petrol {
                    var k = c; k.clip(to: Path(CGRect(x: x(s.start), y: 0, width: max(1, x(s.end) - x(s.start)), height: h))); k.fill(area, with: .color(Color.coral.opacity(0.75)))
                }
                for t in events { c.fill(Path(roundedRect: CGRect(x: x(t) - 2, y: 0, width: 4, height: h), cornerRadius: 2), with: .color(.coral)) }
                c.fill(Path(roundedRect: CGRect(x: min(w - 3, max(0, x(now) - 1.5)), y: 0, width: 3, height: h), cornerRadius: 1.5), with: .color(.white))
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { v in m.seek(m.start.addingTimeInterval(m.length * Double(v.location.x / max(1, g.size.width))), exact: false) }
                .onEnded { v in m.seek(m.start.addingTimeInterval(m.length * Double(v.location.x / max(1, g.size.width)))) })
        }
        .accessibilityElement().accessibilityLabel("Position in the drive").accessibilityValue(Say.clock(m.now))
        .accessibilityAdjustableAction { m.seek(m.now.addingTimeInterval($0 == .increment ? 15 : -15)) }
    }
}

private struct LineUp: View {
    @Binding var shift: Double
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Line up map and clip").font(.head(24))
            Text("If the car turns on the map before it does in the clip, move the map back. This is remembered.").font(.subheadline).foregroundStyle(Color.soft)
            Stepper(value: $shift, in: -30...30, step: 0.5) { Text(shift == 0 ? "No change" : String(format: "Map %.1f s %@", abs(shift), shift > 0 ? "forward" : "back")).font(.headline) }
            Button("Done") { dismiss() }.buttonStyle(Pill(fill: .sky, ink: .ink, height: 52, wide: true))
        }.padding(20).frame(maxHeight: .infinity, alignment: .top).background(Color.night)
    }
}

/// Trips that Home Assistant remembers, day by day, whether or not there's footage.
struct OldDrives: View {
    private struct Trip: Identifiable { let visit: Visit, route: Route; var start: Date { route.fixes[0].time }; var end: Date { route.fixes.last!.time }; var id: Date { start } }
    @EnvironmentObject private var hub: Hub
    @EnvironmentObject private var saver: Saver
    @EnvironmentObject private var routes: Routes
    @State private var day = Calendar.current.startOfDay(for: Date())
    @State private var trips: [Trip] = []
    @State private var busy = false
    @State private var problem: String?
    @State private var open: Trip?
    private var today: Date { Calendar.current.startOfDay(for: Date()) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Button { move(-1) } label: { RoundIcon(name: "chevron.left", size: 44) }.accessibilityLabel("Day before")
                    Spacer()
                    DatePicker("Day", selection: $day, in: ...Date(), displayedComponents: .date).labelsHidden()
                    Spacer()
                    Button { move(1) } label: { RoundIcon(name: "chevron.right", size: 44) }.accessibilityLabel("Day after").disabled(day >= today).opacity(day >= today ? 0.35 : 1)
                }.padding(.vertical, 14)
                if routes.home == nil || routes.tracker.isEmpty {
                    VStack(spacing: 14) { Text("Connect your car in Home Assistant to replay drives from before.").multilineTextAlignment(.center).foregroundStyle(Color.soft); NavigationLink("Set up routes") { RouteSettings() }.buttonStyle(Pill(fill: .sky, ink: .ink)) }.frame(maxWidth: .infinity).padding(30)
                } else if busy { ProgressView().frame(maxWidth: .infinity).padding(50) }
                else if let p = problem { VStack(spacing: 14) { Text(p).multilineTextAlignment(.center).foregroundStyle(Color.coral); Button("Try again") { Task { await load() } }.buttonStyle(Pill()) }.frame(maxWidth: .infinity).padding(30) }
                else if trips.isEmpty { Text("No drives on this day.").foregroundStyle(Color.soft).frame(maxWidth: .infinity).padding(50) }
                else { ForEach(trips) { t in Button { open = t } label: { row(t) }.buttonStyle(.plain) } }
            }.padding(.horizontal, 20)
        }
        .background(Color.night).navigationTitle("Replay a drive").navigationBarTitleDisplayMode(.inline)
        .task(id: "\(day.timeIntervalSince1970)\(routes.tracker)") { await load() }
        .fullScreenCover(item: $open) { t in ReplayScreen(source(t), hub: hub, saver: saver).shared(Engine.shared) }
    }
    private func move(_ n: Int) { if let d = Calendar.current.date(byAdding: .day, value: n, to: day) { day = min(d, today) } }
    private func drive(_ t: Trip) -> Drive? { hub.library.drive(containing: t.start.addingTimeInterval(t.end.timeIntervalSince(t.start) / 2)) }
    private func source(_ t: Trip) -> ReplayModel.Source { drive(t).map { .drive($0, at: max(0, t.start.timeIntervalSince($0.start))) } ?? .trip(t.visit) }
    private func row(_ t: Trip) -> some View {
        let used = t.visit.log.battery(at: t.start).flatMap { a in t.visit.log.battery(at: t.end).map { a - $0 } }, saved = Reel.within(saver.jobs, t.start, t.end).count
        let notes = [Say.long(t.end.timeIntervalSince(t.start)), used.flatMap { $0 > 0 ? "\($0)% battery" : nil }, drive(t) != nil ? "footage on the camera" : saved > 0 ? "\(saved) saved clip\(saved == 1 ? "" : "s")" : nil].compactMap { $0 }
        return HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text("\(Say.time(t.start)) to \(Say.time(t.end))").font(.head(20, .semibold))
                Text(notes.joined(separator: ", ")).font(.subheadline).foregroundStyle(Color.soft)
            }
            Spacer()
            Text(String(format: "%.1f mi", t.route.distance / 1609.344)).font(.head(20)).monospacedDigit()
            Image(systemName: "play.fill").foregroundStyle(Color.sky)
        }.padding(.vertical, 14).overlay(alignment: .bottom) { Rectangle().fill(Color.raised).frame(height: 1) }.contentShape(Rectangle())
    }
    private func load() async {
        guard let h = routes.home, !routes.tracker.isEmpty else { return }
        let a = Calendar.current.startOfDay(for: day), b = min(Date(), Calendar.current.date(byAdding: .day, value: 1, to: a) ?? a.addingTimeInterval(86400))
        busy = true; problem = nil; trips = []
        do {
            let v = try await h.visit(routes.tracker, from: a, to: b)
            guard !Task.isCancelled else { return }
            trips = Trips.split(v.fixes).map { Trip(visit: Visit(fixes: $0.fixes, log: v.log), route: $0) }.reversed()
        } catch { if Task.isCancelled || error is CancellationError { return }; problem = error.localizedDescription }
        busy = false
        #if DEBUG
        if Launch.value("-open") != nil { open = trips.last }
        #endif
    }
}

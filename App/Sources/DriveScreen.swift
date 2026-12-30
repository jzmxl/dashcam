import AVKit
import DashKit
import SwiftUI

struct DriveView: View {
    let spot: Spot
    @EnvironmentObject private var hub: Hub
    var body: some View { DriveScreen(spot: spot, hub: hub) }
}

private struct DriveScreen: View {
    let drive: Drive
    let begin: TimeInterval
    @EnvironmentObject private var saver: Saver
    @EnvironmentObject private var journal: Journal
    @EnvironmentObject private var routes: Routes
    @ObservedObject private var hub: Hub
    @StateObject private var p: DrivePlayer
    @StateObject private var strip = Strip()
    @StateObject private var floating = Floating()
    @StateObject private var studio = Studio()
    @State private var frames: Frames
    @Environment(\.verticalSizeClass) private var tall
    /// Seconds into the drive. Nil until the person touches a handle: then it follows the playhead.
    @State private var chosen: ClosedRange<Double>?
    @State private var grab: ClosedRange<Double>?
    @State private var window = 0.0
    @State private var both = false
    @State private var size: Cutter.Size?
    @State private var sizing: Task<Void, Never>?
    @State private var sent = false
    @State private var zoomed = false
    @State private var sheet: Sheet?
    @State private var still: UIImage?
    @State private var toast: String?
    @State private var lapse: Task<Void, Never>?
    @State private var stripWidth = 350.0
    @State private var replaying = false
    private enum Sheet: String, Identifiable { case mark, jump, plate; var id: String { rawValue } }
    private let span = 60.0

    init(spot: Spot, hub: Hub) {
        drive = spot.drive; begin = spot.at; self.hub = hub
        _p = StateObject(wrappedValue: DrivePlayer(spot.drive, hub: hub)); _frames = State(wrappedValue: Frames(hub))
    }
    private var cut: ClosedRange<Double> {
        if let c = chosen { return c }
        let a = max(0, min(p.position - 10, drive.length - 20)); return a...min(drive.length, a + 20)
    }
    private var sides: [Side] { both ? Side.allCases : [p.side] }

    var body: some View {
        page
            .background(Color.night).navigationTitle(Say.moment(drive.start)).navigationBarTitleDisplayMode(.inline)
            .toolbar(tall == .compact ? .hidden : .visible, for: .navigationBar).toolbar(.hidden, for: .tabBar)
            .toolbar { ToolbarItem(placement: .navigationBarTrailing) { more } }
            .sheet(item: $sheet, content: sheets)
            .fullScreenCover(isPresented: $replaying) { ReplayScreen(.drive(drive, at: p.position), hub: hub, saver: saver).shared(Engine.shared) }
            .overlay(alignment: .top) { if let t = toast { Text(t).font(.subheadline.weight(.semibold)).padding(.horizontal, 16).padding(.vertical, 10).background(Color.raised, in: Capsule()).padding(.top, 8) } }
            .task(id: routes.routes[drive.id]) { p.stops = await standing() }
            .onAppear(perform: open)
            .onDisappear { if replaying { return }; p.close(); strip.stop(); frames.stop(); lapse?.cancel() }
            .modifier(Follow(p: p, both: both, chosen: chosen, follow: follow, measure: measure, stop: strip.stop))
    }
    /// Kept apart so the compiler has less to chew on.
    private struct Follow: ViewModifier {
        @ObservedObject var p: DrivePlayer
        let both: Bool, chosen: ClosedRange<Double>?, follow: () -> Void, measure: () -> Void, stop: () -> Void
        func body(content: Content) -> some View {
            content
                .onChange(of: Int(p.position)) { _ in if chosen == nil { follow() } }
                .onChange(of: p.playing) { on in if on { stop() } else { follow(); measure() } }
                .onChange(of: p.side) { _ in follow(); measure() }
                .onChange(of: both) { _ in measure() }
                .onChange(of: chosen) { _ in measure() }
        }
    }
    @ViewBuilder private var page: some View {
        if tall == .compact { video.ignoresSafeArea() } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    video.aspectRatio(16 / 9, contentMode: .fit).padding(.horizontal, -20)
                    transport
                    if routes.route(drive) != nil { Button { p.pause(); replaying = true } label: { Label("Replay on the 3D map", systemImage: "car.rear") }.buttonStyle(Pill(wide: true)) }
                    working; whole; cutter; place
                }.padding(.horizontal, 20).padding(.bottom, 16)
            }.safeAreaInset(edge: .bottom) { saveBar }
        }
    }
    private func open() {
        p.seek(begin); if Launch.value("-still") == nil { p.play() }; follow(); measure()
        #if DEBUG
        if Launch.value("-save") != nil { saver.save(drive, cut, sides: Side.allCases) }
        if let d = Launch.value("-do") {
            Task {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                switch d {
                case "plate": readPlate()
                case "bright": p.bright = true
                case "skim": p.startSkim(frames)
                case "lapse": makeLapse()
                case "mark": sheet = .mark
                case "jump": sheet = .jump
                case "full": p.full = true
                case "rear": p.show(.rear)
                case "replay": p.pause(); replaying = true
                default: break
                }
            }
        }
        #endif
    }
    @ViewBuilder private func sheets(_ s: Sheet) -> some View {
        switch s {
        case .mark: MarkSheet(time: p.moment) { journal.add($0, $1); say("Bookmark added") }.presentationDetents([.medium])
        case .jump: JumpSheet(drive: drive, now: p.moment) { chosen = nil; p.seek($0); follow() }.presentationDetents([.medium])
        case .plate: PlateSheet(picture: still, time: p.moment)
        }
    }

    // MARK: Watching

    private var video: some View {
        ZStack {
            Color.black
            Zoomable(zoomed: $zoomed, tap: { p.toggle() }) {
                ZStack { Screen(player: p.player, floating: floating); if let i = p.skimming { Image(uiImage: i).resizable().scaledToFit() } }
            }
            if let e = p.problem { VStack(spacing: 12) { Text(e).multilineTextAlignment(.center); Button("Try again") { p.play() }.buttonStyle(Pill()) }.padding(20) }
            else if p.waiting, p.skimming == nil { ProgressView().controlSize(.large).tint(.white).allowsHitTesting(false) }
        }
        .overlay(alignment: .bottomTrailing) {
            if !zoomed, let other = drive.shots[drive.locate(p.position).index].file(p.side == .front ? .rear : .front) {
                Button { p.show(p.side == .front ? .rear : .front) } label: {
                    Picture(file: other).frame(width: 112, height: 63).clipShape(RoundedRectangle(cornerRadius: 8)).overlay { RoundedRectangle(cornerRadius: 8).stroke(.white, lineWidth: 2) }
                }.padding(12).accessibilityLabel("Switch to the \(p.side == .front ? "rear" : "front") camera")
            }
        }
        .accessibilityElement(children: .contain)
    }
    private var transport: some View {
        HStack(spacing: 6) {
            Text(Say.clock(p.moment)).font(.head(30)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
            Spacer(minLength: 4)
            Menu {
                Button("Half speed") { p.rate = 0.5 }; Button("Normal") { p.rate = 1 }; Button("Double speed") { p.rate = 2 }
            } label: { Text(p.rate == 0.5 ? "½×" : "\(Int(p.rate))×").font(.headline).foregroundStyle(Color.soft).frame(width: 40, height: 44) }.accessibilityLabel("Speed")
            Button { p.seek(p.position - 10) } label: { RoundIcon(name: "gobackward.10") }.accessibilityLabel("Back 10 seconds")
            Button { p.toggle() } label: { RoundIcon(name: p.playing || p.skimming != nil ? "pause.fill" : "play.fill", size: 52, fill: .white, ink: .night) }.accessibilityLabel(p.playing ? "Pause" : "Play")
            Button { p.seek(p.position + 10) } label: { RoundIcon(name: "goforward.10") }.accessibilityLabel("Forward 10 seconds")
        }
    }
    private var whole: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 16) {
                Text("Whole drive, \(Say.long(drive.length))").font(.subheadline).foregroundStyle(Color.soft).lineLimit(1).minimumScaleFactor(0.8)
                Spacer(minLength: 0)
                Button(p.skimming == nil ? "Skim" : "Stop") { if p.skimming == nil { chosen = nil; p.startSkim(frames) } else { p.stopSkim() } }.font(.subheadline.weight(.semibold)).frame(minHeight: 32).accessibilityHint("Runs through the drive quickly")
                if !drive.marks.isEmpty { Button("Next event") { jump() }.font(.subheadline.weight(.semibold)).foregroundStyle(Color.coral).frame(minHeight: 32) }
            }
            GeometryReader { g in
                Ribbon(drive: drive, position: p.position).contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0)
                        .onChanged { v in chosen = nil; p.seek(v.location.x / g.size.width * drive.length, exact: false) }
                        .onEnded { v in p.seek(v.location.x / g.size.width * drive.length) })
            }.frame(height: 36)
            .accessibilityElement().accessibilityLabel("Position in the drive").accessibilityValue(Say.clock(p.moment))
            .accessibilityAdjustableAction { p.seek(p.position + ($0 == .increment ? 30 : -30)) }
        }
    }
    private func jump() {
        let t = drive.marks.map { $0.start.timeIntervalSince(drive.start) }.sorted()
        if let n = t.first(where: { $0 - 5 > p.position + 1 }) ?? t.first { chosen = nil; p.seek(n - 5); p.play() }
    }

    // MARK: Extras

    private var more: some View {
        Menu {
            Button { p.pause(); sheet = .mark } label: { Label("Bookmark this moment", systemImage: "bookmark") }
            Button { sheet = .jump } label: { Label("Jump to a time", systemImage: "clock") }
            Button { readPlate() } label: { Label("Read number plate", systemImage: "text.viewfinder") }
            Divider()
            Toggle(isOn: $p.bright) { Label("Brighten", systemImage: "sun.max") }
            Toggle(isOn: $p.skipStops) { Label("Skip while stopped", systemImage: "forward.end") }
            if hub.previews == true { Toggle(isOn: $p.full) { Label("Watch in 4K", systemImage: "4k.tv") } }
            if floating.possible { Button { floating.start() } label: { Label("Picture in picture", systemImage: "pip.enter") } }
            Divider()
            Button { makeLapse() } label: { Label("Make a time-lapse", systemImage: "timelapse") }
        } label: { Image(systemName: "ellipsis.circle").font(.title3) }.accessibilityLabel("More")
    }
    private func say(_ t: String) {
        withAnimation { toast = t }
        Task { try? await Task.sleep(nanoseconds: 2_500_000_000); withAnimation { if toast == t { toast = nil } } }
    }
    private func readPlate() {
        p.pause(); say("Getting the full picture")
        Task {
            still = await frames.image(drive, p.side, p.position, width: 3840, full: true, exact: true)
            if still == nil { say("Couldn't get that picture") } else { toast = nil; sheet = .plate }
        }
    }
    private func makeLapse() {
        guard studio.step == nil else { return }
        p.pause()
        let side = p.side
        lapse = Task {
            do {
                let r = try await studio.timeLapse(drive, side: side, frames: frames)
                let from = SaveJob(title: "", side: side, recorded: drive.start, seconds: r.seconds, pieces: drive.shots[0].file(side).map { [.init(file: $0, from: 0, to: 1)] } ?? [])
                try saver.adopt(r.url, title: "Time-lapse", from: from, side: side, recorded: drive.start, seconds: r.seconds)
                say("Time-lapse added to Saved")
            } catch { if !(error is CancellationError) { studio.problem = error.localizedDescription } }
        }
    }
    @ViewBuilder private var working: some View {
        if let s = studio.step {
            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 6) { Text("Time-lapse: \(s.lowercased())").font(.subheadline); ProgressView(value: studio.progress).tint(.sky) }
                Button("Stop") { lapse?.cancel() }.buttonStyle(Pill(height: 40))
            }.padding(14).background(Color.panel, in: RoundedRectangle(cornerRadius: 14))
        } else if let e = studio.problem { Text(e).font(.subheadline).foregroundStyle(Color.coral) }
    }
    @ViewBuilder private var place: some View {
        if let r = routes.route(drive) {
            SpeedGraph(drive: drive, route: r, position: p.position).padding(.top, 8)
            RouteMap(routes: [(drive.id, r)], here: r.at(p.moment), marks: r.hardBraking.compactMap(r.at)).frame(height: 220).clipShape(RoundedRectangle(cornerRadius: 16)).accessibilityLabel("Map of this drive")
            if !r.hardBraking.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Hard braking").font(.head(20))
                    ForEach(r.hardBraking, id: \.self) { t in line("play.fill", Say.clock(t)) { p.seek(t.timeIntervalSince(drive.start) - 4); p.play() } }
                }
            }
        }
        let m = journal.bookmarks(in: drive)
        if !m.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text("Bookmarks").font(.head(20))
                ForEach(m.reversed()) { b in line("bookmark.fill", b.note.isEmpty ? Say.clock(b.time) : "\(Say.clock(b.time)), \(b.note)") { p.seek(b.time.timeIntervalSince(drive.start)) } }
            }
        }
    }
    private func line(_ icon: String, _ t: String, _ act: @escaping () -> Void) -> some View {
        Button { chosen = nil; act() } label: { HStack(spacing: 12) { Image(systemName: icon); Text(t).multilineTextAlignment(.leading).foregroundStyle(.white); Spacer() }.frame(minHeight: 44).contentShape(Rectangle()) }
    }
    /// From the route when there is one. Without it, minutes whose little pictures hardly change.
    private func standing() async -> [DateInterval] {
        if let r = routes.route(drive) { return r.stops }
        var out: [DateInterval] = [], last: [UInt8]?
        for s in drive.shots {
            guard !Task.isCancelled, let i = await Pictures.shared.get(s.main, hub.camera)?.cgImage else { last = nil; continue }
            let g = Detective.grey(i)
            if let l = last, Motion.difference(l, g) < 0.012 {
                let from = s.start.addingTimeInterval(-drive.clipLength)
                if let p = out.last, p.end >= from { out[out.count - 1] = DateInterval(start: p.start, end: s.start) } else { out.append(DateInterval(start: from, end: s.start)) }
            }
            last = g
        }
        return out
    }

    // MARK: Cutting

    private func follow() {
        let c = cut
        if c.lowerBound < window + 2 || c.upperBound > window + span - 2 || window > drive.length { window = max(0, min((c.lowerBound + c.upperBound - span) / 2, drive.length - span)) }
        if !p.playing, p.skimming == nil { strip.load(drive, side: p.side, times: (0..<7).map { window + (Double($0) + 0.5) * span / 7 }, from: frames) }
    }
    private func measure() {
        sizing?.cancel()
        sizing = Task {
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled else { return }
            var parts: [Cutter.Part] = []
            for s in sides {
                for q in Saver.pieces(drive, cut, s) {
                    guard let r = try? await hub.reader(q.file), let m = try? await r.index() else { return }
                    parts.append(.init(reader: r, movie: m, from: q.from, to: min(q.to, m.duration)))
                }
            }
            let z = await Cutter.measure(parts)
            if !Task.isCancelled { size = z }
        }
    }
    private func pull(_ low: Double, _ high: Double) -> some Gesture {
        // low and high say how much each end moves: a handle moves one, the middle moves both.
        DragGesture(minimumDistance: 1)
            .onChanged { v in
                if grab == nil { grab = cut; p.pause() }
                guard let g = grab else { return }
                let d = v.translation.width / stripWidth * span
                var a = g.lowerBound + d * low, b = g.upperBound + d * high
                if low == 1, high == 1 { let s = g.upperBound - g.lowerBound; a = max(0, min(a, drive.length - s)); b = a + s }
                else if low == 1 { a = max(0, max(window, min(a, b - 2))) } else { b = min(drive.length, min(window + span, max(b, a + 2))) }
                chosen = a...b
                p.seek(high == 1 && low == 0 ? b : a, exact: false)
            }
            .onEnded { _ in grab = nil; if let c = chosen { p.seek(high == 1 && low == 0 ? c.upperBound - 0.1 : c.lowerBound) }; follow() }
    }
    private var cutter: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Drag the ends to choose what to save").font(.subheadline).foregroundStyle(Color.soft)
                Spacer()
                if chosen != nil { Button("Reset") { chosen = nil; follow() }.font(.subheadline.weight(.semibold)).frame(minHeight: 32) }
            }
            GeometryReader { g in film(g.size).onAppear { stripWidth = g.size.width }.onChange(of: g.size.width) { stripWidth = $0 } }.frame(height: 78)
            HStack(spacing: 8) { choice("Front"); choice("Rear"); choice("Both") }
        }
    }
    private func choice(_ n: String) -> some View {
        let on = n == "Both" ? both : !both && (p.side == .front) == (n == "Front")
        return Button(n) { both = n == "Both"; if !both { p.show(n == "Front" ? .front : .rear) } }
            .buttonStyle(Pill(fill: on ? .white : .raised, ink: on ? .night : .white, height: 44, wide: true)).accessibilityAddTraits(on ? .isSelected : [])
    }
    private func film(_ s: CGSize) -> some View {
        let k = s.width / span, a = (cut.lowerBound - window) * k, b = (cut.upperBound - window) * k, x = (p.position - window) * k
        return ZStack(alignment: .leading) {
            HStack(spacing: 2) { ForEach(0..<7, id: \.self) { i in cell(i) } }.clipShape(RoundedRectangle(cornerRadius: 6)).padding(.vertical, 5)
            Rectangle().fill(Color.night.opacity(0.7)).frame(width: max(0, a)).padding(.vertical, 5)
            Rectangle().fill(Color.night.opacity(0.7)).frame(width: max(0, s.width - b)).padding(.vertical, 5).offset(x: b)
            Color.clear.contentShape(Rectangle()).frame(width: max(0, b - a)).overlay { Rectangle().stroke(Color.sky, lineWidth: 4).padding(.vertical, 5) }.offset(x: a).gesture(pull(1, 1))
            if x >= 0, x <= s.width { Rectangle().fill(.white).frame(width: 2).offset(x: x).allowsHitTesting(false) }
            handle(s.height, "Start", cut.lowerBound) { nudge($0, 0) }.offset(x: a - 22).gesture(pull(1, 0))
            handle(s.height, "End", cut.upperBound) { nudge(0, $0) }.offset(x: b - 22).gesture(pull(0, 1))
        }
    }
    @ViewBuilder private func cell(_ i: Int) -> some View {
        if let f = strip.frames[i] { Color.clear.overlay { Image(uiImage: f).resizable().scaledToFill() }.clipped() }
        else { Picture(file: drive.shots[drive.locate(window + (Double(i) + 0.5) * span / 7).index].file(p.side)) }
    }
    private func nudge(_ a: Double, _ b: Double) { let c = cut, x = max(0, c.lowerBound + a), y = min(drive.length, c.upperBound + b); if y - x >= 2 { chosen = x...y } }
    private func handle(_ h: CGFloat, _ name: String, _ at: Double, _ move: @escaping (Double) -> Void) -> some View {
        RoundedRectangle(cornerRadius: 5).fill(Color.sky).frame(width: 14, height: h).overlay { Capsule().fill(Color.ink).frame(width: 2.5, height: 20) }.frame(width: 44, height: h).contentShape(Rectangle())
            .accessibilityElement().accessibilityLabel(name).accessibilityValue(Say.clock(drive.start.addingTimeInterval(at))).accessibilityAdjustableAction { move($0 == .increment ? 1 : -1) }
    }
    private var saveBar: some View {
        VStack(spacing: 10) {
            HStack {
                Text(Say.long(cut.upperBound - cut.lowerBound) + (size.map { ", " + Say.size($0.total) } ?? ""))
                Spacer()
                if let z = size { Text(z.toFetch < 1_000_000 ? "ready to save now" : "about \(Say.long(Double(z.toFetch) / hub.planningSpeed)) to save").foregroundStyle(Color.soft) }
            }.font(.subheadline)
            Button {
                saver.save(drive, cut, sides: sides); sent = true
                Task { try? await Task.sleep(nanoseconds: 1_800_000_000); sent = false }
            } label: { Label(sent ? "Added to Saved" : "Save this part", systemImage: sent ? "checkmark" : "arrow.down") }
                .buttonStyle(Pill(fill: .sky, ink: .ink, height: 54, wide: true)).disabled(sent)
        }.padding(.horizontal, 20).padding(.vertical, 10).background(Color.night)
    }
}

struct MarkSheet: View {
    let time: Date
    let add: (Date, String) -> Void
    @State private var note = ""
    @FocusState private var on: Bool
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Bookmark \(Say.clock(time))").font(.head(24))
            TextField("Note (optional)", text: $note, axis: .vertical).lineLimit(2...5).padding(14).background(Color.panel, in: RoundedRectangle(cornerRadius: 12)).focused($on)
            Button("Add bookmark") { add(time, note.trimmingCharacters(in: .whitespacesAndNewlines)); dismiss() }.buttonStyle(Pill(fill: .sky, ink: .ink, height: 52, wide: true))
            Spacer()
        }.padding(20).padding(.top, 10).background(Color.night).onAppear { on = true }
    }
}
struct JumpSheet: View {
    let drive: Drive
    let go: (TimeInterval) -> Void
    @State private var time: Date
    @Environment(\.dismiss) private var dismiss
    init(drive: Drive, now: Date, go: @escaping (TimeInterval) -> Void) { self.drive = drive; self.go = go; _time = State(wrappedValue: now) }
    var body: some View {
        VStack(spacing: 16) {
            Text("Jump to a time").font(.head(24))
            DatePicker("Time", selection: $time, in: drive.start...drive.end, displayedComponents: .hourAndMinute).datePickerStyle(.wheel).labelsHidden()
            Button("Go") { go(time.timeIntervalSince(drive.start)); dismiss() }.buttonStyle(Pill(fill: .sky, ink: .ink, height: 52, wide: true))
        }.padding(20).frame(maxHeight: .infinity).background(Color.night)
    }
}

import AVKit
import DashKit
import SwiftUI

struct DrivesView: View {
    @Binding var camera: Bool
    @Binding var tab: Int
    @EnvironmentObject private var hub: Hub
    @EnvironmentObject private var saver: Saver
    @State private var path: [Drive] = []

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    Header(title: "Drives", camera: $camera)
                    ConnectCard()
                    if let p = hub.problem, hub.link == .ready { Banner(icon: "exclamationmark.circle", text: p) }
                    if let d = hub.library.drives.first { NavigationLink(value: d) { hero(d) }.buttonStyle(.plain) }
                    ForEach(hub.library.drives.dropFirst()) { d in NavigationLink(value: d) { row(d) }.buttonStyle(.plain) }
                    if hub.library.drives.isEmpty, hub.link == .ready {
                        if hub.loading { ProgressView("Reading the card").frame(maxWidth: .infinity).padding(40) }
                        else { Text("No drives on the card yet.").foregroundStyle(Color.soft).frame(maxWidth: .infinity).padding(40) }
                    }
                }.padding(.horizontal, 20).padding(.bottom, 24)
            }
            .refreshable { await hub.refresh() }
            .background(Color.night).toolbar(.hidden, for: .navigationBar)
            .safeAreaInset(edge: .bottom) { if let j = saver.running.first { SavingBar(job: j) { tab = 3 } } }
            .navigationDestination(for: Drive.self) { DriveView(drive: $0) }
        }
        #if DEBUG
        .task {
            guard Launch.value("-screen") == "drive" else { return }
            while hub.library.drives.count < 3 || hub.link != .ready { try? await Task.sleep(nanoseconds: 200_000_000) }
            path = [hub.library.drives[1]]
        }
        #endif
    }

    private func hero(_ d: Drive) -> some View {
        Picture(file: d.shots[d.shots.count / 2].main).frame(height: 210)
            .overlay(alignment: .bottom) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(Say.day(d.start)).font(.head(24))
                        Text("\(Say.time(d.start)) to \(Say.time(d.end)), \(Say.long(d.length))").font(.subheadline)
                    }
                    Spacer()
                    RoundIcon(name: "play.fill", size: 54, fill: .white, ink: .night)
                }.padding(16).background(Color.night.opacity(0.72))
            }
            .clipShape(RoundedRectangle(cornerRadius: 18)).contentShape(Rectangle())
    }
    private func row(_ d: Drive) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .firstTextBaseline) { Text(Say.moment(d.start)).font(.head(20, .semibold)); Spacer(); Text(Say.long(d.length)).font(.subheadline).foregroundStyle(Color.soft) }
            Ribbon(drive: d).frame(height: 24)
            Text(note(d)).font(.subheadline).foregroundStyle(Color.soft)
        }
        .padding(.top, 4).padding(.bottom, 12).overlay(alignment: .bottom) { Rectangle().fill(Color.raised).frame(height: 1) }.contentShape(Rectangle())
    }
    private func note(_ d: Drive) -> String {
        let e = d.marks.count, saved = saver.jobs.filter { $0.isDone && $0.recorded >= d.start && $0.recorded < d.end }.count
        return [e == 0 ? "No events" : e == 1 ? "1 event" : "\(e) events", saved == 0 ? nil : "\(saved) saved"].compactMap { $0 }.joined(separator: ", ")
    }
}

struct SavingBar: View {
    let job: SaveJob, open: () -> Void
    @EnvironmentObject private var hub: Hub
    @EnvironmentObject private var saver: Saver
    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(saver.running.count == 1 ? "Saving 1 clip" : "Saving \(saver.running.count) clips").font(.headline)
                Text(saver.bytesLeft > 0 ? "\(Say.long(Double(saver.bytesLeft) / hub.planningSpeed)) left" : "Getting ready").font(.subheadline).foregroundStyle(Color.soft)
            }
            Spacer()
            Button("See transfers", action: open).buttonStyle(Pill(fill: .sky, ink: .ink, height: 44))
        }.padding(.horizontal, 20).padding(.vertical, 10).background(Color.panel)
    }
}

/// A drive as one line, with its events.
struct Ribbon: View {
    let drive: Drive
    var position: TimeInterval?
    @EnvironmentObject private var saver: Saver
    var body: some View {
        GeometryReader { g in
            let w = g.size.width, k = w / max(1, drive.length)
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 3).fill(Color.raised).frame(height: g.size.height * 0.58)
                if let p = position { RoundedRectangle(cornerRadius: 3).fill(Color.deepSky).frame(width: max(0, min(w, p * k)), height: g.size.height * 0.58) }
                ForEach(saver.jobs.filter { $0.isDone && $0.recorded >= drive.start.addingTimeInterval(-1) && $0.recorded < drive.end }) { j in
                    Rectangle().fill(Color.sky).frame(width: max(3, j.seconds * k), height: g.size.height * 0.58).offset(x: min(w - 3, max(0, j.recorded.timeIntervalSince(drive.start)) * k))
                }
                ForEach(drive.marks) { m in RoundedRectangle(cornerRadius: 2).fill(Color.coral).frame(width: 5).offset(x: min(w - 5, m.start.timeIntervalSince(drive.start) * k)) }
                if let p = position { RoundedRectangle(cornerRadius: 1).fill(.white).frame(width: 3).offset(x: min(w - 3, p * k)) }
            }
        }.accessibilityHidden(true)
    }
}

struct DriveView: View {
    let drive: Drive
    @EnvironmentObject private var hub: Hub
    var body: some View { DriveScreen(drive: drive, hub: hub) }
}

private struct DriveScreen: View {
    let drive: Drive
    @EnvironmentObject private var saver: Saver
    @ObservedObject private var hub: Hub
    @StateObject private var p: DrivePlayer
    @StateObject private var strip = Strip()
    @Environment(\.verticalSizeClass) private var tall
    /// Seconds into the drive. Nil until the person touches a handle: then it follows the playhead.
    @State private var chosen: ClosedRange<Double>?
    @State private var grab: ClosedRange<Double>?
    @State private var window = 0.0
    @State private var both = false
    @State private var size: Cutter.Size?
    @State private var sizing: Task<Void, Never>?
    @State private var wasPlaying = false
    @State private var sent = false
    private let span = 60.0

    init(drive: Drive, hub: Hub) { self.drive = drive; self.hub = hub; _p = StateObject(wrappedValue: DrivePlayer(drive, hub: hub)) }
    private var cut: ClosedRange<Double> {
        if let c = chosen { return c }
        let a = max(0, min(p.position - 10, drive.length - 20)); return a...min(drive.length, a + 20)
    }
    private var sides: [Side] { both ? Side.allCases : [p.side] }

    var body: some View {
        Group {
            if tall == .compact { video.ignoresSafeArea() } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) { video.aspectRatio(16 / 9, contentMode: .fit).padding(.horizontal, -20); transport; whole; cutter }.padding(.horizontal, 20).padding(.bottom, 16)
                }.safeAreaInset(edge: .bottom) { saveBar }
            }
        }
        .background(Color.night).navigationTitle(Say.moment(drive.start)).navigationBarTitleDisplayMode(.inline)
        .toolbar(tall == .compact ? .hidden : .visible, for: .navigationBar).toolbar(.hidden, for: .tabBar)
        .onAppear { let at = Launch.value("-at").flatMap { Double($0) } ?? 0; p.seek(at); if Launch.value("-still") == nil { p.play() }; follow(); measure()
            #if DEBUG
            if Launch.value("-save") != nil { saver.save(drive, cut, sides: Side.allCases) }
            #endif
        }
        .onDisappear { p.close(); strip.stop() }
        .onChange(of: Int(p.position)) { _ in if chosen == nil { follow() } }
        .onChange(of: p.playing) { on in on ? strip.stop() : follow(); if !on { measure() } }
        .onChange(of: p.side) { _ in follow(); measure() }
        .onChange(of: both) { _ in measure() }
        .onChange(of: chosen) { _ in measure() }
    }

    private var video: some View {
        ZStack {
            Color.black
            Screen(player: p.player)
            if let e = p.problem { VStack(spacing: 12) { Text(e).multilineTextAlignment(.center); Button("Try again") { p.play() }.buttonStyle(Pill()) }.padding(20) }
            else if p.waiting { ProgressView().controlSize(.large).tint(.white) }
        }
        .contentShape(Rectangle()).onTapGesture { p.toggle() }
        .overlay(alignment: .bottomTrailing) {
            if let other = drive.shots[drive.locate(p.position).index].file(p.side == .front ? .rear : .front) {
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
            Menu { ForEach([0.5, 1, 2] as [Float], id: \.self) { r in Button(r == 0.5 ? "Half speed" : r == 1 ? "Normal" : "Double speed") { p.rate = r } } } label: { Text(p.rate == 0.5 ? "½×" : "\(Int(p.rate))×").font(.headline).foregroundStyle(Color.soft).frame(width: 40, height: 44) }.accessibilityLabel("Speed")
            Button { p.seek(p.position - 10) } label: { RoundIcon(name: "gobackward.10") }.accessibilityLabel("Back 10 seconds")
            Button { p.toggle() } label: { RoundIcon(name: p.playing ? "pause.fill" : "play.fill", size: 52, fill: .white, ink: .night) }.accessibilityLabel(p.playing ? "Pause" : "Play")
            Button { p.seek(p.position + 10) } label: { RoundIcon(name: "goforward.10") }.accessibilityLabel("Forward 10 seconds")
        }
    }
    private var whole: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Whole drive, \(Say.long(drive.length))").font(.subheadline).foregroundStyle(Color.soft)
                Spacer()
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

    // MARK: Cutting

    private func follow() {
        let c = cut
        if c.lowerBound < window + 2 || c.upperBound > window + span - 2 || window > drive.length { window = max(0, min((c.lowerBound + c.upperBound - span) / 2, drive.length - span)) }
        if !p.playing { strip.load(drive, side: p.side, times: (0..<7).map { window + (Double($0) + 0.5) * span / 7 }, hub: hub) }
    }
    private func measure() {
        sizing?.cancel()
        sizing = Task {
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled else { return }
            var parts: [Cutter.Part] = []
            for s in sides { for q in Saver.pieces(drive, cut, s) {
                guard let r = try? await hub.reader(q.file), let m = try? await r.index() else { return }
                parts.append(.init(reader: r, movie: m, from: q.from, to: min(q.to, m.duration)))
            } }
            let z = await Cutter.measure(parts)
            if !Task.isCancelled { size = z }
        }
    }
    private func pull(_ low: Double, _ high: Double) -> some Gesture {
        // low and high say how much each end moves: a handle moves one, the middle moves both.
        DragGesture(minimumDistance: 1)
            .onChanged { v in
                if grab == nil { grab = cut; wasPlaying = p.playing; p.pause() }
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
    @State private var stripWidth = 350.0
    private var cutter: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Drag the ends to choose what to save").font(.subheadline).foregroundStyle(Color.soft)
                Spacer()
                if chosen != nil { Button("Reset") { chosen = nil; follow() }.font(.subheadline.weight(.semibold)).frame(minHeight: 32) }
            }
            GeometryReader { g in
                let k = g.size.width / span, a = (cut.lowerBound - window) * k, b = (cut.upperBound - window) * k, h = g.size.height
                ZStack(alignment: .leading) {
                    HStack(spacing: 2) {
                        ForEach(0..<7, id: \.self) { i in
                            let t = window + (Double(i) + 0.5) * span / 7
                            Group { if let f = strip.frames[i] { Color.clear.overlay { Image(uiImage: f).resizable().scaledToFill() }.clipped() } else { Picture(file: drive.shots[drive.locate(t).index].file(p.side)) } }
                        }
                    }.clipShape(RoundedRectangle(cornerRadius: 6)).padding(.vertical, 5)
                    Rectangle().fill(Color.night.opacity(0.7)).frame(width: max(0, a)).padding(.vertical, 5)
                    Rectangle().fill(Color.night.opacity(0.7)).frame(width: max(0, g.size.width - b)).padding(.vertical, 5).offset(x: b)
                    Color.clear.contentShape(Rectangle()).frame(width: max(0, b - a)).overlay { Rectangle().stroke(Color.sky, lineWidth: 4).padding(.vertical, 5) }.offset(x: a).gesture(pull(1, 1))
                    let x = (p.position - window) * k
                    if x >= 0, x <= g.size.width { Rectangle().fill(.white).frame(width: 2).offset(x: x).allowsHitTesting(false) }
                    handle(h).offset(x: a - 22).gesture(pull(1, 0)).accessibilityLabel("Start").accessibilityValue(Say.clock(drive.start.addingTimeInterval(cut.lowerBound))).accessibilityAdjustableAction { nudge($0 == .increment ? 1 : -1, 0) }
                    handle(h).offset(x: b - 22).gesture(pull(0, 1)).accessibilityLabel("End").accessibilityValue(Say.clock(drive.start.addingTimeInterval(cut.upperBound))).accessibilityAdjustableAction { nudge(0, $0 == .increment ? 1 : -1) }
                }.onAppear { stripWidth = g.size.width }.onChange(of: g.size.width) { stripWidth = $0 }
            }.frame(height: 78)
            HStack(spacing: 8) {
                ForEach(["Front", "Rear", "Both"], id: \.self) { n in
                    let on = n == "Both" ? both : !both && (p.side == .front) == (n == "Front")
                    Button(n) { both = n == "Both"; if !both { p.show(n == "Front" ? .front : .rear) } }.buttonStyle(Pill(fill: on ? .white : .raised, ink: on ? .night : .white, height: 44, wide: true)).accessibilityAddTraits(on ? .isSelected : [])
                }
            }
        }
    }
    private func nudge(_ a: Double, _ b: Double) { let c = cut, x = max(0, c.lowerBound + a), y = min(drive.length, c.upperBound + b); if y - x >= 2 { chosen = x...y } }
    private func handle(_ h: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: 5).fill(Color.sky).frame(width: 14, height: h).overlay { Capsule().fill(Color.ink).frame(width: 2.5, height: 20) }.frame(width: 44, height: h).contentShape(Rectangle())
    }
    private var saveBar: some View {
        VStack(spacing: 10) {
            HStack {
                Text("\(Say.long(cut.upperBound - cut.lowerBound))\(size.map { ", " + Say.size($0.total) } ?? "")")
                Spacer()
                if let z = size { Text(z.toFetch < 1_000_000 ? "ready to save now" : "about \(Say.long(Double(z.toFetch) / hub.planningSpeed)) to save").foregroundStyle(Color.soft) }
            }.font(.subheadline)
            Button { saver.save(drive, cut, sides: sides); sent = true; Task { try? await Task.sleep(nanoseconds: 1_800_000_000); sent = false } } label: { Label(sent ? "Added to Saved" : "Save this part", systemImage: sent ? "checkmark" : "arrow.down") }
                .buttonStyle(Pill(fill: .sky, ink: .ink, height: 54, wide: true)).disabled(sent)
        }.padding(.horizontal, 20).padding(.vertical, 10).background(Color.night)
    }
}

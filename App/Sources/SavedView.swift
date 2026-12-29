import AVKit
import DashKit
import SwiftUI

struct SavedView: View {
    @EnvironmentObject private var hub: Hub
    @EnvironmentObject private var saver: Saver
    @EnvironmentObject private var backup: Backup
    @State private var sheet: Sheet?
    @State private var removing: SaveJob?
    @State private var picking = false
    @State private var picked: Set<UUID> = []
    private enum Sheet: Identifiable {
        case watch(URL), edit([SaveJob]), evidence([SaveJob])
        var id: String { switch self { case .watch(let u): return u.path; case .edit(let j): return "edit\(j.map(\.id))"; case .evidence(let j): return "pack\(j.map(\.id))" } }
    }
    private var chosen: [SaveJob] { saver.kept.filter { picked.contains($0.id) } }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline) {
                    Text(saver.running.isEmpty ? "Saved" : "Transfers").font(.head(36)).accessibilityAddTraits(.isHeader)
                    Spacer()
                    if saver.kept.count > 1 { Button(picking ? "Cancel" : "Select") { picking.toggle(); picked = [] }.frame(minHeight: 44) }
                }.padding(.top, 12)
                if saver.running.contains(where: { $0.state == .saving }) || saver.paused { meter }
                ForEach(saver.active) { going($0) }
                if let n = backup.now { HStack(spacing: 12) { ProgressView(); Text("Backing up \(n)").foregroundStyle(Color.soft) } }
                else if let p = backup.problem { Banner(icon: "externaldrive.badge.exclamationmark", text: "NAS backup: \(p)") }
                let done = saver.jobs.filter(\.isDone)
                if !done.isEmpty, !saver.active.isEmpty { Text("Saved").font(.head(24)).padding(.top, 14) }
                ForEach(done) { finished($0) }
                if saver.jobs.isEmpty { Text("Clips you save appear here and in the Files app, and play without the camera.").foregroundStyle(Color.soft).multilineTextAlignment(.center).frame(maxWidth: .infinity).padding(40) }
            }.padding(.horizontal, 20).padding(.bottom, 24)
        }.background(Color.night)
        .safeAreaInset(edge: .bottom) { if picking { bar } }
        .fullScreenCover(item: $sheet) { s in
            switch s {
            case .watch(let u): Watch(url: u)
            case .edit(let j): EditScreen(jobs: j).shared(Engine.shared)
            case .evidence(let j): EvidenceScreen(jobs: j).shared(Engine.shared)
            }
        }
        .confirmationDialog("Delete this saved clip?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), titleVisibility: .visible) {
            Button("Delete from this app", role: .destructive) { if let j = removing { withAnimation { saver.remove(j) } }; removing = nil }
        } message: { Text("The recording on the camera and any copy in Photos or on your NAS stay.") }
        #if DEBUG
        .task {
            let want = Launch.value("-screen") ?? ""
            guard ["edit", "evidence", "join"].contains(want) else { return }
            while saver.kept.isEmpty { try? await Task.sleep(nanoseconds: 200_000_000) }
            let front = saver.kept.filter { $0.side == .front && $0.edited != true }
            if want == "join" { sheet = .edit(Array(front.prefix(2))) } else if let f = front.first(where: { saver.partner(of: $0) != nil }) ?? front.first { sheet = want == "edit" ? .edit([f]) : .evidence([f]) }
        }
        #endif
    }

    private var bar: some View {
        HStack(spacing: 10) {
            Button("Join") { sheet = .edit(chosen); picking = false }.buttonStyle(Pill(wide: true)).disabled(picked.count < 2 || Set(chosen.map(\.side)).count > 1)
            Button("Evidence") { sheet = .evidence(chosen); picking = false }.buttonStyle(Pill(wide: true)).disabled(picked.isEmpty)
            ShareLink(items: chosen.compactMap(\.url)) { Text("Share") }.buttonStyle(Pill(fill: .sky, ink: .ink, wide: true)).disabled(picked.isEmpty)
        }.padding(.horizontal, 20).padding(.vertical, 10).background(Color.panel)
    }
    private var meter: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(String(format: "%.1f", (saver.history.last ?? 0) / 1e6)).font(.head(80, .semibold)).foregroundStyle(Color.sky).monospacedDigit()
                Text("MB/s").font(.title3.weight(.medium)); Spacer()
                Button(saver.paused ? "Resume" : "Pause") { saver.paused.toggle() }.buttonStyle(Pill())
            }.accessibilityElement(children: .contain)
            Graph(values: saver.history).frame(height: 70).accessibilityHidden(true)
            Text(left)
        }
    }
    private var left: String {
        if saver.paused { return "Paused" }
        guard saver.bytesLeft > 0 else { return "Getting ready" }
        return "\(saver.running.count == 1 ? "1 clip" : "\(saver.running.count) clips") left, about \(Say.long(Double(saver.bytesLeft) / hub.planningSpeed))"
    }
    private func going(_ j: SaveJob) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .firstTextBaseline) {
                Text("\(j.title), \(Say.time(j.recorded))").font(.head(18, .semibold)); Spacer()
                if j.total > 0 { Text(Say.size(j.total)).font(.subheadline).foregroundStyle(Color.soft) }
                Menu {
                    if j.isFailed { Button("Try again") { saver.retry(j) } }
                    Button("Remove", role: .destructive) { withAnimation { saver.remove(j) } }
                } label: { Image(systemName: "ellipsis").foregroundStyle(Color.soft).frame(width: 44, height: 32) }.accessibilityLabel("Options")
            }
            if j.state == .saving { ProgressView(value: j.part).tint(.sky) }
            Text(line(j)).font(.subheadline).foregroundStyle(j.isFailed ? Color.coral : .soft)
        }.padding(14).background(Color.panel, in: RoundedRectangle(cornerRadius: 16))
    }
    private func side(_ j: SaveJob) -> String { j.side == .front ? "Front" : "Rear" }
    private func line(_ j: SaveJob) -> String {
        let s = j.seconds > 0 ? "\(side(j)), \(Say.long(j.seconds))" : side(j)
        switch j.state {
        case .queued: return "\(s). Next"
        case .saving: return j.total == 0 ? "\(s). Opening" : "\(s). \(Say.long(Double(max(0, j.total - j.got)) / hub.planningSpeed)) left"
        case .waiting(let w), .failed(let w): return w
        case .done: return s
        }
    }
    private func about(_ j: SaveJob) -> String {
        var p = [j.edited == true ? j.title : side(j), Say.long(j.seconds), Say.size(j.total)]
        if j.cleared == true { p.append("on your NAS") } else if j.backedUp != nil { p.append("backed up") }
        return p.joined(separator: ", ")
    }
    private func tap(_ j: SaveJob) {
        if picking { if j.cleared != true { if picked.contains(j.id) { picked.remove(j.id) } else { picked.insert(j.id) } } }
        else if let u = j.url, j.cleared != true { sheet = .watch(u) }
    }
    private func finished(_ j: SaveJob) -> some View {
        HStack(spacing: 14) {
            Button { tap(j) } label: {
                HStack(spacing: 14) {
                    if picking { Image(systemName: picked.contains(j.id) ? "checkmark.circle.fill" : "circle").font(.title3).foregroundStyle(j.cleared == true ? Color.raised : .sky) }
                    Picture(file: j.pieces.first?.file).frame(width: 108, height: 62).clipShape(RoundedRectangle(cornerRadius: 10)).overlay { if j.cleared != true { Image(systemName: "play.fill") } }
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) { Text(Say.moment(j.recorded)).font(.head(18, .semibold)); if j.locked == true { Image(systemName: "lock.fill").font(.caption).foregroundStyle(Color.sky).accessibilityLabel("Locked") } }
                        Text(about(j)).font(.subheadline).foregroundStyle(Color.soft)
                    }
                    Spacer(minLength: 0)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain)
            if !picking { options(j) }
        }
    }
    private func options(_ j: SaveJob) -> some View {
        Menu {
            if let u = j.url, j.cleared != true {
                ShareLink(item: u) { Label("Share", systemImage: "square.and.arrow.up") }
                Button { sheet = .edit([j]) } label: { Label("Edit and share", systemImage: "wand.and.stars") }
                Button { sheet = .evidence([j]) } label: { Label("Evidence pack", systemImage: "doc.zipper") }
                Divider()
                Button { saver.lock(j, j.locked != true) } label: { Label(j.locked == true ? "Unlock" : "Lock so it's never cleared", systemImage: j.locked == true ? "lock.open" : "lock") }
            }
            if j.locked != true { Button(role: .destructive) { removing = j } label: { Label("Delete", systemImage: "trash") } }
        } label: { Image(systemName: "ellipsis").foregroundStyle(Color.soft).frame(width: 44, height: 56).contentShape(Rectangle()) }.accessibilityLabel("Options")
    }
}

/// Apple's own player, which brings AirPlay, picture in picture and pinch to zoom.
struct Watch: View {
    let url: URL
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        Player(url: url).ignoresSafeArea()
            .overlay(alignment: .topTrailing) { Button { dismiss() } label: { RoundIcon(name: "xmark", size: 44) }.padding().accessibilityLabel("Close") }
    }
    private struct Player: UIViewControllerRepresentable {
        let url: URL
        func makeUIViewController(context: Context) -> AVPlayerViewController {
            try? AVAudioSession.sharedInstance().setCategory(.playback)
            let c = AVPlayerViewController(); c.player = AVPlayer(url: url); c.allowsPictureInPicturePlayback = true; c.canStartPictureInPictureAutomaticallyFromInline = true; c.player?.play(); return c
        }
        func updateUIViewController(_ c: AVPlayerViewController, context: Context) {}
        static func dismantleUIViewController(_ c: AVPlayerViewController, coordinator: ()) { c.player?.pause() }
    }
}
struct Graph: View {
    let values: [Double]
    private func points(_ size: CGSize) -> [CGPoint] {
        let top: Double = max(4_000_000, values.max() ?? 0), step: Double = size.width / 39
        return values.enumerated().map { i, v in
            let x: Double = size.width - step * Double(values.count - 1 - i)
            let y: Double = size.height * (1 - 0.92 * v / top) - 2
            return CGPoint(x: x, y: y)
        }
    }
    var body: some View {
        GeometryReader { g in
            let pts = points(g.size)
            if let f = pts.first, let l = pts.last {
                Path { p in
                    p.move(to: CGPoint(x: f.x, y: g.size.height)); pts.forEach { p.addLine(to: $0) }; p.addLine(to: CGPoint(x: l.x, y: g.size.height)); p.closeSubpath()
                }.fill(Color.panel)
                Path { $0.addLines(pts) }.stroke(Color.sky, style: .init(lineWidth: 3, lineJoin: .round))
            }
        }
    }
}

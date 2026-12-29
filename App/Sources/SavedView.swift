import AVKit
import DashKit
import SwiftUI

struct SavedView: View {
    @EnvironmentObject private var hub: Hub
    @EnvironmentObject private var saver: Saver
    @State private var watching: URL?
    @State private var removing: SaveJob?
    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                Text(saver.running.isEmpty ? "Saved" : "Transfers").font(.head(36)).padding(.top, 12).accessibilityAddTraits(.isHeader)
                if !saver.running.isEmpty { meter }
                ForEach(saver.active) { going($0) }
                let done = saver.jobs.filter(\.isDone)
                if !done.isEmpty, !saver.active.isEmpty { Text("Saved").font(.head(24)).padding(.top, 14) }
                ForEach(done) { finished($0) }
                if saver.jobs.isEmpty { Text("Clips you save appear here and in the Files app, and play without the camera.").foregroundStyle(Color.soft).multilineTextAlignment(.center).frame(maxWidth: .infinity).padding(40) }
            }.padding(.horizontal, 20).padding(.bottom, 24)
        }.background(Color.night)
        .fullScreenCover(item: Binding(get: { watching.map(Named.init) }, set: { watching = $0?.url })) { Watch(url: $0.url) }
        .confirmationDialog("Delete this saved clip?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), titleVisibility: .visible) {
            Button("Delete from this app", role: .destructive) { if let j = removing { withAnimation { saver.remove(j) } }; removing = nil }
        } message: { Text("The recording on the camera and any copy in Photos stay.") }
    }
    private struct Named: Identifiable { let url: URL; var id: String { url.path } }

    private var meter: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(String(format: "%.1f", (saver.history.last ?? 0) / 1e6)).font(.head(80, .semibold)).foregroundStyle(Color.sky).monospacedDigit()
                Text("MB/s").font(.title3.weight(.medium)); Spacer()
                Button(saver.paused ? "Resume" : "Pause") { saver.paused.toggle() }.buttonStyle(Pill())
            }.accessibilityElement(children: .contain)
            Graph(values: saver.history).frame(height: 70).accessibilityHidden(true)
            Text(saver.paused ? "Paused" : saver.bytesLeft > 0 ? "\(saver.running.count == 1 ? "1 clip" : "\(saver.running.count) clips") left, about \(Say.long(Double(saver.bytesLeft) / hub.planningSpeed))" : "Getting ready")
        }
    }
    private func title(_ j: SaveJob) -> String { "\(j.title), \(Say.time(j.recorded))" }
    private func going(_ j: SaveJob) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .firstTextBaseline) {
                Text(title(j)).font(.head(18, .semibold)); Spacer()
                if j.total > 0 { Text(Say.size(j.total)).font(.subheadline).foregroundStyle(Color.soft) }
                Menu { if j.isFailed { Button("Try again") { saver.retry(j) } }; Button("Remove", role: .destructive) { withAnimation { saver.remove(j) } } } label: { Image(systemName: "ellipsis").foregroundStyle(Color.soft).frame(width: 44, height: 32) }.accessibilityLabel("Options")
            }
            ProgressView(value: j.part).tint(.sky)
            Text(line(j)).font(.subheadline).foregroundStyle(j.isFailed ? Color.coral : .soft)
        }.padding(14).background(Color.panel, in: RoundedRectangle(cornerRadius: 16))
    }
    private func line(_ j: SaveJob) -> String {
        let side = j.side == .front ? "Front" : "Rear", s = j.seconds > 0 ? "\(side), \(Say.long(j.seconds))" : side
        switch j.state {
        case .queued: return "\(s). Next"
        case .saving: return j.total == 0 ? "\(s). Opening" : "\(s). \(Say.long(Double(max(0, j.total - j.got)) / hub.planningSpeed)) left"
        case .waiting(let w), .failed(let w): return w
        case .done: return s
        }
    }
    @ViewBuilder private func finished(_ j: SaveJob) -> some View {
        if case .done(let n) = j.state {
            let u = Saver.url(n)
            HStack(spacing: 14) {
                Button { watching = u } label: {
                    HStack(spacing: 14) {
                        Picture(file: j.pieces.first?.file).frame(width: 108, height: 62).clipShape(RoundedRectangle(cornerRadius: 10)).overlay { Image(systemName: "play.fill") }
                        VStack(alignment: .leading, spacing: 2) { Text("\(Say.day(j.recorded)), \(Say.time(j.recorded))").font(.head(18, .semibold)); Text("\(j.side == .front ? "Front" : "Rear"), \(Say.long(j.seconds)), \(Say.size(j.total))").font(.subheadline).foregroundStyle(Color.soft) }
                        Spacer(minLength: 0)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)
                ShareLink(item: u) { Image(systemName: "square.and.arrow.up").frame(width: 40, height: 44) }.accessibilityLabel("Share")
                Button { removing = j } label: { Image(systemName: "trash").foregroundStyle(Color.soft).frame(width: 32, height: 44) }.accessibilityLabel("Delete")
            }
        }
    }
}
struct Watch: View {
    let url: URL
    @Environment(\.dismiss) private var dismiss
    @State private var player = AVPlayer()
    var body: some View {
        VideoPlayer(player: player).ignoresSafeArea()
            .overlay(alignment: .topTrailing) { Button { dismiss() } label: { RoundIcon(name: "xmark", size: 44) }.padding().accessibilityLabel("Close") }
            .onAppear { try? AVAudioSession.sharedInstance().setCategory(.playback); player.replaceCurrentItem(with: AVPlayerItem(url: url)); player.play() }.onDisappear { player.pause() }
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

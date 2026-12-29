import DashKit
import SwiftUI

/// Tests what this particular camera can do and writes it down plainly.
@MainActor final class Checkup: ObservableObject {
    struct Line: Identifiable {
        let id = UUID()
        let name: String
        let result: String
        let good: Bool?
    }
    @Published private(set) var lines: [Line] = []
    @Published private(set) var busy: String?
    var report: String { "Dashcam app check \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] ?? "") on iOS \(UIDevice.current.systemVersion)\n" + lines.map { "\($0.good == false ? "✗" : "✓") \($0.name): \($0.result)" }.joined(separator: "\n") }
    private func add(_ n: String, _ r: String, _ g: Bool? = true) { lines.append(Line(name: n, result: r, good: g)) }

    func run(_ hub: Hub) async {
        guard busy == nil else { return }
        lines = []; busy = "Asking the camera"; defer { busy = nil }
        let cam = hub.camera
        guard hub.link == .ready else { add("Connection", "Not connected. Join the camera's Wi-Fi and pair first.", false); return }
        do {
            let r = try await cam.call("getdeviceattr.cgi")
            add("Camera", ["name", "softversion", "model"].compactMap { r.value($0) }.joined(separator: ", "))
        } catch { add("Camera", error.localizedDescription, false) }
        await hub.refresh()
        let l = hub.library
        add("Recordings", "\(l.drives.count) drives, \(l.drives.reduce(0) { $0 + $1.shots.count }) minutes, \(l.events.count) events, clips of \(Int(l.clipLength)) s", !l.drives.isEmpty)
        guard let shot = l.drives.first?.shots.dropLast().last ?? l.drives.dropFirst().first?.shots.last else { return }
        do { add("Thumbnails", "\(try await cam.thumbnail(shot.main).count / 1000) KB each") } catch { add("Thumbnails", error.localizedDescription, false) }
        for s in Side.allCases {
            busy = "Opening a \(s == .front ? "front" : "rear") clip"
            let name = s == .front ? "Front clip" : "Rear clip"
            guard let f = shot.file(s) else { add(name, "None found", s == .rear ? nil : false); continue }
            do {
                let t = Date(), r = try await hub.reader(f), m = try await r.index(), took = -t.timeIntervalSinceNow
                add(name, String(format: "%@, %@, %.0f s, %.0f Mb/s, index at the %@, opened in %.1f s, full frame every %.1f s", m.codec, Say.size(r.size), m.duration, Double(r.size) * 8 / 1e6 / max(1, m.duration), m.indexAtEnd ? "end" : "start", took, m.duration / Double(max(1, m.keyframes.count))))
            } catch { add(name, error.localizedDescription, false) }
        }
        if let f = shot.front ?? shot.rear, let size = try? await cam.size(f) {
            var best = (0.0, 1)
            for (k, n) in [1, 2, 3, 5].enumerated() {
                busy = "Measuring speed with \(n) at once"
                let piece: Int64 = 1_500_000, from = Int64(k) * 9_000_000 % max(1, size - 8 * piece), t = Date()
                let got = await withTaskGroup(of: Int.self) { g -> Int in
                    for w in 0..<n { g.addTask { var sum = 0; for i in stride(from: w, to: 5, by: n) { let a = from + Int64(i) * piece; if a + piece <= size { sum += (try? await cam.bytes(f.path, a..<a + piece).data.count) ?? 0 } }; return sum } }
                    return await g.reduce(0, +)
                }
                let v = Double(got) / -t.timeIntervalSinceNow
                add("Speed, \(n) at once", got > 0 ? Say.speed(v) : "The camera refused", got > 0)
                if v > best.0 * 1.08 { best = (v, n) }
            }
            if best.0 > 0 { hub.measured(best.0, lanes: best.1); add("Best", "\(best.1) at once. A 20 s 4K cut takes about \(Say.long(78_000_000 / best.0))") }
        }
        for s in [Side.rear, .front] {
            guard s == .front || shot.rear != nil else { continue }
            busy = "Opening the live view"
            let name = s == .front ? "Live, front" : "Live, rear"
            await cam.showLive(s)
            let stream = LiveStream(host: cam.host, port: cam.rtspPort), t = Date()
            let timer = Task { try? await Task.sleep(nanoseconds: 9_000_000_000); stream.stop() }
            do {
                var first: (VideoCodec, Double)?, n = 0
                for try await f in stream.frames() { if first == nil, f.key { first = (f.codec, -t.timeIntervalSinceNow) }; n += 1; if first != nil, n > 40 { break } }
                if let f = first { add(name, String(format: "%@, first picture in %.1f s, %d pictures", f.0.rawValue, f.1, n)) } else { add(name, "No picture arrived", false) }
            } catch { add(name, error.localizedDescription, false) }
            timer.cancel(); stream.stop()
        }
        #if DEBUG
        try? report.write(to: Saver.folder.appendingPathComponent("check.txt"), atomically: true, encoding: .utf8)
        #endif
    }
}

struct CameraView: View {
    @EnvironmentObject private var hub: Hub
    @EnvironmentObject private var saver: Saver
    @StateObject private var check = Checkup()
    @Environment(\.dismiss) private var dismiss
    @State private var forgetting = false
    @State private var cleared = false
    var body: some View {
        NavigationStack {
            List {
                if hub.link != .ready { Section { ConnectCard() }.listRowInsets(EdgeInsets()).listRowBackground(Color.clear) }
                Section {
                    Button { Task { await check.run(hub) } } label: { HStack { Label(check.busy ?? "Check my camera", systemImage: "checklist"); Spacer(); if check.busy != nil { ProgressView() } } }.disabled(check.busy != nil)
                    ForEach(check.lines) { l in
                        HStack(alignment: .top, spacing: 12) {
                            Image(systemName: l.good == false ? "xmark.circle.fill" : "checkmark.circle.fill").foregroundStyle(l.good == false ? Color.coral : .sky)
                            VStack(alignment: .leading, spacing: 2) { Text(l.name).font(.subheadline.weight(.semibold)); Text(l.result).font(.subheadline).foregroundStyle(Color.soft) }
                        }
                    }
                    if !check.lines.isEmpty, check.busy == nil { ShareLink(item: check.report) { Label("Share the result", systemImage: "square.and.arrow.up") } }
                } footer: { Text("Takes about half a minute. It measures the real speed and picks the fastest way to save. The result never includes your pairing key or Wi-Fi password.") }
                Section {
                    Toggle("Add saved clips to Photos", isOn: saver.$addToPhotos)
                    Toggle("Pause recording for faster transfers", isOn: Binding(get: { hub.fastMode }, set: { hub.setFastMode($0) })).disabled(hub.link != .ready)
                } footer: { Text("Only pause recording while parked. The camera records nothing until this is off again. The app turns it off when you leave.") }
                Section {
                    Button(cleared ? "Cleared" : "Clear watched footage") { ClipReader.clear(Hub.blocks, keeping: 0); cleared = true }.disabled(cleared || !saver.running.isEmpty)
                    Button("Forget this camera", role: .destructive) { forgetting = true }
                } footer: { Text("Footage you've watched is kept, up to 4 GB, so saving it is instant. Clips you've saved aren't affected. This app never deletes anything on the camera.") }
            }
            .scrollContentBackground(.hidden).background(Color.night).navigationTitle("Camera").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .confirmationDialog("Forget this camera?", isPresented: $forgetting, titleVisibility: .visible) { Button("Forget", role: .destructive) { hub.forget() } } message: { Text("You'll need to press the button on the camera to pair again.") }
            .task { if Launch.value("-screen") == "check" { for _ in 0..<40 where hub.link != .ready { try? await Task.sleep(nanoseconds: 300_000_000) }; await check.run(hub) } }
        }
    }
}

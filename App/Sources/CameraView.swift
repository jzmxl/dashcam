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
        busy = "Looking for small preview copies"
        var small: [String] = []
        for f in [shot.front, shot.rear].compactMap({ $0 }) { if let n = await cam.previewSize(f) { small.append("\(f.side == .front ? "front" : "rear") \(Say.size(n))") } }
        add("Preview copies", small.isEmpty ? "None, so playback uses the full files" : "Yes: \(small.joined(separator: ", "))", small.isEmpty ? nil : true)
        do { let m = try await cam.menu(); add("Settings", m.sorted { $0.key < $1.key }.filter { k in !["wifi", "ssid", "key", "pass", "pwd", "mac", "sn", "id"].contains { k.key.lowercased().contains($0) } }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")) } catch { add("Settings", error.localizedDescription, false) }
        let res = await cam.resolutions(), rec = await cam.isRecording(), off = Int(hub.clockError.rounded())
        add("Resolution", "\(res.now ?? "not given"), offers \(res.choices.isEmpty ? "no list" : res.choices.joined(separator: " "))", res.now == nil ? nil : true)
        add("Recording", rec == nil ? "It doesn't say" : rec! ? "Yes" : "No", rec == false ? false : rec)
        add("Clock", abs(off) < 3 ? "Right" : "\(abs(off)) s \(off > 0 ? "fast" : "slow")")
        if let c = hub.card { add("Card", "\(c.state) \(Int(c.used / c.total * 100))% full", !c.trouble) }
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
    @EnvironmentObject private var routes: Routes
    @EnvironmentObject private var backup: Backup
    @EnvironmentObject private var detective: Detective
    @StateObject private var check = Checkup()
    @AppStorage("lock") private var lock = false
    @Environment(\.dismiss) private var dismiss
    @State private var forgetting = false
    @State private var cleared = false
    @State private var path: [String] = []
    var body: some View {
        NavigationStack(path: $path) {
            List {
                if hub.link != .ready { Section { ConnectCard() }.listRowInsets(EdgeInsets()).listRowBackground(Color.clear) }
                if let a = hub.alarm { Section { Label(a, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Color.coral) } }
                checkup
                Section {
                    NavigationLink("Camera settings", value: "controls")
                    Toggle("Pause recording for faster transfers", isOn: Binding(get: { hub.fastMode }, set: { hub.setFastMode($0) })).disabled(hub.link != .ready)
                } footer: { Text("Only pause recording while parked. The camera records nothing until this is off again. The app turns it off when you leave.") }
                Section {
                    Toggle("Save new events automatically", isOn: saver.$autoEvents)
                    Toggle("Look through parking clips", isOn: detective.$on)
                    Toggle("Add saved clips to Photos", isOn: saver.$addToPhotos)
                } footer: { Text("New events save when your iPhone is on the camera's Wi-Fi. Parking clips are checked on this iPhone for people and movement.") }
                Section {
                    NavigationLink(value: "nas") { LabeledContent("NAS backup", value: backup.details.ready ? backup.on ? "On" : "Off" : "Not set up") }
                    NavigationLink(value: "routes") { LabeledContent("Routes and map", value: routes.usePhone ? "This iPhone" : routes.tracker.isEmpty ? "Not set up" : "Home Assistant") }
                    Toggle("Lock with Face ID", isOn: $lock)
                }
                Section {
                    Button(cleared ? "Cleared" : "Clear watched footage") { ClipReader.clear(Hub.blocks, keeping: 0); cleared = true }.disabled(cleared || !saver.running.isEmpty)
                    Button("Forget this camera", role: .destructive) { forgetting = true }
                } footer: { Text("Footage you've watched is kept, up to 4 GB, so saving it is quick. Clips you've saved aren't affected.") }
            }
            .scrollContentBackground(.hidden).background(Color.night).navigationTitle("Camera and settings").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .navigationDestination(for: String.self) { p in if p == "nas" { BackupSettings() } else if p == "routes" { RouteSettings() } else { ControlsScreen() } }
            .confirmationDialog("Forget this camera?", isPresented: $forgetting, titleVisibility: .visible) { Button("Forget", role: .destructive) { hub.forget() } } message: { Text("You'll need to press the button on the camera to pair again.") }
            #if DEBUG
            .task {
                let want = Launch.value("-screen") ?? ""
                for _ in 0..<40 where hub.link != .ready { try? await Task.sleep(nanoseconds: 300_000_000) }
                if want == "check" { await check.run(hub) } else if ["controls", "nas", "routes"].contains(want) { path = [want] }
            }
            #endif
        }
    }
    private var checkup: some View {
        Section {
            Button { Task { await check.run(hub) } } label: { HStack { Label(check.busy ?? "Check my camera", systemImage: "checklist"); Spacer(); if check.busy != nil { ProgressView() } } }.disabled(check.busy != nil)
            ForEach(check.lines) { l in
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: l.good == false ? "xmark.circle.fill" : "checkmark.circle.fill").foregroundStyle(l.good == false ? Color.coral : .sky)
                    VStack(alignment: .leading, spacing: 2) { Text(l.name).font(.subheadline.weight(.semibold)); Text(l.result).font(.subheadline).foregroundStyle(Color.soft) }
                }
            }
            if !check.lines.isEmpty, check.busy == nil { ShareLink(item: check.report) { Label("Share the result", systemImage: "square.and.arrow.up") } }
        } footer: { Text("Takes about half a minute. It measures the real speed and picks the fastest way to save. The result leaves out your pairing key and Wi-Fi details.") }
    }
}

struct ControlsScreen: View {
    @EnvironmentObject private var hub: Hub
    @State private var menu: [String: String] = [:]
    @State private var picked: [String: String] = [:]
    @State private var notes: [String: String] = [:]
    @State private var sizes: (now: String?, choices: [String]) = (nil, [])
    @State private var newSize: String?
    @State private var busy: String?
    @State private var problem: String?
    var body: some View {
        List {
            if hub.link != .ready { Section { Text("Join the camera's Wi-Fi to change its settings.").foregroundStyle(Color.soft) } }
            if let p = problem { Section { Text(p).foregroundStyle(Color.coral) } }
            Section {
                if let c = hub.card { LabeledContent("Memory card", value: c.trouble ? "Problem: \(c.state)" : "\(Int((c.used / c.total * 100).rounded()))% of \(Int((c.total / 1000).rounded())) GB used") }
                let off = Int(hub.clockError.rounded())
                LabeledContent("Clock", value: abs(off) < 3 ? "Right" : "\(Say.long(Double(abs(off)))) \(off > 0 ? "fast" : "slow")")
                Button("Set clock from this iPhone") { act("clock") { try await hub.syncClock(); return "Clock set" } }
                if let n = notes["clock"] { Text(n).font(.footnote).foregroundStyle(Color.soft) }
            } footer: { Text("A full card is normal. The camera records over its oldest clips.") }
            Section {
                if sizes.choices.isEmpty { LabeledContent("Resolution", value: sizes.now ?? "Set on the camera's screen") }
                else { Picker("Resolution", selection: Binding(get: { sizes.now ?? "" }, set: { newSize = $0 })) { ForEach(sizes.choices, id: \.self) { Text(Self.plain($0)).tag($0) } } }
                if let n = notes["size"] { Text(n).font(.footnote).foregroundStyle(Color.soft) }
                ForEach(Control.all) { row($0) }
            } footer: { Text("These were worked out from other 70mai cameras. After each change the app looks at the camera's own list to see whether it took.") }
        }.disabled(busy != nil || hub.link != .ready).scrollContentBackground(.hidden).background(Color.night).navigationTitle("Camera settings").navigationBarTitleDisplayMode(.inline)
        .task(id: hub.link == .ready) { if hub.link == .ready { await load() } }
        .confirmationDialog("Change resolution to \(newSize.map(Self.plain) ?? "")?", isPresented: Binding(get: { newSize != nil }, set: { if !$0 { newSize = nil } }), titleVisibility: .visible) {
            Button("Change") { if let v = newSize { act("size") { let r = try await hub.camera.setResolution(v); sizes = await hub.camera.resolutions(); return Self.say(r) } }; newSize = nil }
        } message: { Text("Do this while parked, then check that the camera is still recording.") }
    }
    private static func plain(_ s: String) -> String { s.replacingOccurrences(of: "x", with: " × ").replacingOccurrences(of: "P", with: ", ") + " fps" }
    private static func say(_ c: Camera.Change) -> String { if case .confirmed = c { return "Changed" }; return "The camera accepted this but doesn't show the new setting. Check it on the camera's screen." }
    private func row(_ c: Control) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(c.title); Spacer()
                if busy == c.id { ProgressView() }
                Menu(c.choices.first { $0.value == (picked[c.id] ?? c.current(in: menu)) }?.name ?? "Choose") {
                    ForEach(c.choices, id: \.self) { x in Button(x.name) { act(c.id) { let r = try await hub.camera.set(c, x.value); picked[c.id] = x.value; menu = (try? await hub.camera.menu()) ?? menu; return Self.say(r) } } }
                }
            }.frame(minHeight: 32)
            if let n = notes[c.id] ?? (c.note.isEmpty ? nil : c.note) { Text(n).font(.footnote).foregroundStyle(Color.soft) }
        }
    }
    private func load() async {
        do { menu = try await hub.camera.menu(); problem = nil } catch { problem = "The camera didn't share its settings. \(error.localizedDescription)" }
        sizes = await hub.camera.resolutions()
    }
    private func act(_ id: String, _ f: @escaping () async throws -> String) {
        busy = id
        Task { defer { busy = nil }; do { notes[id] = try await f() } catch { notes[id] = error.localizedDescription } }
    }
}

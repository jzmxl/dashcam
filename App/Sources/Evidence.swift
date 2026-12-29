import AVFoundation
import CryptoKit
import DashKit
import SwiftUI

/// Bundles clips, stills and a one-page summary for an insurer or the police.
@MainActor final class Packer: ObservableObject {
    struct Form { var what = "", mine = "", theirs = "", place = "" }
    @Published private(set) var step: String?
    @Published private(set) var pack: URL?
    @Published var problem: String?

    func make(_ jobs: [SaveJob], _ form: Form, _ fix: Fix?) async {
        problem = nil; pack = nil; step = "Copying the clips"
        defer { step = nil }
        let fm = FileManager.default, jobs = jobs.sorted { ($0.recorded, $0.side.rawValue) < ($1.recorded, $1.side.rawValue) }
        guard let first = jobs.first else { return }
        let name = "Dashcam evidence \(Say.fileName(first.recorded))", top = fm.temporaryDirectory.appendingPathComponent("pack"), dir = top.appendingPathComponent(name)
        do {
            try? fm.removeItem(at: top); try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            var rows: [(name: String, side: String, start: Date, seconds: Double, print: String, edited: Bool)] = [], stills: [(UIImage, String)] = []
            for j in jobs {
                guard let u = j.url else { continue }
                try fm.copyItem(at: u, to: dir.appendingPathComponent(u.lastPathComponent))
                let print = try await Task.detached { () throws -> String in try Self.fingerprint(u) }.value
                rows.append((u.lastPathComponent, j.side == .front ? "Front" : "Rear", j.recorded, j.seconds, print, j.edited == true))
            }
            step = "Taking stills"
            for j in jobs {
                guard let u = j.url else { continue }
                let g = AVAssetImageGenerator(asset: AVURLAsset(url: u)); g.requestedTimeToleranceBefore = .zero; g.requestedTimeToleranceAfter = .zero
                for k in jobs.count > 2 ? [0.5] : [0.15, 0.5, 0.85] {
                    let t = j.seconds * k
                    guard let c = try? await g.image(at: CMTime(seconds: t, preferredTimescale: 600)).image else { continue }
                    let i = UIImage(cgImage: c), when = j.recorded.addingTimeInterval(t), side = j.side == .front ? "Front" : "Rear"
                    try i.jpegData(compressionQuality: 0.92)?.write(to: dir.appendingPathComponent("Still \(Say.fileName(when)) \(side).jpg"))
                    stills.append((i, "\(side), \(Say.clock(when))"))
                }
            }
            step = "Writing the summary"
            try Self.page(rows, stills, form, fix).write(to: dir.appendingPathComponent("Summary.pdf"))
            step = "Packing"
            let zip = top.appendingPathComponent(name + ".zip")
            try await Task.detached { () throws -> Void in
                var e: NSError?
                var inner: Error?
                NSFileCoordinator().coordinate(readingItemAt: dir, options: .forUploading, error: &e) { z in do { try FileManager.default.moveItem(at: z, to: zip) } catch { inner = error } }
                if let e = e { throw e }
                if let i = inner { throw i }
            }.value
            pack = zip
        } catch { problem = error.localizedDescription }
    }
    nonisolated static func fingerprint(_ u: URL) throws -> String {
        let h = try FileHandle(forReadingFrom: u); defer { try? h.close() }
        var s = SHA256()
        while let d = try h.read(upToCount: 4 << 20), !d.isEmpty { s.update(data: d) }
        return s.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func page(_ rows: [(name: String, side: String, start: Date, seconds: Double, print: String, edited: Bool)], _ stills: [(UIImage, String)], _ form: Form, _ fix: Fix?) -> Data {
        let page = CGRect(x: 0, y: 0, width: 595, height: 842), left: CGFloat = 44, width = page.width - 88
        let day = DateFormatter(); day.locale = Locale(identifier: "en_GB"); day.dateFormat = "EEEE d MMMM yyyy"
        return UIGraphicsPDFRenderer(bounds: page).pdfData { c in
            var y: CGFloat = 0
            func fresh() { c.beginPage(); y = 44 }
            func write(_ t: String, _ size: CGFloat, _ w: UIFont.Weight = .regular, _ gap: CGFloat = 6, mono: Bool = false) {
                let a: [NSAttributedString.Key: Any] = [.font: mono ? UIFont.monospacedSystemFont(ofSize: size, weight: w) : UIFont.systemFont(ofSize: size, weight: w), .foregroundColor: UIColor.black]
                let h = ceil((t as NSString).boundingRect(with: CGSize(width: width, height: 2000), options: .usesLineFragmentOrigin, attributes: a, context: nil).height)
                if y + h > page.height - 44 { fresh() }
                (t as NSString).draw(with: CGRect(x: left, y: y, width: width, height: h), options: .usesLineFragmentOrigin, attributes: a, context: nil); y += h + gap
            }
            fresh()
            write("Dashcam footage summary", 24, .bold, 14)
            if let f = rows.first { write("\(day.string(from: f.start)), from \(Say.clock(f.start))", 13, .semibold) }
            if !form.place.isEmpty { write("Place: \(form.place)", 12) }
            if let p = fix { write(String(format: "Position: %.5f, %.5f (from the car's route, approximate)", p.lat, p.lon), 12) }
            if !form.mine.isEmpty { write("My vehicle: \(form.mine)", 12) }
            if !form.theirs.isEmpty { write("Other vehicle: \(form.theirs)", 12) }
            if !form.what.isEmpty { y += 6; write("What happened", 13, .semibold, 3); write(form.what, 12) }
            y += 8; write("Clips", 13, .semibold, 4)
            for r in rows {
                write("\(r.name)", 11, .medium, 1)
                write("\(r.side) camera, starts \(Say.clock(r.start)), \(Say.long(r.seconds)). \(r.edited ? "Edited copy, not the original recording." : "Cut from the camera's recording without re-encoding the picture or sound.")", 10, .regular, 1)
                write("SHA-256 \(r.print)", 7.5, .regular, 7, mono: true)
            }
            let w = (width - 12) / 2, h = w * 9 / 16; var k = 0
            y += 4; if !stills.isEmpty { if y + h + 40 > page.height - 44 { fresh() }; write("Stills", 13, .semibold, 4) }
            for (i, t) in stills {
                if k % 2 == 0, y + h + 20 > page.height - 44 { fresh() }
                let x = left + CGFloat(k % 2) * (w + 12)
                let s = min(w / i.size.width, h / i.size.height), box = CGRect(x: x, y: y, width: i.size.width * s, height: i.size.height * s)
                UIGraphicsImageRenderer(size: CGSize(width: 1000, height: 1000 * i.size.height / i.size.width), format: { let f = UIGraphicsImageRendererFormat(); f.scale = 1; return f }()).image { _ in i.draw(in: CGRect(x: 0, y: 0, width: 1000, height: 1000 * i.size.height / i.size.width)) }.draw(in: box)
                (t as NSString).draw(at: CGPoint(x: x, y: y + h + 2), withAttributes: [.font: UIFont.systemFont(ofSize: 9), .foregroundColor: UIColor.black])
                k += 1; if k % 2 == 0 { y += h + 20 }
            }
            if k % 2 == 1 { y += h + 20 }
            y += 4
            write("Times come from the dashcam's own clock. The SHA-256 codes let anyone check that a clip hasn't changed since this summary was made. Keep the memory card and the original recording if you can.", 9)
        }
    }
}

struct EvidenceScreen: View {
    let jobs: [SaveJob]
    @EnvironmentObject private var saver: Saver
    @EnvironmentObject private var routes: Routes
    @EnvironmentObject private var hub: Hub
    @StateObject private var packer = Packer()
    @State private var form = Packer.Form()
    @State private var fix: Fix?
    @AppStorage("myPlate") private var mine = ""
    @Environment(\.dismiss) private var dismiss
    private var all: [SaveJob] { jobs.count == 1 ? jobs + [saver.partner(of: jobs[0])].compactMap { $0 } : jobs }
    var body: some View {
        NavigationStack {
            List {
                Section { ForEach(all) { j in LabeledContent("\(Say.moment(j.recorded)), \(j.side == .front ? "front" : "rear")", value: Say.long(j.seconds)) } } header: { Text("Clips to include") }
                Section {
                    TextField("What happened (optional)", text: $form.what, axis: .vertical).lineLimit(3...8)
                    TextField("Place (optional)", text: $form.place)
                    TextField("Your registration (optional)", text: $mine).textInputAutocapitalization(.characters).autocorrectionDisabled()
                    TextField("Other registration (optional)", text: $form.theirs).textInputAutocapitalization(.characters).autocorrectionDisabled()
                } footer: { Text("Makes a .zip with the clips, still pictures and a PDF summary.") }
            }.scrollContentBackground(.hidden).background(Color.night).navigationTitle("Evidence pack").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
            .bottomBar {
                if let p = packer.problem { Text(p).font(.subheadline).foregroundStyle(Color.coral) }
                if let s = packer.step { HStack(spacing: 12) { ProgressView(); Text(s) }.frame(minHeight: 52) }
                else {
                    if let p = packer.pack { ShareLink(item: p) { Label("Share the pack", systemImage: "square.and.arrow.up") }.buttonStyle(Pill(fill: .sky, ink: .ink, height: 52, wide: true)) }
                    Button(packer.pack == nil ? "Make the pack" : "Make it again") { form.mine = mine; Task { await packer.make(all, form, fix) } }.buttonStyle(Pill(fill: packer.pack == nil ? .sky : .raised, ink: packer.pack == nil ? .ink : .white, height: 52, wide: true))
                }
            }
            .task {
                guard let j = all.first else { return }
                fix = await routes.find(j.recorded.addingTimeInterval(j.seconds / 2), hub.library.drives)
                if let f = fix, form.place.isEmpty, let n = await Routes.name(f), form.place.isEmpty { form.place = n }
                #if DEBUG
                if Launch.value("-screen") == "evidence" {
                    form.what = "The car ahead braked suddenly and I stopped behind it."; form.mine = "TE57 CAR"; await packer.make(all, form, fix)
                    if let p = packer.pack { try? FileManager.default.copyItem(at: p, to: Saver.folder.appendingPathComponent("evidence.zip")) }
                }
                #endif
            }
        }
    }
}

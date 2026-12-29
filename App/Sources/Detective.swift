import DashKit
import SwiftUI
import Vision

/// Looks through parking clips for people and movement. Everything happens on this phone.
@MainActor final class Detective: ObservableObject {
    @AppStorage("detect") var on = true
    @Published private(set) var busy = false
    private let hub: Hub, journal: Journal
    private lazy var frames = Frames(hub)
    init(hub: Hub, journal: Journal) { self.hub = hub; self.journal = journal }

    func look(_ l: Library) {
        guard on, !busy else { return }
        let todo = l.events.filter { $0.kind == .parked && journal.seen[$0.id] == nil }.prefix(20)
        guard !todo.isEmpty else { return }
        busy = true
        Task {
            defer { busy = false }
            for s in todo {
                guard hub.link == .ready else { return }
                if let w = await study(s) { journal.found(s, w) }
            }
        }
    }
    /// Nil when the clip couldn't be read, so it's tried again another time.
    func study(_ s: Shot) async -> Journal.Seen? {
        var moved = false, any = false
        for side in Side.allCases {
            guard let f = s.file(side) else { continue }
            var last: [UInt8]?
            for t in stride(from: 1.0, to: 28, by: 4.5) {
                guard let i = await frames.image(f, at: t, width: 640, full: false), let c = i.cgImage else { continue }
                any = true
                if await Self.person(c) { return .person }
                let g = Self.grey(c)
                if let l = last, Motion.difference(l, g) > 0.045 { moved = true }
                last = g
            }
        }
        return any ? (moved ? .movement : .nothing) : nil
    }
    nonisolated static func person(_ c: CGImage) async -> Bool {
        let r = VNDetectHumanRectanglesRequest(); r.upperBodyOnly = false
        try? VNImageRequestHandler(cgImage: c).perform([r])
        return (r.results ?? []).contains { $0.confidence > 0.6 }
    }
    /// A tiny grey copy, for comparing.
    nonisolated static func grey(_ c: CGImage) -> [UInt8] {
        var px = [UInt8](repeating: 0, count: 48 * 27)
        px.withUnsafeMutableBytes { b in
            CGContext(data: b.baseAddress, width: 48, height: 27, bitsPerComponent: 8, bytesPerRow: 48, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)?.draw(c, in: CGRect(x: 0, y: 0, width: 48, height: 27))
        }
        return px
    }

    /// Text in a picture, likely number plates first.
    nonisolated static func read(_ c: CGImage) async -> [(text: String, plate: Bool)] {
        let r = VNRecognizeTextRequest(); r.recognitionLevel = .accurate; r.usesLanguageCorrection = false; r.recognitionLanguages = ["en-GB"]; r.minimumTextHeight = 0.006
        try? VNImageRequestHandler(cgImage: c).perform([r])
        var out: [(String, Bool)] = []
        for o in r.results ?? [] {
            let c = o.topCandidates(5)
            if let p = c.lazy.compactMap({ Plate.uk($0.string) }).first { if !out.contains(where: { $0.0 == p }) { out.append((p, true)) } }
            else if let t = c.first?.string, t.count > 2, !out.contains(where: { $0.0 == t }) { out.append((t, false)) }
        }
        return out.sorted { $0.1 && !$1.1 }
    }
}

struct PlateSheet: View {
    let picture: UIImage?
    let time: Date
    @State private var lines: [(text: String, plate: Bool)]?
    @State private var copied: String?
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let p = picture { Image(uiImage: p).resizable().scaledToFit().clipShape(RoundedRectangle(cornerRadius: 12)) }
                    if let l = lines {
                        if l.isEmpty { Text("No readable text in this picture. Try a moment when the plate is closer or sharper, and use 4K.").foregroundStyle(Color.soft) }
                        ForEach(Array(l.prefix(12).enumerated()), id: \.offset) { _, x in
                            Button { UIPasteboard.general.string = x.text; copied = x.text } label: {
                                HStack {
                                    if x.plate { Text(x.text).font(.system(size: 26, weight: .heavy)).foregroundStyle(.black).padding(.horizontal, 12).padding(.vertical, 6).background(Color(red: 1, green: 0.85, blue: 0.25), in: RoundedRectangle(cornerRadius: 6)) } else { Text(x.text) }
                                    Spacer(); Text(copied == x.text ? "Copied" : "Copy").font(.subheadline).foregroundStyle(Color.sky)
                                }.frame(minHeight: 44)
                            }.buttonStyle(.plain)
                        }
                        if l.contains(where: \.plate) { Text("Read from the picture, so check it by eye before you rely on it.").font(.footnote).foregroundStyle(Color.soft) }
                    } else { ProgressView("Reading").frame(maxWidth: .infinity).padding(30) }
                }.padding(20)
            }.background(Color.night).navigationTitle(Say.clock(time)).navigationBarTitleDisplayMode(.inline).toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }.task { if let c = picture?.cgImage { lines = await Detective.read(c) } else { lines = [] } }
    }
}

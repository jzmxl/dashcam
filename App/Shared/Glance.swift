import SwiftUI
import WidgetKit

/// What the Home Screen widget shows. Shared between the app and the widget.
struct GlanceData: Codable, Equatable {
    var title: String, when: Date, new: Int, picture: Data?, connected: Date?

    /// Signing services often rename app groups, so ask the signature which one we were given.
    static var folder: URL? {
        #if targetEnvironment(simulator)
        let u = URL(fileURLWithPath: "/tmp/dashcam-glance"); try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true); return u
        #else
        var ids = ["group.uk.co.jzmxl.dashcam"]
        if let p = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"), let d = try? Data(contentsOf: p),
           let a = d.range(of: Data("<?xml".utf8)), let b = d.range(of: Data("</plist>".utf8)),
           let l = try? PropertyListSerialization.propertyList(from: d.subdata(in: a.lowerBound..<b.upperBound), format: nil) as? [String: Any],
           let e = l["Entitlements"] as? [String: Any], let g = e["com.apple.security.application-groups"] as? [String] { ids = g.filter { $0.contains("dashcam") } + g + ids }
        return ids.lazy.compactMap { FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0) }.first
        #endif
    }
    static func read() -> GlanceData? { folder.flatMap { try? Data(contentsOf: $0.appendingPathComponent("glance.json")) }.flatMap { try? JSONDecoder().decode(GlanceData.self, from: $0) } }
    func write() { if let u = Self.folder { try? JSONEncoder().encode(self).write(to: u.appendingPathComponent("glance.json"), options: .atomic) } }
}

struct GlanceView: View {
    let data: GlanceData?, wide: Bool
    private let coral = Color(red: 1, green: 0.478, blue: 0.361), night = Color(red: 0.082, green: 0.094, blue: 0.106)
    var body: some View {
        ZStack(alignment: .bottomLeading) {
            night
            if let p = data?.picture, let i = UIImage(data: p) { GeometryReader { g in Image(uiImage: i).resizable().scaledToFill().frame(width: g.size.width, height: g.size.height).clipped() } }
            VStack(alignment: .leading, spacing: 1) {
                Text(data?.title ?? "No events yet").font(.system(size: wide ? 19 : 16, weight: .bold).width(.condensed)).lineLimit(1)
                if let d = data { Text(d.when, format: .dateTime.weekday(.abbreviated).hour().minute()).font(.footnote) } else { Text("Open Dashcam to connect").font(.footnote) }
            }.foregroundStyle(.white).padding(10).frame(maxWidth: .infinity, alignment: .leading).background(night.opacity(0.78))
        }
        .overlay(alignment: .topTrailing) { if let n = data?.new, n > 0 { Text("\(n) new").font(.caption.weight(.bold)).foregroundStyle(night).padding(.horizontal, 8).padding(.vertical, 4).background(coral, in: Capsule()).padding(8) } }
    }
}

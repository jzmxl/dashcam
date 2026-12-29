import DashKit
import SwiftUI
import WidgetKit

/// Keeps the widget up to date.
@MainActor enum Glance {
    static func update(_ hub: Hub) {
        guard GlanceData.folder != nil, let e = hub.events.first else { return }
        let new = hub.events.filter(hub.isNew).count
        Task {
            let i = await Pictures.shared.get(e.main, hub.camera)
            let small = i.map { p in UIGraphicsImageRenderer(size: CGSize(width: 640, height: 640 * p.size.height / max(1, p.size.width)), format: { let f = UIGraphicsImageRendererFormat(); f.scale = 1; return f }()).jpegData(withCompressionQuality: 0.7) { c in p.draw(in: c.format.bounds) } }
            let d = GlanceData(title: e.title, when: e.start, new: new, picture: small, connected: nil)
            if d != GlanceData.read() { d.write(); WidgetCenter.shared.reloadAllTimelines() }
        }
    }
}

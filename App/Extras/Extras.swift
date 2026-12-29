import SwiftUI
import WidgetKit

struct Entry: TimelineEntry { let date: Date, data: GlanceData? }
struct Source: TimelineProvider {
    func placeholder(in c: Context) -> Entry { Entry(date: Date(), data: nil) }
    func getSnapshot(in c: Context, completion: @escaping (Entry) -> Void) { completion(Entry(date: Date(), data: GlanceData.read())) }
    func getTimeline(in c: Context, completion: @escaping (Timeline<Entry>) -> Void) { completion(Timeline(entries: [Entry(date: Date(), data: GlanceData.read())], policy: .after(Date().addingTimeInterval(3600)))) }
}
struct LatestView: View {
    @Environment(\.widgetFamily) private var family
    let entry: Entry
    var body: some View {
        let v = GlanceView(data: entry.data, wide: family != .systemSmall).widgetURL(URL(string: "dashcam://events"))
        if #available(iOS 17.0, *) { v.containerBackground(Color.black, for: .widget) } else { v }
    }
}
@main struct ExtrasBundle: WidgetBundle { var body: some Widget { Latest() } }
struct Latest: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "latest", provider: Source()) { LatestView(entry: $0) }
            .configurationDisplayName("Latest event").description("The newest emergency or parking clip.").supportedFamilies([.systemSmall, .systemMedium]).contentMarginsDisabled()
    }
}

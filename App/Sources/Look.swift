import SwiftUI

extension Color {
    static let night = Color(red: 0.082, green: 0.094, blue: 0.106)
    static let panel = Color(red: 0.129, green: 0.149, blue: 0.169)
    static let raised = Color(red: 0.184, green: 0.212, blue: 0.239)
    static let sky = Color(red: 0.435, green: 0.765, blue: 1.0)
    static let deepSky = Color(red: 0.275, green: 0.388, blue: 0.478)
    static let coral = Color(red: 1.0, green: 0.478, blue: 0.361)
    static let soft = Color(red: 0.69, green: 0.725, blue: 0.753)
    static let ink = Color(red: 0.05, green: 0.10, blue: 0.14)
}
extension Font {
    static func head(_ size: CGFloat, _ w: Font.Weight = .bold) -> Font { .system(size: size, weight: w).width(.condensed) }
}

struct Pill: ButtonStyle {
    var fill = Color.raised
    var ink = Color.white
    var height: CGFloat = 48
    var wide = false
    @Environment(\.isEnabled) private var on
    func makeBody(configuration c: Configuration) -> some View {
        c.label.font(.body.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.8).foregroundStyle(ink)
            .padding(.horizontal, 16).frame(maxWidth: wide ? .infinity : nil, minHeight: height)
            .background(fill, in: Capsule()).opacity(on ? (c.isPressed ? 0.7 : 1) : 0.4)
    }
}
struct RoundIcon: View {
    let name: String
    var size: CGFloat = 48
    var fill = Color.raised
    var ink = Color.white
    var body: some View { Image(systemName: name).font(.system(size: size * 0.38, weight: .bold)).foregroundStyle(ink).frame(width: size, height: size).background(fill, in: Circle()) }
}
struct Banner: View {
    let icon: String, text: String
    var body: some View {
        HStack(alignment: .top, spacing: 12) { Image(systemName: icon).foregroundStyle(Color.sky); Text(text).font(.subheadline).foregroundStyle(Color.soft); Spacer(minLength: 0) }
            .padding(14).background(Color.panel, in: RoundedRectangle(cornerRadius: 14))
    }
}

enum Say {
    static func size(_ b: Int64) -> String { b >= 1_000_000_000 ? String(format: "%.1f GB", Double(b) / 1e9) : "\(max(1, Int((Double(b) / 1e6).rounded()))) MB" }
    static func speed(_ b: Double) -> String { String(format: "%.1f MB/s", b / 1e6) }
    static func long(_ s: TimeInterval) -> String {
        let n = max(1, Int(s.rounded()))
        if n < 60 { return "\(n) s" }
        if n < 600 { return n % 60 == 0 ? "\(n / 60) min" : "\(n / 60) min \(n % 60) s" }
        return n < 5400 ? "\(n / 60) min" : "\(n / 3600) h \(n % 3600 / 60) min"
    }
    private static func f(_ t: String) -> DateFormatter { let d = DateFormatter(); d.locale = Locale(identifier: "en_GB"); d.dateFormat = t; return d }
    private static let hm = f("HH:mm")
    private static let hms = f("HH:mm:ss")
    private static let week = f("EEEE")
    private static let date = f("d MMM")
    private static let stamp = f("yyyy-MM-dd HH.mm.ss")
    static func time(_ d: Date) -> String { hm.string(from: d) }
    static func clock(_ d: Date) -> String { hms.string(from: d) }
    static func fileName(_ d: Date) -> String { stamp.string(from: d) }
    static func day(_ d: Date) -> String {
        let c = Calendar.current
        if c.isDateInToday(d) { return "Today" }
        if c.isDateInYesterday(d) { return "Yesterday" }
        return Date().timeIntervalSince(d) < 6 * 86400 ? week.string(from: d) : date.string(from: d)
    }
    static func moment(_ d: Date) -> String { "\(day(d)), \(time(d))" }
}

extension View {
    /// Keeps the main button in reach below a long list.
    func bottomBar<B: View>(@ViewBuilder _ b: () -> B) -> some View {
        let bar = b()
        return safeAreaInset(edge: .bottom, spacing: 0) { VStack(alignment: .leading, spacing: 10) { bar }.padding(.horizontal, 20).padding(.vertical, 12).frame(maxWidth: .infinity, alignment: .leading).background(Color.night) }
    }
}

import DashKit
import SwiftUI

struct DrivesView: View {
    @Binding var camera: Bool
    @Binding var tab: Int
    @EnvironmentObject private var hub: Hub
    @EnvironmentObject private var saver: Saver
    @EnvironmentObject private var routes: Routes
    @State private var path = NavigationPath()
    @State private var day: Date?
    @State private var picking = false
    private enum Page: Hashable { case map, log, marks, old }
    private var shown: [Drive] {
        guard let d = day else { return hub.library.drives }
        return hub.library.drives.filter { Calendar.current.isDate($0.start, inSameDayAs: d) }
    }

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    Header(title: "Drives", camera: $camera)
                    ConnectCard()
                    if let a = hub.alarm { Banner(icon: "exclamationmark.triangle.fill", text: a) }
                    if let p = hub.problem, hub.link == .ready { Banner(icon: "exclamationmark.circle", text: p) }
                    if !hub.library.drives.isEmpty { tools }
                    if routes.home != nil || !hub.library.drives.isEmpty { replays }
                    if let d = shown.first { NavigationLink(value: Spot(drive: d)) { hero(d) }.buttonStyle(.plain) }
                    ForEach(shown.dropFirst()) { d in NavigationLink(value: Spot(drive: d)) { row(d) }.buttonStyle(.plain) }
                    if hub.library.drives.isEmpty, hub.link == .ready {
                        if hub.loading { ProgressView("Reading the card").frame(maxWidth: .infinity).padding(40) }
                        else { Text("No drives on the card yet.").foregroundStyle(Color.soft).frame(maxWidth: .infinity).padding(40) }
                    }
                }.padding(.horizontal, 20).padding(.bottom, 24)
            }
            .refreshable { await hub.refresh() }
            .background(Color.night).toolbar(.hidden, for: .navigationBar)
            .safeAreaInset(edge: .bottom) { if let j = saver.running.first { SavingBar(job: j) { tab = 3 } } }
            .navigationDestination(for: Spot.self) { DriveView(spot: $0) }
            .navigationDestination(for: Page.self) { p in
                switch p {
                case .map: MapScreen { path.append($0) }
                case .log: LogScreen { path.append($0) }
                case .marks: MarksScreen { path.append($0) }
                case .old: OldDrives()
                }
            }
            .sheet(isPresented: $picking) { DayPicker(day: $day, days: Set(hub.library.drives.map { Calendar.current.startOfDay(for: $0.start) })) }
        }
        #if DEBUG
        .task {
            let want = Launch.value("-screen") ?? ""
            if want == "old" { path.append(Page.old) }
            guard ["drive", "map", "log", "marks"].contains(want) else { return }
            while hub.library.drives.count < 3 || hub.link != .ready { try? await Task.sleep(nanoseconds: 200_000_000) }
            if want == "drive" { path.append(Spot(drive: hub.library.drives[1], at: Launch.value("-at").flatMap { Double($0) } ?? 0)) }
            else { path.append(want == "map" ? Page.map : want == "log" ? Page.log : Page.marks) }
        }
        #endif
    }

    private var replays: some View {
        NavigationLink(value: Page.old) {
            HStack(spacing: 12) {
                Image(systemName: "car.rear").font(.body.weight(.semibold)).foregroundStyle(Color.sky)
                Text("Replay a drive in 3D").font(.body.weight(.semibold)); Spacer()
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(Color.soft)
            }.padding(.horizontal, 16).frame(minHeight: 52).background(Color.panel, in: RoundedRectangle(cornerRadius: 14)).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
    private var tools: some View {
        VStack(spacing: 4) {
            HStack(spacing: 8) {
                tool("Map", "map") { path.append(Page.map) }
                tool("Log", "list.bullet") { path.append(Page.log) }
                tool("Bookmarks", "bookmark") { path.append(Page.marks) }
                tool(day.map(Say.day) ?? "Date", "calendar") { picking = true }
            }
            if day != nil {
                HStack {
                    Text(shown.isEmpty ? "No drives that day" : shown.count == 1 ? "1 drive" : "\(shown.count) drives").foregroundStyle(Color.soft)
                    Spacer(); Button("Show all") { day = nil }.frame(minHeight: 44)
                }
            }
        }
    }
    private func tool(_ n: String, _ icon: String, _ act: @escaping () -> Void) -> some View {
        Button(action: act) {
            VStack(spacing: 4) {
                Image(systemName: icon).font(.body.weight(.semibold)).foregroundStyle(Color.sky).frame(height: 20)
                Text(n).font(.footnote.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.75)
            }.padding(.horizontal, 4).frame(maxWidth: .infinity, minHeight: 58).background(Color.panel, in: RoundedRectangle(cornerRadius: 14))
        }.buttonStyle(.plain)
    }
    private func hero(_ d: Drive) -> some View {
        Picture(file: d.shots[d.shots.count / 2].main).frame(height: 210)
            .overlay(alignment: .bottom) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(Say.day(d.start)).font(.head(24))
                        Text("\(Say.time(d.start)) to \(Say.time(d.end)), \(Say.long(d.length))").font(.subheadline)
                    }
                    Spacer()
                    RoundIcon(name: "play.fill", size: 54, fill: .white, ink: .night)
                }.padding(16).background(Color.night.opacity(0.72))
            }
            .clipShape(RoundedRectangle(cornerRadius: 18)).contentShape(Rectangle())
    }
    private func row(_ d: Drive) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .firstTextBaseline) { Text(Say.moment(d.start)).font(.head(20, .semibold)); Spacer(); Text(Say.long(d.length)).font(.subheadline).foregroundStyle(Color.soft) }
            Ribbon(drive: d).frame(height: 24)
            Text(note(d)).font(.subheadline).foregroundStyle(Color.soft)
        }
        .padding(.top, 4).padding(.bottom, 12).overlay(alignment: .bottom) { Rectangle().fill(Color.raised).frame(height: 1) }.contentShape(Rectangle())
    }
    private func note(_ d: Drive) -> String {
        let e = d.marks.count
        let saved = saver.jobs.filter { $0.isDone && $0.edited != true && $0.recorded >= d.start && $0.recorded < d.end }.count
        var parts: [String] = []
        if let r = routes.route(d) { parts.append(String(format: "%.1f miles", r.distance / 1609.344)) }
        parts.append(e == 0 ? "No events" : e == 1 ? "1 event" : "\(e) events")
        if saved > 0 { parts.append("\(saved) saved") }
        return parts.joined(separator: ", ")
    }
}

/// A drive as one line, with its events, saved parts and bookmarks.
struct Ribbon: View {
    let drive: Drive
    var position: TimeInterval?
    @EnvironmentObject private var saver: Saver
    @EnvironmentObject private var journal: Journal
    private var saved: [SaveJob] { saver.jobs.filter { $0.isDone && $0.edited != true && $0.recorded >= drive.start.addingTimeInterval(-1) && $0.recorded < drive.end } }
    var body: some View {
        GeometryReader { g in
            let w = g.size.width, k = w / max(1, drive.length), h = g.size.height * 0.58
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 3).fill(Color.raised).frame(height: h)
                if let p = position { RoundedRectangle(cornerRadius: 3).fill(Color.deepSky).frame(width: max(0, min(w, p * k)), height: h) }
                ForEach(saved) { j in Rectangle().fill(Color.sky).frame(width: max(3, j.seconds * k), height: h).offset(x: min(w - 3, max(0, j.recorded.timeIntervalSince(drive.start)) * k)) }
                ForEach(drive.marks) { m in RoundedRectangle(cornerRadius: 2).fill(Color.coral).frame(width: 5).offset(x: min(w - 5, m.start.timeIntervalSince(drive.start) * k)) }
                ForEach(journal.bookmarks(in: drive)) { b in Image(systemName: "bookmark.fill").font(.system(size: 13)).foregroundStyle(.white).offset(x: max(0, min(w - 10, b.time.timeIntervalSince(drive.start) * k - 5))) }
                if let p = position { RoundedRectangle(cornerRadius: 1).fill(.white).frame(width: 3).offset(x: min(w - 3, p * k)) }
            }
        }.accessibilityHidden(true)
    }
}

struct DayPicker: View {
    @Binding var day: Date?
    let days: Set<Date>
    @State private var pick = Date()
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(spacing: 12) {
            DatePicker("Day", selection: $pick, in: (days.min() ?? Date())...max(days.max() ?? Date(), Date()), displayedComponents: .date).datePickerStyle(.graphical)
            Text(days.contains(Calendar.current.startOfDay(for: pick)) ? "There are drives that day" : "No drives that day").foregroundStyle(Color.soft)
            Button("Show this day") { day = pick; dismiss() }.buttonStyle(Pill(fill: .sky, ink: .ink, height: 52, wide: true))
        }.padding(20).frame(maxHeight: .infinity).background(Color.night).onAppear { pick = day ?? days.max() ?? Date() }
    }
}

struct MarksScreen: View {
    let open: (Spot) -> Void
    @EnvironmentObject private var hub: Hub
    @EnvironmentObject private var journal: Journal
    @State private var words = ""
    @State private var editing: Bookmark?
    @State private var text = ""
    private var shown: [Bookmark] { words.isEmpty ? journal.bookmarks : journal.bookmarks.filter { $0.note.localizedCaseInsensitiveContains(words) } }
    var body: some View {
        List {
            ForEach(shown) { b in row(b) }.listRowBackground(Color.panel)
            if shown.isEmpty { Text(words.isEmpty ? "While watching a drive, open the menu at the top right and choose Bookmark this moment." : "No bookmarks match.").foregroundStyle(Color.soft).listRowBackground(Color.panel) }
        }
        .scrollContentBackground(.hidden).background(Color.night).navigationTitle("Bookmarks").navigationBarTitleDisplayMode(.inline).searchable(text: $words, prompt: "Search notes")
        .alert("Edit note", isPresented: Binding(get: { editing != nil }, set: { if !$0 { editing = nil } })) {
            TextField("Note", text: $text)
            Button("Save") { if let b = editing { journal.change(b, text) } }
            Button("Cancel", role: .cancel) {}
        }
    }
    private func row(_ b: Bookmark) -> some View {
        let d = hub.library.drive(containing: b.time)
        return Button { if let d = d { open(Spot(drive: d, at: b.time.timeIntervalSince(d.start))) } } label: {
            HStack(spacing: 14) {
                Image(systemName: "bookmark.fill").foregroundStyle(d == nil ? Color.soft : .sky)
                VStack(alignment: .leading, spacing: 2) {
                    Text(b.note.isEmpty ? "Bookmark" : b.note).font(.head(18, .semibold))
                    Text("\(Say.day(b.time)), \(Say.clock(b.time))" + (d == nil ? ". No longer on the card" : "")).font(.subheadline).foregroundStyle(Color.soft)
                }
            }.frame(minHeight: 48)
        }.buttonStyle(.plain)
        .swipeActions { Button("Delete", role: .destructive) { journal.remove(b) }; Button("Edit") { text = b.note; editing = b }.tint(.deepSky) }
    }
}

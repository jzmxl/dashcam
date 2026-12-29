import DashKit
import SwiftUI

/// Bookmarks and what was found in parking clips. Kept on this phone.
@MainActor final class Journal: ObservableObject {
    enum Seen: String, Codable { case person, movement, nothing }
    @Published private(set) var bookmarks: [Bookmark] = [] { didSet { store(bookmarks, "bookmarks") } }
    @Published private(set) var seen: [String: Seen] = [:] { didSet { store(seen, "seen") } }

    static let folder: URL = {
        let u = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Journal")
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true); return u
    }()
    private func store<T: Encodable>(_ v: T, _ n: String) { try? JSONEncoder().encode(v).write(to: Self.folder.appendingPathComponent(n + ".json"), options: .atomic) }
    private static func read<T: Decodable>(_ n: String) -> T? { (try? Data(contentsOf: folder.appendingPathComponent(n + ".json"))).flatMap { try? JSONDecoder().decode(T.self, from: $0) } }

    init() { bookmarks = Self.read("bookmarks") ?? []; seen = Self.read("seen") ?? [:] }

    func add(_ time: Date, _ note: String) { bookmarks.append(Bookmark(time: time, note: note)); bookmarks.sort { $0.time > $1.time } }
    func change(_ b: Bookmark, _ note: String) { if let i = bookmarks.firstIndex(where: { $0.id == b.id }) { bookmarks[i].note = note } }
    func remove(_ b: Bookmark) { bookmarks.removeAll { $0.id == b.id } }
    func bookmarks(in d: Drive) -> [Bookmark] { bookmarks.filter { $0.time >= d.start && $0.time < d.end } }
    func found(_ s: Shot, _ w: Seen) { seen[s.id] = w }
}

/// Everything the app shares, so Siri and the screens use the same connection.
@MainActor final class Engine {
    static let shared = Engine()
    let hub = Hub(), journal = Journal(), routes = Routes()
    let saver: Saver, backup: Backup, detective: Detective
    private init() {
        saver = Saver(hub: hub); backup = Backup(saver: saver); detective = Detective(hub: hub, journal: journal)
        hub.onList = { [unowned self] l in
            saver.autoSave(l); detective.look(l); Task { await routes.load(l.drives) }; Glance.update(hub)
        }
    }
    /// Which tab a shortcut asked for.
    let door = Door()
}
@MainActor final class Door: ObservableObject { @Published var tab = 0; @Published var spot: Spot? }

/// A moment in a drive to open.
struct Spot: Hashable { let drive: Drive; var at: TimeInterval = 0 }

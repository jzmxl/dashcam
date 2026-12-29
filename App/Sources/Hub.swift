import DashKit
import Security
import SwiftUI

enum Vault {
    private static func base(_ k: String) -> [String: Any] { [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "uk.co.jzmxl.dashcam", kSecAttrAccount as String: k] }
    static func read(_ k: String = "camera") -> String {
        #if DEBUG
        // Unsigned simulator builds have no Keychain.
        if Launch.value("-camera") != nil { return UserDefaults.standard.string(forKey: "vault." + k) ?? "" }
        #endif
        var q = base(k); q[kSecReturnData as String] = true
        var out: AnyObject?
        return SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess ? (out as? Data).map { String(decoding: $0, as: UTF8.self) } ?? "" : ""
    }
    static func write(_ s: String, _ k: String = "camera") {
        #if DEBUG
        if Launch.value("-camera") != nil { UserDefaults.standard.set(s, forKey: "vault." + k); return }
        #endif
        SecItemDelete(base(k) as CFDictionary)
        guard !s.isEmpty else { return }
        var q = base(k); q[kSecValueData as String] = Data(s.utf8); q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(q as CFDictionary, nil)
    }
}

/// The connection to the camera and what's on it.
@MainActor final class Hub: ObservableObject {
    enum Link: Equatable { case looking, away, needsPairing, pairing(Bool), ready }
    @Published private(set) var link = Link.looking
    @Published private(set) var library = Library()
    @Published private(set) var loading = false
    @Published private(set) var speed = 0.0
    @Published private(set) var card: Camera.Card?
    @Published var problem: String?
    @Published private(set) var fastMode = false
    /// Something about the camera worth interrupting for, such as recording having stopped.
    @Published private(set) var alarm: String?
    /// Whether this camera keeps small copies that play at once. Nil until one has been looked for.
    @Published private(set) var previews: Bool?
    /// Told about the card's contents after each look.
    var onList: ((Library) -> Void)?
    private var previewMisses = 0
    private var lastHealth = Date.distantPast
    @Published private var seen: Set<String>
    @Published private var hidden: Set<String>

    let camera: Camera
    let traffic = Traffic()
    private var readers: [String: ClipReader] = [:]
    private var loop: Task<Void, Never>?, pairing: Task<Void, Never>?
    private var clock: TimeInterval = 0
    private var misses = 0
    private var listed = Date.distantPast
    static let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
    static let blocks = caches.appendingPathComponent("Blocks")
    static let thumbs = caches.appendingPathComponent("Thumbs")
    static let index = caches.appendingPathComponent("list.json")
    private let store = UserDefaults.standard

    /// Speed to plan with: what was last measured, or this camera's usual 3 MB/s.
    var planningSpeed: Double { let s = store.double(forKey: "speed"); return s > 200_000 ? s : 3_000_000 }
    var lanes: Int { let n = store.integer(forKey: "lanes"); return n > 0 ? n : 3 }
    func measured(_ speed: Double, lanes: Int) { store.set(speed, forKey: "speed"); store.set(lanes, forKey: "lanes") }

    init() {
        seen = Set(store.stringArray(forKey: "seen") ?? []); hidden = Set(store.stringArray(forKey: "hidden") ?? [])
        #if DEBUG
        if let a = Launch.value("-camera")?.split(separator: ":"), a.count == 3 {
            camera = Camera(host: String(a[0]), httpPort: Int(a[1])!, rtspPort: Int(a[2])!, token: Vault.read()) { Vault.write($0) }
        } else { camera = Camera(token: Vault.read()) { Vault.write($0) } }
        #else
        camera = Camera(token: Vault.read()) { Vault.write($0) }
        #endif
        if let d = try? Data(contentsOf: Self.index), let f = try? JSONDecoder().decode([CamFile].self, from: d) { library = Library(files: f) }
        Task.detached(priority: .background) { ClipReader.clear(Hub.blocks, keeping: 4_000_000_000) }
    }

    func start() {
        guard loop == nil else { return }
        loop = Task { while !Task.isCancelled { await beat(); try? await Task.sleep(nanoseconds: link == .ready ? 4_000_000_000 : 2_000_000_000) } }
    }
    func rest() { loop?.cancel(); loop = nil; if fastMode { let c = camera; fastMode = false; Task { try? await c.setFastMode(false) } } }

    private func beat() async {
        if case .pairing = link { return }
        do {
            guard !(await camera.token.isEmpty) else {
                link = await camera.isThere() ? .needsPairing : .away
                return
            }
            try await camera.register()
            misses = 0
            if link != .ready {
                link = .ready; clock = await camera.clockOffset(); card = await camera.card()
                await refresh()
            } else if Date().timeIntervalSince(listed) > 90, await traffic.speed() == 0 { await refresh() }
        } catch CameraError.notPaired { link = .needsPairing } catch {
            misses += 1
            if misses > 1 || link != .ready { link = .away }
        }
        if link == .ready, Date().timeIntervalSince(lastHealth) > 30 { lastHealth = Date(); await health() }
        let s = await traffic.speed(); if abs(s - speed) > 50_000 || s == 0 { speed = s }
    }

    private func health() async {
        card = await camera.card() ?? card
        let going = await camera.isRecording()
        if let c = card, c.trouble { alarm = "The camera reports a problem with its memory card (\(c.state)). It may not be recording." }
        else if going == false, !fastMode { alarm = "The camera says it isn't recording." }
        else { alarm = nil }
    }
    func syncClock() async throws { try await camera.syncClock(); clock = await camera.clockOffset() }
    var clockError: TimeInterval { clock }

    func delete(_ files: [CamFile]) async {
        do { for f in files { try await camera.delete(f) }; problem = nil } catch { problem = "The camera didn't delete it. \(error.localizedDescription)" }
        await refresh()
    }

    func pair() {
        link = .pairing(false); problem = nil
        pairing = Task {
            do {
                try await camera.pair { Task { @MainActor in if case .pairing = self.link { self.link = .pairing(true) } } }
                link = .looking; await beat()
            } catch is CancellationError { link = .needsPairing } catch { problem = error.localizedDescription; link = .needsPairing }
        }
    }
    func stopPairing() { pairing?.cancel() }
    func forget() { let c = camera; Vault.write(""); Task { _ = c; await self.camera.forget(); self.link = .looking } }

    func refresh() async {
        guard link == .ready, !loading else { return }
        loading = true; defer { loading = false }
        do {
            let first = library.drives.isEmpty
            let f = try await camera.files { part in if first { Task { @MainActor in if self.library.drives.isEmpty { self.library = Library(files: part) } } } }
            library = Library(files: f); listed = Date(); problem = nil; onList?(library)
            try? JSONEncoder().encode(f).write(to: Self.index)
        } catch is CancellationError {} catch { problem = error.localizedDescription }
    }

    func reader(_ f: CamFile) async throws -> ClipReader {
        let size = try await camera.size(f), key = "\(f.name).\(size)"
        if let r = readers[key] { return r }
        let c = camera
        let r = try ClipReader(folder: Self.blocks, name: f.name, size: size, traffic: traffic) { try await c.bytes(f.path, $0).data }
        if readers.count > 24 { readers.removeAll() }
        readers[key] = r
        return r
    }

    /// For watching: the camera's small copy when it keeps one, otherwise the full recording.
    func viewer(_ f: CamFile, full: Bool = false) async throws -> ClipReader {
        if full || previews == false { return try await reader(f) }
        let key = "small.\(f.name)"
        if let r = readers[key] { return r }
        guard let size = await camera.previewSize(f) else {
            previewMisses += 1
            if previews == nil, previewMisses >= 3, link == .ready { previews = false }
            return try await reader(f)
        }
        previews = true
        let c = camera, r = try ClipReader(folder: Self.blocks, name: key, size: size, traffic: traffic) { try await c.bytes(f.previewPath, $0).data }
        readers[key] = r
        return r
    }

    func setFastMode(_ on: Bool) { Task { do { try await camera.setFastMode(on); fastMode = on } catch { fastMode = false; problem = error.localizedDescription } } }

    /// The camera's own idea of now, which is what its file names use.
    var cameraNow: Date { Date().addingTimeInterval(clock) }

    var events: [Shot] { library.events.filter { !hidden.contains($0.id) } }
    func isNew(_ s: Shot) -> Bool { !seen.contains(s.id) }
    func markSeen(_ s: Shot) { seen.insert(s.id); store.set(Array(seen), forKey: "seen") }
    func hide(_ s: Shot) { hidden.insert(s.id); store.set(Array(hidden), forKey: "hidden") }
    func unhideAll() { hidden = []; store.set([String](), forKey: "hidden") }
    var hiddenCount: Int { hidden.count }
}

/// The little pictures, a few at a time, kept on the phone.
actor Pictures {
    static let shared = Pictures()
    private let memory = NSCache<NSString, UIImage>()
    private var busy = 0
    func get(_ f: CamFile, _ camera: Camera) async -> UIImage? {
        if let i = memory.object(forKey: f.name as NSString) { return i }
        let u = Hub.thumbs.appendingPathComponent(f.name + ".jpg")
        if let d = try? Data(contentsOf: u), let i = UIImage(data: d) { memory.setObject(i, forKey: f.name as NSString); return i }
        while busy >= 3 { do { try await Task.sleep(nanoseconds: 80_000_000) } catch { return nil } }
        busy += 1; defer { busy -= 1 }
        guard let d = try? await camera.thumbnail(f), let i = UIImage(data: d) else { return nil }
        try? FileManager.default.createDirectory(at: Hub.thumbs, withIntermediateDirectories: true); try? d.write(to: u)
        memory.setObject(i, forKey: f.name as NSString)
        return i
    }
}
struct Picture: View {
    let file: CamFile?
    @EnvironmentObject private var hub: Hub
    @State private var image: (name: String, image: UIImage)?
    var body: some View {
        Color.raised.overlay { if let i = image, i.name == file?.name { Image(uiImage: i.image).resizable().scaledToFill() } else { Image(systemName: "video").foregroundStyle(Color.soft.opacity(0.5)) } }
            .clipped().accessibilityHidden(true)
            .task(id: "\(file?.name ?? "")\(hub.link == .ready)") { if let f = file, image?.name != f.name, let i = await Pictures.shared.get(f, hub.camera) { image = (f.name, i) } }
    }
}

enum Launch {
    static func value(_ k: String) -> String? { let a = ProcessInfo.processInfo.arguments; return a.firstIndex(of: k).flatMap { a.indices.contains($0 + 1) ? a[$0 + 1] : nil } }
}

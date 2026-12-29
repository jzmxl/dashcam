import AVFoundation
import DashKit
import SwiftUI

/// Feeds the iPhone's player from the block cache, so it can start before the clip has arrived.
final class ClipFeed: NSObject, AVAssetResourceLoaderDelegate {
    let reader: ClipReader, asset: AVURLAsset
    private let queue = DispatchQueue(label: "feed")
    private var tasks: [ObjectIdentifier: Task<Void, Never>] = [:]

    init(_ reader: ClipReader, name: String) {
        self.reader = reader
        asset = AVURLAsset(url: URL(string: "dash://clip/\(name.replacingOccurrences(of: ".MP4", with: ".mp4"))")!)
        super.init()
        asset.resourceLoader.setDelegate(self, queue: queue)
    }
    func resourceLoader(_ l: AVAssetResourceLoader, shouldWaitForLoadingOfRequestedResource r: AVAssetResourceLoadingRequest) -> Bool {
        let id = ObjectIdentifier(r), reader = reader
        tasks[id] = Task { [weak self] in
            do {
                _ = try await reader.index()
                if let i = r.contentInformationRequest { i.contentType = AVFileType.mp4.rawValue; i.contentLength = reader.size; i.isByteRangeAccessSupported = true }
                if let d = r.dataRequest {
                    var at = d.requestedOffset
                    let end = d.requestsAllDataToEndOfResource ? reader.size : min(reader.size, d.requestedOffset + Int64(d.requestedLength))
                    while at < end {
                        try Task.checkCancellation()
                        let to = min(end, (at / ClipReader.block + 1) * ClipReader.block)
                        let data = try await reader.read(at..<to)
                        try Task.checkCancellation()
                        d.respond(with: data); at = to
                    }
                }
                r.finishLoading()
            } catch { if !r.isCancelled { r.finishLoading(with: error) } }
            self?.queue.async { self?.tasks[id] = nil }
        }
        return true
    }
    func resourceLoader(_ l: AVAssetResourceLoader, didCancel r: AVAssetResourceLoadingRequest) { tasks.removeValue(forKey: ObjectIdentifier(r))?.cancel() }
    func stop() { queue.async { self.tasks.values.forEach { $0.cancel() }; self.tasks = [:] } }
}

/// Plays a whole drive as if it were one video.
@MainActor final class DrivePlayer: ObservableObject {
    @Published private(set) var position: TimeInterval = 0
    @Published private(set) var playing = false
    @Published private(set) var waiting = true
    @Published private(set) var problem: String?
    @Published private(set) var side = Side.front
    @Published var rate: Float = 1 { didSet { if playing { player.rate = rate } } }
    let drive: Drive
    let player = AVPlayer()
    private let hub: Hub
    private var index = -1
    private var feed: ClipFeed?
    private var next: (Int, Side, ClipFeed)?
    private var watch: Any?
    private var loading: Task<Void, Never>?
    private var bag: [NSObjectProtocol] = []
    private var seeking = false
    private var preparing: String?
    private var kvo: [NSKeyValueObservation] = []

    init(_ drive: Drive, hub: Hub) {
        self.drive = drive; self.hub = hub
        if drive.shots[0].front == nil { side = .rear }
        player.automaticallyWaitsToMinimizeStalling = true
        watch = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 10), queue: .main) { [weak self] t in MainActor.assumeIsolated { self?.tick(t.seconds) } }
        bag.append(NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: .main) { [weak self] n in
            MainActor.assumeIsolated { guard let s = self, n.object as? AVPlayerItem === s.player.currentItem else { return }; s.advance() }
        })
        kvo.append(player.observe(\.timeControlStatus) { [weak self] p, _ in DispatchQueue.main.async { guard let s = self else { return }; s.waiting = s.feed == nil || (s.playing && p.timeControlStatus != .playing) } })
    }
    func close() {
        loading?.cancel(); player.pause(); player.replaceCurrentItem(with: nil); feed?.stop(); next?.2.stop()
        if let w = watch { player.removeTimeObserver(w); watch = nil }
        bag.forEach(NotificationCenter.default.removeObserver); bag = []; kvo = []
    }

    var moment: Date { drive.start.addingTimeInterval(position) }
    private func tick(_ t: Double) {
        guard index >= 0, !seeking, loading == nil, t.isFinite else { return }
        position = drive.position(of: index, offset: t)
        if t > 5 { prepareNext() }
    }
    private func prepareNext() {
        let n = index + 1
        guard n < drive.shots.count, next?.0 != n || next?.1 != side, let f = drive.shots[n].file(side) ?? drive.shots[n].file(side == .front ? .rear : .front) else { return }
        guard preparing != "\(n)\(side)" else { return }
        preparing = "\(n)\(side)"
        next?.2.stop(); next = nil
        let side = side
        Task {
            guard let r = try? await hub.reader(f), (try? await r.index()) != nil else { return }
            guard n == index + 1, side == self.side else { return }
            next = (n, side, ClipFeed(r, name: f.name))
            try? await r.fill([0..<6_000_000])
        }
    }
    private func advance() { index + 1 < drive.shots.count ? open(index + 1, 0) : pause() }

    func toggle() { playing ? pause() : play() }
    func play() {
        playing = true; try? AVAudioSession.sharedInstance().setCategory(.playback); try? AVAudioSession.sharedInstance().setActive(true)
        if index < 0 || problem != nil { let p = drive.locate(position); open(p.index, p.offset) } else { player.rate = rate }
    }
    func pause() { playing = false; waiting = feed == nil && loading != nil; player.pause() }

    /// Quick while dragging, exact when let go.
    func seek(_ t: TimeInterval, exact: Bool = true) {
        let t = max(0, min(t, drive.length - 0.2)); position = t
        let p = drive.locate(t)
        guard p.index == index, feed != nil, loading == nil else { if exact { open(p.index, p.offset) }; return }
        if seeking && !exact { return }
        seeking = true
        let slack = exact ? CMTime.zero : CMTime(seconds: 1, preferredTimescale: 600)
        player.seek(to: CMTime(seconds: p.offset, preferredTimescale: 600), toleranceBefore: slack, toleranceAfter: slack) { [weak self] _ in DispatchQueue.main.async { self?.seeking = false } }
    }
    func show(_ s: Side) {
        guard s != side else { return }
        side = s; next?.2.stop(); next = nil
        let p = drive.locate(position); open(p.index, p.offset)
    }

    private func open(_ i: Int, _ offset: TimeInterval) {
        loading?.cancel(); problem = nil; waiting = true; index = i; preparing = nil
        guard let f = drive.shots[i].file(side) else { problem = side == .rear ? "No rear recording for this minute." : "No front recording for this minute."; waiting = false; player.replaceCurrentItem(with: nil); return }
        let ready = next.flatMap { $0.0 == i && $0.1 == side ? $0.2 : nil }; next = nil
        loading = Task {
            do {
                let fd: ClipFeed
                if let r = ready { fd = r } else { let r = try await hub.reader(f); _ = try await r.index(); fd = ClipFeed(r, name: f.name) }
                try Task.checkCancellation()
                feed?.stop(); feed = fd
                let item = AVPlayerItem(asset: fd.asset); item.preferredForwardBufferDuration = 20
                player.replaceCurrentItem(with: item)
                if offset > 0.05 { await item.seek(to: CMTime(seconds: offset, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) }
                try Task.checkCancellation()
                loading = nil
                if playing { player.rate = rate } else { waiting = false }
            } catch {
                guard !Task.isCancelled else { return }
                loading = nil; waiting = false; playing = false; feed = nil; player.replaceCurrentItem(with: nil)
                problem = (error as? CameraError)?.errorDescription ?? error.localizedDescription
            }
        }
    }
}

/// Front and rear of one event, side by side in time.
@MainActor final class PairPlayer: ObservableObject {
    @Published private(set) var position = 0.0
    @Published private(set) var length = 30.0
    @Published private(set) var playing = false
    @Published private(set) var opening = true
    @Published private(set) var problem: String?
    @Published var slow = false { didSet { if playing { play() } } }
    let shot: Shot, players: [Side: AVPlayer]
    private let hub: Hub
    private var feeds: [ClipFeed] = []
    private var watch: Any?
    private var seeking = false
    private var task: Task<Void, Never>?
    private var lead: AVPlayer { players[shot.front == nil ? .rear : .front]! }

    init(_ shot: Shot, hub: Hub) {
        self.shot = shot; self.hub = hub
        players = Dictionary(uniqueKeysWithValues: Side.allCases.filter { shot.file($0) != nil }.map { ($0, AVPlayer()) })
        players[.rear].map { $0.isMuted = shot.front != nil }
        watch = lead.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 10), queue: .main) { [weak self] t in MainActor.assumeIsolated { self?.tick(t.seconds) } }
    }
    func start() {
        guard task == nil, feeds.isEmpty else { return }
        opening = true; problem = nil
        task = Task {
            defer { task = nil; opening = false }
            // The rear file is smaller, so it opens first and there's something to see sooner.
            for s in [Side.rear, .front] {
                guard let f = shot.file(s), let p = players[s] else { continue }
                do {
                    let r = try await hub.reader(f), m = try await r.index(), d = ClipFeed(r, name: f.name)
                    feeds.append(d); length = max(s == .front || shot.front == nil ? m.duration : length, 1)
                    p.replaceCurrentItem(with: AVPlayerItem(asset: d.asset))
                } catch { if !(error is CancellationError) { problem = error.localizedDescription } }
            }
            hub.markSeen(shot)
            if feeds.isEmpty == false, problem == nil { play() }
        }
    }
    func close() { task?.cancel(); players.values.forEach { $0.pause(); $0.replaceCurrentItem(with: nil) }; feeds.forEach { $0.stop() }; if let w = watch { lead.removeTimeObserver(w); watch = nil } }
    private func tick(_ t: Double) {
        guard !seeking, t.isFinite else { return }
        position = t
        if t >= length - 0.15 { pause(); return }
        // If the two drift apart while loading, bring the rear back in line.
        if playing, let r = players[.rear], r !== lead, lead.timeControlStatus == .playing, abs(r.currentTime().seconds - t) > 0.3 { r.seek(to: CMTime(seconds: t + 0.05, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) }
    }
    func toggle() { if playing { pause() } else { if position >= length - 0.3 { seek(0) }; play() } }
    func play() { try? AVAudioSession.sharedInstance().setCategory(.playback); playing = true; players.values.forEach { $0.rate = slow ? 0.25 : 1 } }
    func pause() { playing = false; players.values.forEach { $0.pause() } }
    func step(_ n: Int) { pause(); players.values.forEach { $0.currentItem?.step(byCount: n) }; position = lead.currentTime().seconds }
    func seek(_ t: Double, exact: Bool = true) {
        position = t; if seeking && !exact { return }
        seeking = true
        let c = CMTime(seconds: t, preferredTimescale: 600), slack = exact ? CMTime.zero : CMTime(seconds: 1, preferredTimescale: 600)
        for p in players.values where p !== lead { p.seek(to: c, toleranceBefore: slack, toleranceAfter: slack) }
        lead.seek(to: c, toleranceBefore: slack, toleranceAfter: slack) { [weak self] _ in DispatchQueue.main.async { self?.seeking = false } }
    }
}

struct Screen: UIViewRepresentable {
    let player: AVPlayer
    final class V: UIView { override class var layerClass: AnyClass { AVPlayerLayer.self }; var l: AVPlayerLayer { layer as! AVPlayerLayer } }
    func makeUIView(context: Context) -> V { let v = V(); v.l.player = player; v.l.videoGravity = .resizeAspect; v.backgroundColor = .black; return v }
    func updateUIView(_ v: V, context: Context) { if v.l.player !== player { v.l.player = player } }
}

/// Still pictures for the cutter.
@MainActor final class Strip: ObservableObject {
    @Published private(set) var frames: [Int: UIImage] = [:]
    private var task: Task<Void, Never>?
    private var key = ""
    func load(_ drive: Drive, side: Side, times: [TimeInterval], hub: Hub) {
        let k = "\(side.rawValue)\(Int(times.first ?? 0))"
        guard k != key else { return }
        key = k; task?.cancel(); frames = [:]
        task = Task {
            try? await Task.sleep(nanoseconds: 700_000_000)
            for (n, t) in times.enumerated() where t >= 0 && t < drive.length {
                guard !Task.isCancelled else { return }
                let p = drive.locate(t)
                guard let f = drive.shots[p.index].file(side), let r = try? await hub.reader(f), (try? await r.index()) != nil else { continue }
                let feed = ClipFeed(r, name: f.name), g = AVAssetImageGenerator(asset: feed.asset)
                g.maximumSize = CGSize(width: 240, height: 240)
                g.requestedTimeToleranceBefore = CMTime(seconds: 2, preferredTimescale: 600); g.requestedTimeToleranceAfter = CMTime(seconds: 2, preferredTimescale: 600)
                if let i = try? await g.image(at: CMTime(seconds: p.offset, preferredTimescale: 600)).image, !Task.isCancelled { frames[n] = UIImage(cgImage: i) }
                feed.stop()
            }
        }
    }
    func stop() { task?.cancel(); key = "" }
}

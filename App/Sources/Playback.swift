import AVFoundation
import AVKit
import CoreImage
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
    /// Off plays the camera's small copy when there is one.
    @Published var full = false { didSet { if full != oldValue { reopen() } } }
    @Published var bright = false { didSet { Task { await light() } } }
    @Published var skipStops = false
    @Published private(set) var skimming: UIImage?
    /// Stretches where the car stood still.
    var stops: [DateInterval] = []
    private var skim: Task<Void, Never>?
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
        skim?.cancel(); loading?.cancel(); player.pause(); player.replaceCurrentItem(with: nil); feed?.stop(); next?.2.stop()
        if let w = watch { player.removeTimeObserver(w); watch = nil }
        bag.forEach(NotificationCenter.default.removeObserver); bag = []; kvo = []
    }

    var moment: Date { drive.start.addingTimeInterval(position) }
    /// The position at this very instant, finer than the ten updates a second.
    var live: TimeInterval {
        guard index >= 0, !seeking, loading == nil, feed != nil else { return position }
        let t = player.currentTime().seconds
        return t.isFinite ? drive.position(of: index, offset: t + drive.shots[index].lag(side)) : position
    }
    private func tick(_ t: Double) {
        guard index >= 0, !seeking, loading == nil, t.isFinite else { return }
        position = drive.position(of: index, offset: t + drive.shots[index].lag(side))
        if t > 5 { prepareNext() }
        if skipStops, playing, let s = stops.first(where: { $0.start <= moment && $0.end > moment.addingTimeInterval(4) }) { seek(s.end.timeIntervalSince(drive.start)) }
    }
    private func prepareNext() {
        let n = index + 1
        guard n < drive.shots.count, next?.0 != n || next?.1 != side, let f = drive.shots[n].file(side) ?? drive.shots[n].file(side == .front ? .rear : .front) else { return }
        guard preparing != "\(n)\(side)" else { return }
        preparing = "\(n)\(side)"
        next?.2.stop(); next = nil
        let side = side
        Task {
            guard let r = try? await hub.viewer(f, full: full), (try? await r.index()) != nil else { return }
            guard n == index + 1, side == self.side else { return }
            next = (n, side, ClipFeed(r, name: f.name))
            try? await r.fill([0..<6_000_000])
        }
    }
    private func advance() { index + 1 < drive.shots.count ? open(index + 1, 0) : pause() }

    private func reopen() { next?.2.stop(); next = nil; preparing = nil; guard index >= 0 else { return }; let p = drive.locate(position); open(p.index, p.offset) }
    private func light() async {
        guard let i = player.currentItem else { return }
        guard bright else { i.videoComposition = nil; return }
        _ = try? await i.asset.loadTracks(withMediaType: .video)
        if bright, i === player.currentItem { i.videoComposition = AVMutableVideoComposition(asset: i.asset) { r in r.finish(with: Light.up(r.sourceImage).cropped(to: r.sourceImage.extent), context: nil) } }
    }

    /// Runs through the drive on whole frames only, which is far less to fetch than playing it fast.
    func startSkim(_ frames: Frames, step: TimeInterval = 4) {
        pause(); skim?.cancel()
        skim = Task {
            var t = position
            var ready: [(TimeInterval, Task<UIImage?, Never>)] = []
            @MainActor func want() {
                while ready.count < 4, t < drive.length {
                    let at = t, side = side, full = full
                    ready.append((at, Task { @MainActor in await frames.image(drive, side, at, width: 1280, full: full) }))
                    t += step
                    let moment = drive.start.addingTimeInterval(t)
                    if skipStops, let s = stops.first(where: { $0.contains(moment) }) { t = s.end.timeIntervalSince(drive.start) + 1 }
                }
            }
            want()
            while !ready.isEmpty, !Task.isCancelled {
                let (at, job) = ready.removeFirst(); want()
                let began = Date()
                if let i = await job.value, !Task.isCancelled { skimming = i; position = at }
                let left = 0.16 + began.timeIntervalSinceNow; if left > 0 { try? await Task.sleep(nanoseconds: UInt64(left * 1e9)) }
            }
            ready.forEach { $0.1.cancel() }
            if !Task.isCancelled { stopSkim() }
        }
    }
    func stopSkim() { skim?.cancel(); skim = nil; guard skimming != nil else { return }; skimming = nil; seek(position) }

    func toggle() { if skimming != nil { stopSkim(); return }; playing ? pause() : play() }
    func play() {
        playing = true; try? AVAudioSession.sharedInstance().setCategory(.playback); try? AVAudioSession.sharedInstance().setActive(true)
        if index < 0 || problem != nil { let p = drive.locate(position); open(p.index, p.offset) } else { player.rate = rate }
    }
    func pause() { playing = false; waiting = feed == nil && loading != nil; player.pause() }

    /// Quick while dragging, exact when let go.
    func seek(_ t: TimeInterval, exact: Bool = true) {
        if skimming != nil { skim?.cancel(); skim = nil; skimming = nil }
        let t = max(0, min(t, drive.length - 0.2)); position = t
        let p = drive.locate(t)
        guard p.index == index, feed != nil, loading == nil else { if exact { open(p.index, p.offset) }; return }
        if seeking && !exact { return }
        seeking = true
        let slack = exact ? CMTime.zero : CMTime(seconds: 1, preferredTimescale: 600)
        player.seek(to: CMTime(seconds: max(0, p.offset - drive.shots[index].lag(side)), preferredTimescale: 600), toleranceBefore: slack, toleranceAfter: slack) { [weak self] _ in DispatchQueue.main.async { self?.seeking = false } }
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
                if let r = ready { fd = r } else { let r = try await hub.viewer(f, full: full); _ = try await r.index(); fd = ClipFeed(r, name: f.name) }
                try Task.checkCancellation()
                feed?.stop(); feed = fd
                let item = AVPlayerItem(asset: fd.asset); item.preferredForwardBufferDuration = 20
                player.replaceCurrentItem(with: item)
                if bright { await light() }
                let offset = offset - drive.shots[i].lag(side)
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
    /// How much later the rear file starts.
    private var behind: Double { shot.lag(.rear) }
    @Published var bright = false { didSet { light() } }
    private func light() {
        for p in players.values { guard let i = p.currentItem else { continue }
            i.videoComposition = bright ? AVMutableVideoComposition(asset: i.asset) { r in r.finish(with: Light.up(r.sourceImage).cropped(to: r.sourceImage.extent), context: nil) } : nil }
    }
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
                    let r = try await hub.viewer(f), m = try await r.index(), d = ClipFeed(r, name: f.name)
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
        if playing, let r = players[.rear], r !== lead, lead.timeControlStatus == .playing, t > behind, abs(r.currentTime().seconds - (t - behind)) > 0.3 { r.seek(to: CMTime(seconds: t - behind + 0.05, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) }
    }
    func toggle() { if playing { pause() } else { if position >= length - 0.3 { seek(0) }; play() } }
    func play() { try? AVAudioSession.sharedInstance().setCategory(.playback); playing = true; players.values.forEach { $0.rate = slow ? 0.25 : 1 } }
    func pause() { playing = false; players.values.forEach { $0.pause() } }
    func step(_ n: Int) { pause(); players.values.forEach { $0.currentItem?.step(byCount: n) }; position = lead.currentTime().seconds }
    func seek(_ t: Double, exact: Bool = true) {
        position = t; if seeking && !exact { return }
        seeking = true
        let c = CMTime(seconds: t, preferredTimescale: 600), other = CMTime(seconds: max(0, t - behind), preferredTimescale: 600), slack = exact ? CMTime.zero : CMTime(seconds: 1, preferredTimescale: 600)
        for p in players.values where p !== lead { p.seek(to: other, toleranceBefore: slack, toleranceAfter: slack) }
        lead.seek(to: c, toleranceBefore: slack, toleranceAfter: slack) { [weak self] _ in DispatchQueue.main.async { self?.seeking = false } }
    }
}

struct Screen: UIViewRepresentable {
    let player: AVPlayer
    var floating: Floating?
    final class V: UIView { override class var layerClass: AnyClass { AVPlayerLayer.self }; var l: AVPlayerLayer { layer as! AVPlayerLayer } }
    func makeUIView(context: Context) -> V { let v = V(); v.l.player = player; v.l.videoGravity = .resizeAspect; v.backgroundColor = .black; floating?.attach(v.l); return v }
    func updateUIView(_ v: V, context: Context) { if v.l.player !== player { v.l.player = player } }
}

enum Light {
    /// Lifts the dark parts of a night picture without washing out the lights.
    static func up(_ i: CIImage) -> CIImage {
        i.applyingFilter("CIHighlightShadowAdjust", parameters: ["inputShadowAmount": 0.9, "inputHighlightAmount": 0.9]).applyingFilter("CIGammaAdjust", parameters: ["inputPower": 0.62]).applyingFilter("CIColorControls", parameters: ["inputSaturation": 1.08, "inputContrast": 1.04])
    }
}

/// Still pictures from anywhere in a drive.
@MainActor final class Frames {
    private let hub: Hub
    private var makers: [(key: String, feed: ClipFeed, maker: AVAssetImageGenerator)] = []
    init(_ hub: Hub) { self.hub = hub }

    private func maker(_ f: CamFile, full: Bool) async throws -> AVAssetImageGenerator {
        let key = "\(f.name)\(full)"
        if let m = makers.first(where: { $0.key == key }) { return m.maker }
        let r = try await hub.viewer(f, full: full); _ = try await r.index()
        if let m = makers.first(where: { $0.key == key }) { return m.maker }
        let feed = ClipFeed(r, name: f.name), g = AVAssetImageGenerator(asset: feed.asset)
        g.appliesPreferredTrackTransform = true
        makers.append((key, feed, g)); if makers.count > 4 { makers.removeFirst().feed.stop() }
        return g
    }
    /// Quick pictures land on the nearest whole frame. Exact ones are the very frame.
    func image(_ f: CamFile, at t: TimeInterval, width: CGFloat, full: Bool, exact: Bool = false) async -> UIImage? {
        guard let g = try? await maker(f, full: full) else { return nil }
        g.maximumSize = CGSize(width: width, height: width)
        let slack = exact ? CMTime.zero : CMTime(seconds: 2, preferredTimescale: 600)
        g.requestedTimeToleranceBefore = slack; g.requestedTimeToleranceAfter = slack
        return (try? await g.image(at: CMTime(seconds: max(0, t), preferredTimescale: 600)).image).map { UIImage(cgImage: $0) }
    }
    func image(_ d: Drive, _ side: Side, _ t: TimeInterval, width: CGFloat, full: Bool = false, exact: Bool = false) async -> UIImage? {
        let p = d.locate(t); guard let f = d.shots[p.index].file(side) else { return nil }
        return await image(f, at: p.offset - d.shots[p.index].lag(side), width: width, full: full, exact: exact)
    }
    func stop() { makers.forEach { $0.feed.stop() }; makers = [] }
}

/// Still pictures for the cutter.
@MainActor final class Strip: ObservableObject {
    @Published private(set) var frames: [Int: UIImage] = [:]
    private var task: Task<Void, Never>?
    private var key = ""
    func load(_ drive: Drive, side: Side, times: [TimeInterval], from: Frames) {
        let k = "\(side.rawValue)\(Int(times.first ?? 0))"
        guard k != key else { return }
        key = k; task?.cancel(); frames = [:]
        task = Task {
            try? await Task.sleep(nanoseconds: 700_000_000)
            for (n, t) in times.enumerated() where t >= 0 && t < drive.length {
                guard !Task.isCancelled else { return }
                if let i = await from.image(drive, side, t, width: 240), !Task.isCancelled { frames[n] = i }
            }
        }
    }
    func stop() { task?.cancel(); key = "" }
}

/// Picture in picture for the drive player.
@MainActor final class Floating: ObservableObject {
    private var c: AVPictureInPictureController?
    func attach(_ l: AVPlayerLayer) { if c?.playerLayer !== l, AVPictureInPictureController.isPictureInPictureSupported() { c = AVPictureInPictureController(playerLayer: l) } }
    var possible: Bool { AVPictureInPictureController.isPictureInPictureSupported() }
    func start() { c?.startPictureInPicture() }
}

/// Pinch to zoom, drag to look around, double tap to go back.
struct Zoomable<Content: View>: View {
    @Binding var zoomed: Bool
    var tap: () -> Void = {}
    @ViewBuilder var content: () -> Content
    @State private var scale: CGFloat = 1
    @State private var held: CGFloat = 1
    @State private var move = CGSize.zero
    @State private var heldMove = CGSize.zero
    var body: some View {
        GeometryReader { g in
            content().frame(width: g.size.width, height: g.size.height).scaleEffect(scale).offset(move)
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { withAnimation(.easeOut(duration: 0.2)) { scale == 1 ? set(2.5, .zero, g.size) : set(1, .zero, g.size) } }
                .onTapGesture { tap() }
                .gesture(MagnificationGesture().onChanged { set(held * $0, heldMove, g.size, hold: false) }.onEnded { _ in set(scale, move, g.size) })
                .simultaneousGesture(DragGesture(minimumDistance: scale > 1 ? 4 : 10_000).onChanged { v in set(scale, CGSize(width: heldMove.width + v.translation.width, height: heldMove.height + v.translation.height), g.size, hold: false) }.onEnded { _ in set(scale, move, g.size) })
        }.clipped()
        .onAppear { if Launch.value("-zoom") != nil { scale = 3; held = 3; zoomed = true } }
        .accessibilityAction(named: "Zoom in") { scale = min(8, scale * 1.5); held = scale; zoomed = true }.accessibilityAction(named: "Zoom out") { scale = 1; held = 1; move = .zero; heldMove = .zero; zoomed = false }
    }
    private func set(_ s: CGFloat, _ m: CGSize, _ size: CGSize, hold: Bool = true) {
        scale = max(1, min(8, s))
        let x = size.width * (scale - 1) / 2, y = size.height * (scale - 1) / 2
        move = CGSize(width: max(-x, min(x, m.width)), height: max(-y, min(y, m.height)))
        if hold { held = scale; heldMove = move }
        if zoomed != (scale > 1) { zoomed = scale > 1 }
    }
}

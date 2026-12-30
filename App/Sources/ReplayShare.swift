import AVFoundation
import DashKit
import SwiftUI

/// Waits for the screen to draw a number of times.
@MainActor private final class Beat: NSObject {
    private var left: Int, done: CheckedContinuation<Void, Never>?, link: CADisplayLink?
    private init(_ n: Int, _ c: CheckedContinuation<Void, Never>) { left = n; done = c; super.init(); let l = CADisplayLink(target: self, selector: #selector(hit)); l.add(to: .main, forMode: .common); link = l }
    @objc private func hit() { left -= 1; if left <= 0 { link?.invalidate(); link = nil; done?.resume(); done = nil } }
    static func wait(_ n: Int) async { await withCheckedContinuation { c in _ = Beat(n, c) } }
}

/// One picture of the shared video: the look on screen, laid out upright.
final class ShareCanvas: UIView {
    static let size = CGSize(width: 270, height: 480)
    let stage = ReplayStage()
    let clip = UIImageView()
    private let speed = UILabel(), unit = UILabel(), state = UILabel(), charge = UILabel(), strip = UIView()
    private var look = ReplayLook.chase

    override init(frame: CGRect) {
        super.init(frame: CGRect(origin: .zero, size: Self.size))
        backgroundColor = UIColor(Color.night); clipsToBounds = true; isUserInteractionEnabled = false
        clip.contentMode = .scaleAspectFill; clip.clipsToBounds = true; clip.backgroundColor = .black
        strip.backgroundColor = UIColor(Color.night).withAlphaComponent(0.88); strip.layer.cornerRadius = 12
        addSubview(stage); addSubview(clip); addSubview(strip)
        for l in [speed, unit, state, charge] { l.textColor = .white; strip.addSubview(l) }
        speed.font = .monospacedDigitSystemFont(ofSize: 30, weight: .bold); speed.textAlignment = .right
        unit.font = .systemFont(ofSize: 12); unit.textColor = UIColor(Color.soft); unit.text = "mph"
        state.font = .systemFont(ofSize: 12, weight: .semibold); state.textAlignment = .right
        charge.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular); charge.textAlignment = .right; charge.textColor = UIColor(Color.soft)
    }
    required init?(coder: NSCoder) { fatalError() }
    override var intrinsicContentSize: CGSize { Self.size }

    func set(_ l: ReplayLook, hasClip: Bool, satellite: Bool) {
        look = l; let w = Self.size.width, h = Self.size.height, tall = w * 9 / 16
        stage.look = l; stage.satellite = satellite; stage.foot = 66; stage.carScale = 0.66
        clip.isHidden = l == .trip || !hasClip
        let split = l == .split && hasClip
        stage.frame = split ? CGRect(x: 0, y: tall, width: w, height: h - tall) : CGRect(origin: .zero, size: Self.size)
        clip.frame = split ? CGRect(x: 0, y: 0, width: w, height: tall) : CGRect(x: w - 130, y: 10, width: 120, height: 67.5)
        clip.layer.cornerRadius = split ? 0 : 8; clip.layer.borderWidth = split ? 0 : 1.5; clip.layer.borderColor = UIColor.white.cgColor
        strip.frame = CGRect(x: 10, y: h - 62, width: w - 20, height: 52)
        speed.frame = CGRect(x: 6, y: 8, width: 58, height: 36); unit.frame = CGRect(x: 68, y: 20, width: 34, height: 18)
        state.frame = CGRect(x: 100, y: 9, width: w - 132, height: 17); charge.frame = CGRect(x: 100, y: 27, width: w - 132, height: 17)
    }
    func write(_ mph: Int, _ log: CarLog, _ t: Date) {
        speed.text = "\(mph)"
        let on = log.petrol(at: t)
        state.text = log.engine.isEmpty ? "" : on ? "Petrol engine on" : "On battery"; state.textColor = on ? UIColor(Color.coral) : .white
        charge.text = log.battery(at: t).map { "\($0)% battery" } ?? ""
    }
}
private struct CanvasView: UIViewRepresentable {
    let canvas: ShareCanvas
    func makeUIView(context: Context) -> ShareCanvas { canvas }
    func updateUIView(_ v: ShareCanvas, context: Context) {}
}

@MainActor final class ReplayMaker: ObservableObject {
    enum State: Equatable { case ready, working(Double), done(URL), failed(String) }
    @Published private(set) var state = State.ready
    let canvas = ShareCanvas()
    private let m: ReplayModel, frames: Frames
    private var stills: (name: String, maker: AVAssetImageGenerator)?
    private var task: Task<Void, Never>?
    /// Nothing nearer than this to where the drive began or ended is ever drawn.
    private static let clear = 250.0
    private let window: ClosedRange<Date>?

    init(_ model: ReplayModel, hub: Hub) { m = model; frames = Frames(hub); window = model.track?.shareable(Self.clear) }
    private var hasClip: Bool { m.player != nil || !(m.reel?.clips.isEmpty ?? true) }
    var possible: Bool { window != nil }

    func prepare() {
        guard let t = m.track, let w = window else { return }
        canvas.set(m.look, hasClip: hasClip, satellite: m.satellite)
        canvas.stage.show(t, m.log, only: w)
        put(begin(10, w), 0)
        Task { await picture(begin(10, w)) }
    }
    private func begin(_ seconds: Double, _ w: ClosedRange<Date>) -> Date {
        if m.look == .trip { return w.lowerBound }
        return max(w.lowerBound, min(m.onMap(m.now), w.upperBound.addingTimeInterval(-seconds)))
    }
    private func put(_ t: Date, _ dt: Double) {
        guard let k = m.track else { return }
        canvas.stage.place(t, dt); canvas.write(Int((k.moment(t).speed * 2.236936).rounded()), m.log, t)
    }
    /// The clip's picture at a moment on the map.
    private func picture(_ map: Date) async {
        guard m.look != .trip, hasClip else { return }
        if let p = m.player {
            let at = map.addingTimeInterval(-m.shift).timeIntervalSince(p.drive.start)
            if at >= 0, at < p.drive.length, let i = await frames.image(p.drive, p.side, at, width: 960, exact: true) { canvas.clip.image = i }
        } else if let c = m.reel?.clip(at: map), let u = c.url {
            if stills?.name != u.lastPathComponent {
                let g = AVAssetImageGenerator(asset: AVURLAsset(url: u)); g.appliesPreferredTrackTransform = true; g.maximumSize = CGSize(width: 960, height: 960)
                g.requestedTimeToleranceBefore = .zero; g.requestedTimeToleranceAfter = .zero; stills = (u.lastPathComponent, g)
            }
            if let g = stills?.maker, let i = try? await g.image(at: CMTime(seconds: map.timeIntervalSince(c.recorded), preferredTimescale: 600)).image { canvas.clip.image = UIImage(cgImage: i) }
        } else { canvas.clip.image = nil }
    }

    func start(_ seconds: Double, saver: Saver) {
        guard task == nil else { return }
        state = .working(0)
        task = Task {
            do { state = .done(try await make(seconds, saver)) }
            catch { state = error is CancellationError ? .ready : .failed(error.localizedDescription) }
            task = nil
        }
    }
    func stop() { task?.cancel() }
    func close() { task?.cancel(); frames.stop() }

    private func make(_ asked: Double, _ saver: Saver) async throws -> URL {
        guard let w = window else { throw CameraError.notSupported }
        let whole = w.upperBound.timeIntervalSince(w.lowerBound), trip = m.look == .trip
        let seconds = trip ? asked : min(asked, whole), rate = 24.0, n = Int(seconds * rate), from = begin(seconds, w)
        func at(_ i: Int) -> Date { trip ? w.lowerBound.addingTimeInterval(whole * Double(i) / Double(max(1, n - 1))) : from.addingTimeInterval(Double(i) / rate) }
        let size = CGSize(width: 720, height: 1280), out = FileManager.default.temporaryDirectory.appendingPathComponent("replay-\(UUID().uuidString).mp4")
        let writer = try AVAssetWriter(outputURL: out, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: size.width, AVVideoHeightKey: size.height, AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 9_000_000]])
        let pages = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: size.width, kCVPixelBufferHeightKey as String: size.height])
        writer.add(input); guard writer.startWriting() else { throw writer.error ?? CameraError.noSpace }; writer.startSession(atSourceTime: .zero)
        var finished = false
        defer { if !finished { writer.cancelWriting(); try? FileManager.default.removeItem(at: out) } }
        // Lets the map arrive before the first picture.
        put(at(0), 0); await picture(at(0)); await canvas.stage.settle(8)
        for i in 0..<n {
            try Task.checkCancellation()
            // The screen has to be on for the map to draw.
            while UIApplication.shared.applicationState != .active { try await Task.sleep(nanoseconds: 300_000_000) }
            put(at(i), 1 / rate); await picture(at(i))
            await Beat.wait(2)
            if i % 12 == 0 { await canvas.stage.settle(1.2) }
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 8_000_000) }
            guard let pool = pages.pixelBufferPool else { throw CameraError.noSpace }
            var b: CVPixelBuffer?; CVPixelBufferPoolCreatePixelBuffer(nil, pool, &b)
            guard let page = b else { throw CameraError.noSpace }
            CVPixelBufferLockBaseAddress(page, [])
            if let c = CGContext(data: CVPixelBufferGetBaseAddress(page), width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(page), space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) {
                c.translateBy(x: 0, y: size.height); c.scaleBy(x: size.width / ShareCanvas.size.width, y: -size.height / ShareCanvas.size.height)
                UIGraphicsPushContext(c); canvas.drawHierarchy(in: canvas.bounds, afterScreenUpdates: false); UIGraphicsPopContext()
            }
            CVPixelBufferUnlockBaseAddress(page, [])
            guard pages.append(page, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: CMTimeScale(rate))) else { throw writer.error ?? CameraError.noSpace }
            state = .working(Double(i + 1) / Double(n))
        }
        input.markAsFinished(); await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? CameraError.noSpace }
        finished = true
        try saver.adopt(out, title: "Replay", from: nil, side: .front, recorded: from, seconds: seconds)
        guard let u = saver.jobs.first?.url else { throw CameraError.noSpace }
        return u
    }
}

struct ShareReplay: View {
    @StateObject private var maker: ReplayMaker
    private let look: ReplayLook
    @EnvironmentObject private var saver: Saver
    @Environment(\.dismiss) private var dismiss
    @State private var seconds = 15.0

    init(model: ReplayModel, hub: Hub) { look = model.look; _maker = StateObject(wrappedValue: ReplayMaker(model, hub: hub)) }
    var body: some View {
        VStack(spacing: 14) {
            HStack {
                Text("Share as video").font(.head(24)); Spacer()
                Button { maker.close(); dismiss() } label: { RoundIcon(name: "xmark", size: 44) }.accessibilityLabel("Close")
            }
            if maker.possible {
                CanvasView(canvas: maker.canvas).frame(width: ShareCanvas.size.width, height: ShareCanvas.size.height).clipShape(RoundedRectangle(cornerRadius: 14)).accessibilityLabel("Preview of the video")
                Spacer(minLength: 0)
                controls
            } else {
                Spacer()
                Text("This drive is too short to share without showing where it began or ended.").multilineTextAlignment(.center).foregroundStyle(Color.soft)
                Spacer()
            }
        }
        .padding(.horizontal, 20).padding(.vertical, 10).frame(maxWidth: .infinity, maxHeight: .infinity).background(Color.night.ignoresSafeArea())
        .onAppear {
            maker.prepare(); UIApplication.shared.isIdleTimerDisabled = true
            #if DEBUG
            if Launch.value("-share") != nil { Task { try? await Task.sleep(nanoseconds: 4_000_000_000); maker.start(5, saver: saver) } }
            #endif
        }
        .onDisappear { maker.close() }
    }
    @ViewBuilder private var controls: some View {
        switch maker.state {
        case .ready, .failed:
            if case .failed(let e) = maker.state { Text(e).font(.subheadline).foregroundStyle(Color.coral).multilineTextAlignment(.center) }
            Picker("Length", selection: $seconds) { Text("10 s").tag(10.0); Text("15 s").tag(15.0); Text("30 s").tag(30.0) }.pickerStyle(.segmented)
            Text((look == .trip ? "The whole trip" : "Starts from the moment you were watching") + ", without sound. Leaves out anything within 250 m of where the drive began or ended.").font(.footnote).foregroundStyle(Color.soft).multilineTextAlignment(.center)
            Button("Make video") { maker.start(seconds, saver: saver) }.buttonStyle(Pill(fill: .sky, ink: .ink, height: 52, wide: true))
        case .working(let p):
            ProgressView(value: p).tint(.sky)
            Text("Keep this open until it's done").font(.footnote).foregroundStyle(Color.soft)
            Button("Stop") { maker.stop() }.buttonStyle(Pill(height: 52, wide: true))
        case .done(let u):
            Label("Added to Saved", systemImage: "checkmark").font(.subheadline)
            ShareLink(item: u) { Label("Share", systemImage: "square.and.arrow.up") }.buttonStyle(Pill(fill: .sky, ink: .ink, height: 52, wide: true))
            Button("Done") { dismiss() }.buttonStyle(Pill(height: 48, wide: true))
        }
    }
}

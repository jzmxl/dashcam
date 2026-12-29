import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import DashKit
import SwiftUI
import Vision

struct Edit: Equatable {
    enum Layout: String, CaseIterable { case single = "One view", corner = "Picture in picture", stacked = "Stacked" }
    enum Size: String, CaseIterable { case original = "Original", p1080 = "1080p", p720 = "720p" }
    var layout = Layout.single, size = Size.original
    var swap = false, sound = true, hideStamp = false, hideFaces = false, hidePlates = false, bright = false
    var plain: Bool { layout == .single && size == .original && !hideStamp && !hideFaces && !hidePlates && !bright }
}

/// Where to blur, by time. Boxes are fractions of the picture, from the bottom left.
struct Cover: Sendable {
    var fixed: [CGRect] = []
    var moving: [(t: Double, boxes: [CGRect])] = []
    var empty: Bool { fixed.isEmpty && moving.allSatisfy(\.boxes.isEmpty) }
    /// Everything seen just before and just after, so a face missed in one look stays covered.
    func boxes(at t: Double) -> [CGRect] {
        guard !moving.isEmpty else { return fixed }
        var lo = 0, hi = moving.count
        while lo < hi { let m = (lo + hi) / 2; if moving[m].t < t - 0.4 { lo = m + 1 } else { hi = m } }
        var out = fixed
        while lo < moving.count, moving[lo].t <= t + 0.4 { out += moving[lo].boxes; lo += 1 }
        return out
    }
}

/// Draws one picture of an edited video.
enum Painter {
    static func draw(_ first: CIImage, _ second: CIImage?, _ size: CGSize, _ edit: Edit) -> CIImage {
        var a = first
        var b = second
        if edit.bright { a = Light.up(a).cropped(to: a.extent); b = b.map { Light.up($0).cropped(to: $0.extent) } }
        if edit.swap, let c = b { b = a; a = c }
        let all = CGRect(origin: .zero, size: size)
        let page = CIImage(color: .black).cropped(to: all)
        guard let c = b, edit.layout != .single else { return fit(a, all).composited(over: page) }
        if edit.layout == .stacked {
            let h = size.height / 2
            let lower = fit(c, CGRect(x: 0, y: 0, width: size.width, height: h)).composited(over: page)
            return fit(a, CGRect(x: 0, y: h, width: size.width, height: h)).composited(over: lower)
        }
        let w = size.width * 0.3, h = w * 9 / 16, m = size.width * 0.02
        let box = CGRect(x: size.width - w - m, y: size.height - h - m, width: w, height: h)
        let edge = -size.width * 0.002
        let frame = CIImage(color: .white).cropped(to: box.insetBy(dx: edge, dy: edge))
        return fit(c, box).composited(over: frame).composited(over: fit(a, all)).composited(over: page)
    }
    private static func fit(_ i: CIImage, _ r: CGRect) -> CIImage {
        let k = min(r.width / i.extent.width, r.height / i.extent.height), w = i.extent.width * k, h = i.extent.height * k
        return i.transformed(by: CGAffineTransform(scaleX: k, y: k)).transformed(by: CGAffineTransform(translationX: r.midX - w / 2 - i.extent.minX * k, y: r.midY - h / 2 - i.extent.minY * k)).cropped(to: r)
    }
    static func cover(_ i: CIImage, _ boxes: [CGRect]) -> CIImage {
        guard !boxes.isEmpty else { return i }
        let e = i.extent
        // Big blocks first, then a blur, so nothing readable is left to sharpen back.
        let block = i.clampedToExtent().applyingFilter("CIPixellate", parameters: ["inputScale": max(24, e.width / 60)]).applyingFilter("CIGaussianBlur", parameters: ["inputRadius": e.width / 200]).cropped(to: e)
        var out = i
        for b in boxes {
            let r = CGRect(x: e.minX + b.minX * e.width, y: e.minY + b.minY * e.height, width: b.width * e.width, height: b.height * e.height).intersection(e)
            if !r.isNull, !r.isEmpty { out = block.cropped(to: r).composited(over: out) }
        }
        return out
    }
}

@MainActor final class Studio: ObservableObject {
    @Published private(set) var step: String?
    @Published private(set) var progress = 0.0
    @Published var problem: String?
    @Published var note: String?

    /// Joins clips end to end, draws the edit, and returns the finished file.
    func make(_ main: [URL], _ second: URL?, _ edit: Edit) async throws -> URL {
        step = "Opening"; progress = 0; note = nil; problem = nil
        UIApplication.shared.isIdleTimerDisabled = true
        defer { step = nil; UIApplication.shared.isIdleTimerDisabled = false }
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("edit-\(UUID().uuidString).mp4")
        do {
            if edit.plain { try await join(main, sound: edit.sound, to: out) } else { try await draw(main, edit.layout == .single ? nil : second, edit, to: out) }
            return out
        } catch { try? FileManager.default.removeItem(at: out); throw error }
    }

    /// Nothing changes in the picture, so it's copied as it is.
    private func join(_ main: [URL], sound: Bool, to out: URL) async throws {
        let page = AVMutableComposition()
        guard let v = page.addMutableTrack(withMediaType: .video, preferredTrackID: 1) else { throw CameraError.noVideo }
        let a = sound ? page.addMutableTrack(withMediaType: .audio, preferredTrackID: 3) : nil
        var end = CMTime.zero
        for u in main {
            let s = AVURLAsset(url: u, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            guard let t = try await s.loadTracks(withMediaType: .video).first else { throw CameraError.noVideo }
            let r = try await t.load(.timeRange)
            try v.insertTimeRange(r, of: t, at: end)
            if let a = a, let q = try await s.loadTracks(withMediaType: .audio).first { try? a.insertTimeRange(r, of: q, at: end) }
            end = end + r.duration
        }
        if let a = a, a.segments.isEmpty { page.removeTrack(a) }
        step = "Making the video"
        guard let x = AVAssetExportSession(asset: page, presetName: AVAssetExportPresetPassthrough) else { throw CameraError.notSupported }
        x.outputURL = out; x.outputFileType = .mp4; x.shouldOptimizeForNetworkUse = true
        let watch = Task { while !Task.isCancelled { progress = Double(x.progress); try? await Task.sleep(nanoseconds: 200_000_000) } }
        await withTaskCancellationHandler { await x.export() } onCancel: { x.cancelExport() }
        watch.cancel()
        guard x.status == .completed else { if x.status == .cancelled { throw CancellationError() }; throw x.error ?? CameraError.badReply }
    }

    private func draw(_ main: [URL], _ second: URL?, _ edit: Edit, to out: URL) async throws {
        var parts: [Part] = []
        for u in main { parts.append(try await Part(u)) }
        var other: Part?
        if let u = second { other = try await Part(u) }
        if edit.hideStamp || edit.hideFaces || edit.hidePlates {
            for i in parts.indices { parts[i].cover = try await find(parts[i], edit) }
            if let o = other { other?.cover = try await find(o, edit) }
            let clear = parts.allSatisfy(\.cover.empty) && (other?.cover.empty ?? true)
            note = clear ? "Nothing was found to blur. Watch it through before you share it." : "Watch it through before you share it. Blurring can miss a face or plate."
        }
        step = "Making the video"; progress = 0
        let report: @Sendable (Double) -> Void = { p in Task { @MainActor in self.progress = p } }
        let job = Task.detached(priority: .userInitiated) { [parts, other] in try await Press(parts, other, edit, out).run(report) }
        try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
    }

    /// Looks at about six pictures a second for things to blur.
    private func find(_ part: Part, _ edit: Edit) async throws -> Cover {
        step = "Finding what to blur"; progress = 0
        let report: @Sendable (Double) -> Void = { p in Task { @MainActor in self.progress = p } }
        let job = Task.detached(priority: .userInitiated) { () throws -> Cover in try Self.scan(part, edit, report) }
        return try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
    }

    nonisolated private static func scan(_ part: Part, _ edit: Edit, _ report: @Sendable (Double) -> Void) throws -> Cover {
        let (reader, o) = try part.pictures()
        let seconds: Double = part.range.duration.seconds
        var cover = Cover()
        var next: Double = 0
        var looks = 0
        var bottom: [CGRect] = []
        var top: [CGRect] = []
        // Each picture is let go before the next, or a long 4K clip would fill the memory.
        while try autoreleasepool(invoking: { () throws -> Bool in
            guard let s = o.copyNextSampleBuffer() else { return false }
            try Task.checkCancellation()
            let t: Double = CMSampleBufferGetPresentationTimeStamp(s).seconds - part.range.start.seconds
            guard t >= next, let picture = CMSampleBufferGetImageBuffer(s) else { return true }
            next = t + 0.16; looks += 1
            let face = VNDetectFaceRectanglesRequest()
            let text = VNRecognizeTextRequest()
            text.recognitionLevel = edit.hidePlates ? .accurate : .fast; text.usesLanguageCorrection = false; text.minimumTextHeight = 0.006
            var jobs: [VNRequest] = []
            if edit.hideFaces { jobs.append(face) }
            if edit.hidePlates || (edit.hideStamp && looks % 6 == 1) { jobs.append(text) }
            try? VNImageRequestHandler(cvPixelBuffer: picture).perform(jobs)
            var boxes: [CGRect] = []
            for f in face.results ?? [] { boxes.append(grow(f.boundingBox, 0.25, 0.3)) }
            for r in text.results ?? [] {
                let q = r.boundingBox
                let words: [String] = r.topCandidates(3).map { $0.string }
                // The camera prints its stamp along the very top or bottom.
                if q.maxY < 0.1 || q.minY > 0.9 {
                    let digits = words.contains { w in w.contains { $0.isNumber } }
                    if edit.hideStamp, digits { if q.maxY < 0.1 { bottom.append(q) } else { top.append(q) } }
                } else if edit.hidePlates, words.contains(where: { Plate.maybe($0) }) { boxes.append(grow(q, 0.15, 0.4)) }
            }
            cover.moving.append((t: t, boxes: boxes)); report(t / max(0.1, seconds))
            return true
        }) {}
        // The reader has to outlive its output, and a clip that stops part way must not pass as checked.
        if reader.status == .failed { throw reader.error ?? CameraError.badReply }
        // Seen more than once, so a passing road sign at the edge doesn't count.
        for group in [bottom, top] where group.count >= 2 {
            var all = group[0]
            for g in group { all = all.union(g) }
            cover.fixed.append(all.insetBy(dx: -0.02, dy: -0.012))
        }
        return cover
    }
    nonisolated private static func grow(_ r: CGRect, _ x: CGFloat, _ y: CGFloat) -> CGRect { r.insetBy(dx: -r.width * x, dy: -r.height * y) }

    /// A few seconds that sum up a whole drive, made from whole frames only.
    func timeLapse(_ d: Drive, side: Side, frames: Frames) async throws -> (url: URL, seconds: Double) {
        step = "Collecting pictures"; progress = 0; problem = nil
        defer { step = nil }
        let n = max(48, min(360, Int(d.length / 4))), size = CGSize(width: 1920, height: 1080), out = FileManager.default.temporaryDirectory.appendingPathComponent("lapse-\(UUID().uuidString).mp4")
        let w = try AVAssetWriter(outputURL: out, fileType: .mp4)
        let i = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: size.width, AVVideoHeightKey: size.height, AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 14_000_000]])
        let a = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: i, sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: size.width, kCVPixelBufferHeightKey as String: size.height])
        w.add(i); guard w.startWriting() else { throw w.error ?? CameraError.noSpace }; w.startSession(atSourceTime: .zero)
        var k = 0
        for j in 0..<n {
            try Task.checkCancellation()
            progress = Double(j) / Double(n)
            guard let p = await frames.image(d, side, d.length * (Double(j) + 0.5) / Double(n), width: 1920, full: true)?.cgImage, let pool = a.pixelBufferPool else { continue }
            while !i.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 10_000_000) }
            var b: CVPixelBuffer?; CVPixelBufferPoolCreatePixelBuffer(nil, pool, &b)
            guard let b = b else { continue }
            CVPixelBufferLockBaseAddress(b, [])
            CGContext(data: CVPixelBufferGetBaseAddress(b), width: 1920, height: 1080, bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(b), space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)?.draw(p, in: CGRect(origin: .zero, size: size))
            CVPixelBufferUnlockBaseAddress(b, [])
            a.append(b, withPresentationTime: CMTime(value: CMTimeValue(k), timescale: 24)); k += 1
        }
        i.markAsFinished(); await w.finishWriting()
        guard k > 10, w.status == .completed else { throw w.error ?? CameraError.unreachable }
        return (out, Double(k) / 24)
    }
}

/// One saved clip, ready to be read.
struct Part: @unchecked Sendable {
    let asset: AVURLAsset
    let video: AVAssetTrack
    let audio: AVAssetTrack?
    let range: CMTimeRange
    let size: CGSize
    let rate: Float
    var cover = Cover()
    init(_ u: URL) async throws {
        asset = AVURLAsset(url: u, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let v = try await asset.loadTracks(withMediaType: .video).first else { throw CameraError.noVideo }
        video = v
        audio = try await asset.loadTracks(withMediaType: .audio).first
        range = try await v.load(.timeRange)
        size = try await v.load(.naturalSize)
        rate = try await v.load(.estimatedDataRate)
    }
    func pictures() throws -> (AVAssetReader, AVAssetReaderTrackOutput) {
        try open(video, [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()])
    }
    func sound() throws -> (AVAssetReader, AVAssetReaderTrackOutput)? {
        guard let a = audio else { return nil }
        return try open(a, [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 44100, AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false])
    }
    private func open(_ t: AVAssetTrack, _ settings: [String: Any]) throws -> (AVAssetReader, AVAssetReaderTrackOutput) {
        let r = try AVAssetReader(asset: asset)
        let o = AVAssetReaderTrackOutput(track: t, outputSettings: settings)
        o.alwaysCopiesSampleData = false; r.timeRange = range
        guard r.canAdd(o) else { throw CameraError.notSupported }
        r.add(o)
        guard r.startReading() else { throw r.error ?? CameraError.badReply }
        return (r, o)
    }
}

/// Reads clips picture by picture, draws the edit and writes a new video.
final class Press: @unchecked Sendable {
    private let parts: [Part]
    private let other: Part?
    private let edit: Edit
    private let size: CGSize
    private let writer: AVAssetWriter
    private let video: AVAssetWriterInput
    private let pages: AVAssetWriterInputPixelBufferAdaptor
    private let audio: AVAssetWriterInput?
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let colours = CGColorSpace(name: CGColorSpace.itur_709) ?? CGColorSpaceCreateDeviceRGB()

    init(_ parts: [Part], _ other: Part?, _ edit: Edit, _ out: URL) throws {
        self.parts = parts; self.other = other; self.edit = edit
        let wide = parts.map(\.size).max { $0.width < $1.width } ?? CGSize(width: 1920, height: 1080)
        let long: CGFloat = edit.size == .original ? wide.width : min(edit.size == .p1080 ? 1920 : 1280, wide.width)
        var s = CGSize(width: long, height: long * wide.height / max(1, wide.width))
        if edit.layout == .stacked, other != nil { s = CGSize(width: long * 0.625, height: s.height * 0.625 * 2) }
        // Encoders want even numbers.
        let z = CGSize(width: (s.width / 2).rounded() * 2, height: (s.height / 2).rounded() * 2)
        size = z
        writer = try AVAssetWriter(outputURL: out, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true
        let best = Int(parts.map(\.rate).max() ?? 0)
        let bits: Int
        switch edit.size {
        case .original: bits = max(8_000_000, min(60_000_000, best))
        case .p1080: bits = 9_000_000
        case .p720: bits = 4_500_000
        }
        func settings(_ c: AVVideoCodecType) -> [String: Any] {
            [AVVideoCodecKey: c, AVVideoWidthKey: Int(z.width), AVVideoHeightKey: Int(z.height), AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: bits]]
        }
        // The small sizes use the older format, which every app and phone can open.
        var pick = settings(edit.size == .original ? .hevc : .h264)
        if !writer.canApply(outputSettings: pick, forMediaType: .video) { pick = settings(.h264) }
        video = AVAssetWriterInput(mediaType: .video, outputSettings: pick)
        pages = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: Int(z.width), kCVPixelBufferHeightKey as String: Int(z.height), kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()])
        let heard = edit.sound && parts.contains { $0.audio != nil }
        audio = heard ? AVAssetWriterInput(mediaType: .audio, outputSettings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44100, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 96_000]) : nil
        writer.add(video)
        if let a = audio { writer.add(a) }
    }

    func run(_ report: @Sendable (Double) -> Void) async throws {
        guard writer.startWriting() else { throw writer.error ?? CameraError.noSpace }
        writer.startSession(atSourceTime: .zero)
        do {
            // Whichever track has room goes next, so neither can hold the other up.
            var seen = !(try stepPicture(report)), heard = audio == nil
            if seen { video.markAsFinished() }
            while !seen || !heard {
                try Task.checkCancellation()
                guard writer.status == .writing else { throw writer.error ?? CameraError.badReply }
                var moved = false
                if !seen, video.isReadyForMoreMediaData {
                    moved = true
                    if !(try autoreleasepool { try stepPicture(report) }) { seen = true; video.markAsFinished() }
                }
                if !heard, let a = audio, a.isReadyForMoreMediaData {
                    moved = true
                    if !(try autoreleasepool { try stepSound(a) }) { heard = true; a.markAsFinished() }
                }
                if !moved { try await Task.sleep(nanoseconds: 4_000_000) }
            }
        } catch { writer.cancelWriting(); throw error }
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? CameraError.badReply }
    }

    // MARK: Pictures

    private var at = 0
    private var base = CMTime.zero
    private var film: (AVAssetReader, AVAssetReaderTrackOutput)?
    private var behind: (AVAssetReader, AVAssetReaderTrackOutput)?
    private var now: CVPixelBuffer?
    private var coming: (t: Double, picture: CVPixelBuffer)?
    private var last = CMTime.negativeInfinity
    private var total: Double { parts.reduce(0) { $0 + $1.range.duration.seconds } }

    private func stepPicture(_ report: @Sendable (Double) -> Void) throws -> Bool {
        while at < parts.count {
            let p = parts[at]
            if film == nil { film = try p.pictures() }
            guard let f = film else { return false }
            guard let s = f.1.copyNextSampleBuffer() else {
                if f.0.status == .failed { throw f.0.error ?? CameraError.badReply }
                base = base + p.range.duration; film = nil; at += 1
                continue
            }
            guard let b = CMSampleBufferGetImageBuffer(s) else { continue }
            let inside = CMTimeMaximum(.zero, CMSampleBufferGetPresentationTimeStamp(s) - p.range.start)
            let when = base + inside
            guard when > last else { continue }
            let t = inside.seconds
            let front = Painter.cover(CIImage(cvPixelBuffer: b), p.cover.boxes(at: t))
            let back = try rear(t).map { Painter.cover(CIImage(cvPixelBuffer: $0), other?.cover.boxes(at: t) ?? []) }
            guard let pool = pages.pixelBufferPool else { throw writer.error ?? CameraError.badReply }
            var page: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &page)
            guard let out = page else { throw CameraError.noSpace }
            context.render(Painter.draw(front, back, size, edit), to: out, bounds: CGRect(origin: .zero, size: size), colorSpace: colours)
            guard pages.append(out, withPresentationTime: when) else { throw writer.error ?? CameraError.badReply }
            last = when; report(when.seconds / max(0.1, total))
            return true
        }
        return false
    }
    /// The other camera's picture at the same moment.
    private func rear(_ t: Double) throws -> CVPixelBuffer? {
        guard let o = other else { return nil }
        if behind == nil { behind = try o.pictures() }
        while let r = behind {
            if let c = coming { if c.t > t, now != nil { break }; now = c.picture; coming = nil }
            guard let s = r.1.copyNextSampleBuffer() else {
                if r.0.status == .failed { throw r.0.error ?? CameraError.badReply }
                break
            }
            if let b = CMSampleBufferGetImageBuffer(s) { coming = (t: (CMSampleBufferGetPresentationTimeStamp(s) - o.range.start).seconds, picture: b) }
        }
        return now
    }

    // MARK: Sound

    private var track = 0
    private var ground = CMTime.zero
    private var tape: (AVAssetReader, AVAssetReaderTrackOutput)?
    private var quiet = CMTime.zero

    private func stepSound(_ a: AVAssetWriterInput) throws -> Bool {
        while track < parts.count {
            let p = parts[track]
            if tape == nil { tape = try p.sound() }
            guard let f = tape, let s = f.1.copyNextSampleBuffer() else {
                if let r = tape?.0, r.status == .failed { throw r.error ?? CameraError.badReply }
                ground = ground + p.range.duration; tape = nil; track += 1
                continue
            }
            guard CMSampleBufferGetNumSamples(s) > 0 else { continue }
            var when = ground + CMTimeMaximum(.zero, CMSampleBufferGetPresentationTimeStamp(s) - p.range.start)
            if when < quiet { when = quiet }
            var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 44100), presentationTimeStamp: when, decodeTimeStamp: .invalid)
            var moved: CMSampleBuffer?
            CMSampleBufferCreateCopyWithNewTiming(allocator: nil, sampleBuffer: s, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleBufferOut: &moved)
            guard let m = moved else { continue }
            guard a.append(m) else { throw writer.error ?? CameraError.badReply }
            quiet = when + CMSampleBufferGetDuration(s)
            return true
        }
        return false
    }
}

struct EditScreen: View {
    let jobs: [SaveJob]
    @EnvironmentObject private var saver: Saver
    @StateObject private var studio = Studio()
    @State private var edit = Edit()
    @State private var work: Task<Void, Never>?
    @State private var finished: URL?
    @State private var still: UIImage?
    @Environment(\.dismiss) private var dismiss
    /// The same moment from the other camera, if that was saved too.
    private var partner: SaveJob? { jobs.count == 1 ? saver.partner(of: jobs[0]) : nil }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ZStack { if let s = still { Image(uiImage: s).resizable().scaledToFit() } else { Color.raised.aspectRatio(16 / 9, contentMode: .fit) } }.clipShape(RoundedRectangle(cornerRadius: 12)).listRowInsets(EdgeInsets()).accessibilityLabel("Preview")
                    if jobs.count > 1 { Text("\(jobs.count) clips, joined in the order they happened").foregroundStyle(Color.soft) }
                }
                if jobs.count == 1 {
                    Section {
                        Picker("Views", selection: $edit.layout) { ForEach(Edit.Layout.allCases, id: \.self) { Text($0.rawValue) } }.disabled(partner == nil)
                        if edit.layout != .single { Toggle("Swap the two views", isOn: $edit.swap) }
                    } footer: { if partner == nil { Text("To combine front and rear, save the same part from both cameras first.") } }
                }
                Section {
                    Picker("Size", selection: $edit.size) { ForEach(Edit.Size.allCases, id: \.self) { Text($0.rawValue) } }
                    Toggle("Sound", isOn: $edit.sound); Toggle("Brighten dark parts", isOn: $edit.bright)
                } footer: { Text("1080p and 720p are smaller and suit WhatsApp and email.") }
                Section {
                    Toggle("Blur faces", isOn: $edit.hideFaces); Toggle("Blur number plates", isOn: $edit.hidePlates); Toggle("Blur the speed and location stamp", isOn: $edit.hideStamp)
                } footer: { Text("Done on this iPhone. It can miss things, so watch the result before you share it. Your saved clip stays as it was.") }
            }.scrollContentBackground(.hidden).background(Color.night).navigationTitle(jobs.count > 1 ? "Join clips" : "Edit and share").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { work?.cancel(); dismiss() } } }
            .interactiveDismissDisabled(studio.step != nil)
            .bottomBar { bar }
            .task(id: edit) { await preview() }
            .onAppear {
                #if DEBUG
                if Launch.value("-screen") == "join", Launch.value("-make") != nil { go() }
                if Launch.value("-screen") == "edit" { if partner != nil { edit.layout = .corner }; edit.size = .p1080; if Launch.value("-make") == "stacked" { edit.layout = .stacked; edit.size = .original; edit.bright = true; go() } else if Launch.value("-make") != nil { edit.hidePlates = true; edit.hideFaces = true; edit.hideStamp = true; go() } }
                #endif
            }
        }
    }
    @ViewBuilder private var bar: some View {
        if let p = studio.problem { Text(p).font(.subheadline).foregroundStyle(Color.coral) }
        if let s = studio.step {
            Text(s).font(.subheadline)
            HStack(spacing: 16) { ProgressView(value: studio.progress).tint(.sky); Button("Stop") { work?.cancel() }.frame(minHeight: 48) }
        } else if let f = finished {
            Label("Added to Saved", systemImage: "checkmark").font(.body.weight(.semibold))
            if let n = studio.note { Text(n).font(.subheadline).foregroundStyle(Color.soft) }
            HStack(spacing: 12) {
                ShareLink(item: f) { Label("Share", systemImage: "square.and.arrow.up") }.buttonStyle(Pill(fill: .sky, ink: .ink, wide: true))
                Button("Make another") { finished = nil }.buttonStyle(Pill(wide: true))
            }
        } else {
            Button(jobs.count > 1 ? "Join clips" : "Make video") { go() }.buttonStyle(Pill(fill: .sky, ink: .ink, height: 52, wide: true)).disabled(jobs.count == 1 && edit == Edit())
        }
    }
    private func preview() async {
        guard let u = jobs.first?.url else { return }
        func one(_ u: URL) async -> CIImage? {
            let g = AVAssetImageGenerator(asset: AVURLAsset(url: u)); g.maximumSize = CGSize(width: 1280, height: 1280)
            return (try? await g.image(at: CMTime(seconds: 1, preferredTimescale: 600)).image).map { CIImage(cgImage: $0) }
        }
        var a = await one(u), b: CIImage?
        if edit.layout != .single, let p = partner?.url { b = await one(p) }
        if edit.swap { swap(&a, &b) }
        guard var i = a, !Task.isCancelled else { return }
        if edit.bright { i = Light.up(i).cropped(to: i.extent) }
        if var c = b {
            c = c.transformed(by: CGAffineTransform(scaleX: i.extent.width / c.extent.width, y: i.extent.height / c.extent.height))
            if edit.bright { c = Light.up(c).cropped(to: c.extent) }
            if edit.layout == .stacked { i = i.transformed(by: CGAffineTransform(translationX: 0, y: c.extent.height)).composited(over: c) }
            else { let m = i.extent.width * 0.02; c = c.transformed(by: CGAffineTransform(scaleX: 0.3, y: 0.3)); i = c.transformed(by: CGAffineTransform(translationX: i.extent.width - c.extent.width - m, y: i.extent.height - c.extent.height - m)).composited(over: i) }
        }
        if let g = CIContext().createCGImage(i, from: i.extent) { still = UIImage(cgImage: g) }
    }
    private func go() {
        let list = jobs.sorted { $0.recorded < $1.recorded }, e = edit, other = partner?.url
        work = Task {
            do {
                let out = try await studio.make(list.compactMap(\.url), other, e)
                let title = list.count > 1 ? "Joined" : e.layout == .single ? "Edited" : "Front and rear"
                try saver.adopt(out, title: title, from: list[0], side: list[0].side, recorded: list[0].recorded, seconds: list.reduce(0) { $0 + $1.seconds })
                finished = saver.jobs.first?.url
            } catch {
                guard !(error is CancellationError) else { return }
                let e = error as NSError
                studio.problem = error is CameraError ? error.localizedDescription : "\(error.localizedDescription) (\(e.code))"
                #if DEBUG
                try? "\(e) \(e.userInfo)".write(to: Saver.folder.appendingPathComponent("edit-error.txt"), atomically: true, encoding: .utf8)
                #endif
            }
        }
    }
}
extension Saver {
    func partner(of j: SaveJob) -> SaveJob? {
        guard j.edited != true else { return nil }
        return jobs.first { $0.url != nil && $0.cleared != true && $0.edited != true && $0.side != j.side && abs($0.recorded.timeIntervalSince(j.recorded)) < 1.5 && abs($0.seconds - j.seconds) < 3 }
    }
    var kept: [SaveJob] { jobs.filter { $0.url != nil && $0.cleared != true } }
}

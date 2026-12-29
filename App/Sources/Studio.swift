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

final class Recipe: NSObject, AVVideoCompositionInstructionProtocol {
    let timeRange: CMTimeRange, enablePostProcessing = false, containsTweening = true
    let requiredSourceTrackIDs: [NSValue]?, passthroughTrackID = kCMPersistentTrackID_Invalid
    let main: CMPersistentTrackID, second: CMPersistentTrackID?, edit: Edit, covers: [CMPersistentTrackID: Cover]
    init(_ r: CMTimeRange, main: CMPersistentTrackID, second: CMPersistentTrackID?, edit: Edit, covers: [CMPersistentTrackID: Cover]) {
        timeRange = r; self.main = main; self.second = second; self.edit = edit; self.covers = covers
        requiredSourceTrackIDs = ([main] + (second.map { [$0] } ?? [])).map { NSNumber(value: $0) }
    }
}

/// Draws each frame of an edited video.
final class Painter: NSObject, AVVideoCompositing {
    private let context = CIContext(options: [.cacheIntermediates: false])
    let sourcePixelBufferAttributes: [String: any Sendable]? = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
    let requiredPixelBufferAttributesForRenderContext: [String: any Sendable] = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
    func renderContextChanged(_ c: AVVideoCompositionRenderContext) {}

    func startRequest(_ q: AVAsynchronousVideoCompositionRequest) {
        guard let r = q.videoCompositionInstruction as? Recipe, let out = q.renderContext.newPixelBuffer() else { return q.finish(with: CameraError.badReply) }
        let size = q.renderContext.size, t = q.compositionTime.seconds
        func picture(_ id: CMPersistentTrackID?) -> CIImage? {
            guard let id = id, let b = q.sourceFrame(byTrackID: id) else { return nil }
            var i = CIImage(cvPixelBuffer: b)
            if let c = r.covers[id] { i = Self.cover(i, c.boxes(at: t)) }
            return r.edit.bright ? Light.up(i).cropped(to: i.extent) : i
        }
        var a = picture(r.main), b = picture(r.second)
        if r.edit.swap, b != nil { swap(&a, &b) }
        var page = CIImage(color: .black).cropped(to: CGRect(origin: .zero, size: size))
        switch r.edit.layout {
        case .stacked where r.second != nil:
            let h = size.height / 2
            if let i = b { page = Self.fit(i, CGRect(x: 0, y: 0, width: size.width, height: h)).composited(over: page) }
            if let i = a { page = Self.fit(i, CGRect(x: 0, y: h, width: size.width, height: h)).composited(over: page) }
        case .corner where r.second != nil:
            if let i = a { page = Self.fit(i, CGRect(origin: .zero, size: size)).composited(over: page) }
            if let i = b {
                let w = size.width * 0.3, h = w * 9 / 16, m = size.width * 0.02, box = CGRect(x: size.width - w - m, y: size.height - h - m, width: w, height: h)
                page = CIImage(color: .white).cropped(to: box.insetBy(dx: -size.width * 0.002, dy: -size.width * 0.002)).composited(over: page)
                page = Self.fit(i, box).composited(over: page)
            }
        default: if let i = a ?? b { page = Self.fit(i, CGRect(origin: .zero, size: size)).composited(over: page) }
        }
        context.render(page, to: out, bounds: CGRect(origin: .zero, size: size), colorSpace: CGColorSpace(name: CGColorSpace.itur_709))
        q.finish(withComposedVideoFrame: out)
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
    func make(_ main: [URL], _ second: [URL], _ edit: Edit) async throws -> URL {
        step = "Opening"; progress = 0; note = nil; problem = nil
        defer { step = nil }
        let page = AVMutableComposition()
        guard let v = page.addMutableTrack(withMediaType: .video, preferredTrackID: 1) else { throw CameraError.noVideo }
        let a = edit.sound ? page.addMutableTrack(withMediaType: .audio, preferredTrackID: 3) : nil
        var end = CMTime.zero, wide = CGSize.zero
        for u in main {
            let s = AVURLAsset(url: u, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            guard let t = try await s.loadTracks(withMediaType: .video).first else { throw CameraError.noVideo }
            let r = try await t.load(.timeRange), n = try await t.load(.naturalSize)
            if n.width > wide.width { wide = n }
            try v.insertTimeRange(r, of: t, at: end)
            if let a = a, let q = try await s.loadTracks(withMediaType: .audio).first { try? a.insertTimeRange(r, of: q, at: end) }
            end = end + r.duration
        }
        var w: AVMutableCompositionTrack?
        if edit.layout != .single, !second.isEmpty {
            w = page.addMutableTrack(withMediaType: .video, preferredTrackID: 2)
            var at = CMTime.zero
            for u in second {
                guard let t = try await AVURLAsset(url: u).loadTracks(withMediaType: .video).first else { continue }
                let r = try await t.load(.timeRange), left = end - at
                let take = CMTimeRange(start: r.start, duration: CMTimeMinimum(r.duration, left))
                if take.duration > .zero { try w?.insertTimeRange(take, of: t, at: at); at = at + take.duration }
            }
        }
        if let a = a, a.segments.isEmpty { page.removeTrack(a) }

        var size = wide, preset = AVAssetExportPresetPassthrough, painted: AVMutableVideoComposition?
        if !edit.plain || w != nil {
            let long: CGFloat = edit.size == .original ? wide.width : edit.size == .p1080 ? min(1920, wide.width) : 1280
            size = CGSize(width: long, height: (long * wide.height / max(1, wide.width)).rounded())
            if edit.layout == .stacked, w != nil { size = CGSize(width: long * 0.625, height: size.height * 0.625 * 2) }
            // Encoders want even numbers.
            size = CGSize(width: (size.width / 2).rounded() * 2, height: (size.height / 2).rounded() * 2)
            var covers: [CMPersistentTrackID: Cover] = [:]
            if edit.hideStamp || edit.hideFaces || edit.hidePlates {
                for t in [v, w].compactMap({ $0 }) { covers[t.trackID] = try await find(page, t, edit, end.seconds) }
                if covers.values.allSatisfy(\.empty) { note = "Nothing was found to blur. Watch it through before you share it." }
                else { note = "Watch it through before you share it. Blurring can miss a face or plate." }
            }
            let rate = try await v.load(.nominalFrameRate)
            let c = AVMutableVideoComposition(); c.customVideoCompositorClass = Painter.self; c.renderSize = size
            c.frameDuration = CMTime(value: 1, timescale: CMTimeScale(max(10, min(60, rate.rounded()))))
            c.instructions = [Recipe(CMTimeRange(start: .zero, duration: end), main: 1, second: w == nil ? nil : 2, edit: edit, covers: covers)]
            painted = c
            // The small sizes use the older format, which every app and phone can open.
            preset = edit.size == .original ? AVAssetExportPresetHEVCHighestQuality : AVAssetExportPresetHighestQuality
        }
        step = "Making the video"; progress = 0
        guard let x = AVAssetExportSession(asset: page, presetName: preset) else { throw CameraError.notSupported }
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("edit-\(UUID().uuidString).mp4")
        x.outputURL = out; x.outputFileType = .mp4; x.videoComposition = painted; x.shouldOptimizeForNetworkUse = true
        if edit.size == .p1080 { x.fileLengthLimit = Int64(end.seconds * 1_250_000) } else if edit.size == .p720 { x.fileLengthLimit = Int64(end.seconds * 600_000) }
        let watch = Task { while !Task.isCancelled { progress = Double(x.progress); try? await Task.sleep(nanoseconds: 200_000_000) } }
        await withTaskCancellationHandler { await x.export() } onCancel: { x.cancelExport() }
        watch.cancel()
        guard x.status == .completed else { try? FileManager.default.removeItem(at: out); if x.status == .cancelled { throw CancellationError() }; throw x.error ?? CameraError.badReply }
        return out
    }

    /// Looks at about six pictures a second for things to blur.
    private func find(_ page: AVAsset, _ track: AVAssetTrack, _ edit: Edit, _ seconds: Double) async throws -> Cover {
        step = "Finding what to blur"; progress = 0
        let reader = try AVAssetReader(asset: page), o = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
        o.alwaysCopiesSampleData = false; reader.add(o)
        guard reader.startReading() else { throw reader.error ?? CameraError.badReply }
        let report: @Sendable (Double) -> Void = { p in Task { @MainActor in self.progress = p } }
        let job = Task.detached(priority: .userInitiated) { () throws -> Cover in try Self.scan(reader, o, edit, seconds, report) }
        return try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
    }

    nonisolated private static func scan(_ reader: AVAssetReader, _ o: AVAssetReaderTrackOutput, _ edit: Edit, _ seconds: Double, _ report: @Sendable (Double) -> Void) throws -> Cover {
        var cover = Cover()
        var next: Double = 0
        var looks = 0
        var bottom: [CGRect] = []
        var top: [CGRect] = []
        // Each picture is let go before the next, or a long 4K clip would fill the memory.
        while try autoreleasepool(invoking: { () throws -> Bool in
            guard let s = o.copyNextSampleBuffer() else { return false }
            try Task.checkCancellation()
            let t: Double = CMSampleBufferGetPresentationTimeStamp(s).seconds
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
                if Launch.value("-screen") == "edit" { if partner != nil { edit.layout = .corner }; edit.size = .p1080; if Launch.value("-make") != nil { edit.hidePlates = true; edit.hideFaces = true; edit.hideStamp = true; go() } }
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
                let out = try await studio.make(list.compactMap(\.url), other.map { [$0] } ?? [], e)
                let title = list.count > 1 ? "Joined" : e.layout == .single ? "Edited" : "Front and rear"
                try saver.adopt(out, title: title, from: list[0], side: list[0].side, recorded: list[0].recorded, seconds: list.reduce(0) { $0 + $1.seconds })
                finished = saver.jobs.first?.url
            } catch { if !(error is CancellationError) { studio.problem = error.localizedDescription } }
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

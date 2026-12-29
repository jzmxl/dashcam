import AVFoundation
import CoreMedia
import DashKit
import SwiftUI

/// Shows the live pictures as soon as each one arrives.
final class LiveSurface: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
    var display: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }
    private var format: CMVideoFormatDescription?
    private var sets: [Data] = []
    private var waitingForKey = true

    func reset() { format = nil; sets = []; waitingForKey = true; display.flushAndRemoveImage() }
    /// Returns true when a picture was handed to the screen.
    @discardableResult func show(_ f: LiveFrame) -> Bool {
        if f.sets != sets { format = Self.describe(f); sets = f.sets; waitingForKey = true }
        if display.status == .failed { display.flush(); waitingForKey = true }
        if waitingForKey { guard f.key else { return false }; waitingForKey = false }
        guard let fd = format else { return false }
        var data = Data()
        for p in f.parts { withUnsafeBytes(of: UInt32(p.count).bigEndian) { data.append(contentsOf: $0) }; data.append(p) }
        var block: CMBlockBuffer?, sample: CMSampleBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: data.count, blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: data.count, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr, let b = block,
              data.withUnsafeBytes({ CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: b, offsetIntoDestination: 0, dataLength: data.count) }) == noErr else { return false }
        var size = data.count, time = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid)
        guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: b, formatDescription: fd, sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &time, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr, let s = sample else { return false }
        if let a = CMSampleBufferGetSampleAttachmentsArray(s, createIfNecessary: true), CFArrayGetCount(a) > 0 {
            let d = unsafeBitCast(CFArrayGetValueAtIndex(a, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(d, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(), Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        display.enqueue(s)
        return true
    }
    private static func describe(_ f: LiveFrame) -> CMVideoFormatDescription? {
        var out: CMVideoFormatDescription?
        let arrays = f.sets.map { [UInt8]($0) }, sizes = arrays.map(\.count)
        func with(_ i: Int, _ ptrs: [UnsafePointer<UInt8>]) {
            if i < arrays.count { arrays[i].withUnsafeBufferPointer { with(i + 1, ptrs + [$0.baseAddress!]) }; return }
            if f.codec == .h264 { CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: nil, parameterSetCount: ptrs.count, parameterSetPointers: ptrs, parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &out) }
            else { CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: nil, parameterSetCount: ptrs.count, parameterSetPointers: ptrs, parameterSetSizes: sizes, nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &out) }
        }
        with(0, [])
        return out
    }
}
struct Surface: UIViewRepresentable {
    let view: LiveSurface
    func makeUIView(context: Context) -> LiveSurface { view.display.videoGravity = .resizeAspect; view.backgroundColor = .black; return view }
    func updateUIView(_ v: LiveSurface, context: Context) {}
}

@MainActor final class LiveModel: ObservableObject {
    @Published private(set) var side = Side.front
    @Published private(set) var showing = false
    @Published private(set) var problem: String?
    let view = LiveSurface()
    private var task: Task<Void, Never>?
    func start(_ hub: Hub, _ s: Side? = nil) {
        if let s = s { side = s }
        task?.cancel(); showing = false; problem = nil; view.reset()
        let old = task, side = side
        task = Task {
            _ = await old?.value
            var fails = 0
            while !Task.isCancelled {
                await hub.camera.showLive(side)
                let stream = LiveStream(host: hub.camera.host, port: hub.camera.rtspPort)
                do {
                    for try await f in stream.frames() { if Task.isCancelled { break }; if view.show(f), !showing { showing = true; problem = nil; fails = 0 } }
                } catch { fails += 1; if fails > 2 { problem = (error as? CameraError)?.errorDescription ?? error.localizedDescription } }
                stream.stop()
                if !Task.isCancelled { showing = false; try? await Task.sleep(nanoseconds: 1_200_000_000) }
            }
        }
    }
    func stop() { task?.cancel(); showing = false }
}

struct LiveView: View {
    @Binding var tab: Int
    @Binding var camera: Bool
    @EnvironmentObject private var hub: Hub
    @EnvironmentObject private var saver: Saver
    @StateObject private var live = LiveModel()
    @Environment(\.scenePhase) private var phase
    @Environment(\.verticalSizeClass) private var tall
    @State private var note: String?
    @State private var visible = false
    @State private var snapping = false

    var body: some View {
        Group { if tall == .compact, hub.link == .ready { picture.ignoresSafeArea().toolbar(.hidden, for: .tabBar) } else { upright } }
            .background(Color.night)
            .onAppear {
                visible = true; begin()
                #if DEBUG
                if Launch.value("-side") != nil { live.start(hub, .rear) }
                if Launch.value("-last") != nil { saver.saveLast(30, side: .front); say("Marked. The 4K clip saves itself once the camera finishes this minute.") }
                #endif
            }.onDisappear { visible = false; live.stop() }
            .onChange(of: hub.link) { _ in begin() }
            .onChange(of: phase) { $0 == .active ? begin() : live.stop() }
    }
    private func begin() { if visible, hub.link == .ready, phase != .background { live.start(hub) } else { live.stop() } }

    private var picture: some View {
        ZStack {
            Surface(view: live.view)
            if let p = live.problem, !live.showing { VStack(spacing: 12) { Text(p).multilineTextAlignment(.center); Button("Try again") { live.start(hub) }.buttonStyle(Pill()) }.padding(20) }
            else if !live.showing { ProgressView("Opening the live view").tint(.white) }
        }.background(.black).accessibilityElement(children: .contain).accessibilityLabel("Live view, \(live.side == .front ? "front" : "rear") camera")
    }
    private var upright: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Header(title: "Live", camera: $camera)
                if hub.link != .ready { ConnectCard() } else {
                    picture.aspectRatio(16 / 9, contentMode: .fit).padding(.horizontal, -20)
                    HStack(spacing: 10) { ForEach(Side.allCases, id: \.self) { tile($0) } }
                    Button {
                        saver.saveLast(30, side: live.side)
                        say("Marked. The 4K clip saves itself once the camera finishes this minute.")
                    } label: { Text("Save last 30 seconds").font(.title3.weight(.bold)) }.buttonStyle(Pill(fill: .sky, ink: .ink, height: 72, wide: true))
                    HStack(spacing: 10) {
                        Button("Photo") { snap() }.buttonStyle(Pill(height: 54, wide: true)).disabled(snapping)
                        Button("Playback") { tab = 0 }.buttonStyle(Pill(height: 54, wide: true))
                        Button("Events") { tab = 1 }.buttonStyle(Pill(height: 54, wide: true))
                    }
                    if let n = note { Banner(icon: "info.circle", text: n) }
                    if let c = hub.card { Text("Card \(Int((c.used / c.total * 100).rounded()))% full").font(.subheadline).foregroundStyle(Color.soft) }
                }
            }.padding(.horizontal, 20).padding(.bottom, 24)
        }
    }
    private func tile(_ s: Side) -> some View {
        let on = live.side == s
        return Button { if !on { live.start(hub, s) } } label: {
            Picture(file: hub.library.drives.first?.shots.dropLast().last?.file(s)).frame(height: 92).clipShape(RoundedRectangle(cornerRadius: 14))
                .overlay { RoundedRectangle(cornerRadius: 14).stroke(on ? Color.sky : .clear, lineWidth: 3) }
                .overlay(alignment: .bottomLeading) { Text(s == .front ? "Front" : "Rear").font(.subheadline.weight(.semibold)).foregroundStyle(on ? Color.ink : .white).padding(.horizontal, 10).padding(.vertical, 4).background(on ? Color.sky : .night, in: RoundedRectangle(cornerRadius: 8)).padding(8) }
        }.buttonStyle(.plain).accessibilityLabel(s == .front ? "Front camera" : "Rear camera").accessibilityAddTraits(on ? .isSelected : [])
    }
    private func say(_ t: String) { withAnimation { note = t } }
    private func snap() {
        snapping = true; say("Taking a photo on the camera")
        Task {
            defer { snapping = false }
            do { try await Saver.toPhotos(try await hub.camera.photo()); say("Photo saved to your photo library.") }
            catch { say((error as? CameraError) == .cancelled ? "Allow Dashcam to add photos in Settings, then try again." : "The camera didn't hand over a photo. \(error.localizedDescription)") }
        }
    }
}

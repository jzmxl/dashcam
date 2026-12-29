import XCTest
@testable import DashKit

/// Timing with a full-size 4K minute at the camera's real speed. Set DASH_HEAVY=1 with fakecam.py --speed 3 on the heavy footage.
final class HeavyTests: XCTestCase {
    func testTwentySeconds() async throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment["DASH_HEAVY"] == nil, "timing only")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let c = Camera(host: "127.0.0.1", httpPort: 8099); try await c.pair {}
        let f = Library(files: try await c.files()).drives[1].shots[3].front!, size = try await c.size(f)
        let r = try ClipReader(folder: dir, name: f.name, size: size, traffic: Traffic()) { try await c.bytes(f.path, $0).data }
        var t = Date(); let m = try await r.index(); print("HEAVY index \(-t.timeIntervalSinceNow)s, \(size / 1_000_000) MB, \(m.duration)s")
        t = Date(); _ = try await r.read(3_000_000..<4_500_000); print("HEAVY first half second of video \(-t.timeIntervalSinceNow)s")
        let p = Cutter.Part(reader: r, movie: m, from: 20, to: 40), z = await Cutter.measure([p]); print("HEAVY cut is \(z.total / 1_000_000) MB")
        t = Date(); try await Cutter.save([p], recorded: f.start, to: URL(fileURLWithPath: "/tmp/heavy-cut.mp4")); print("HEAVY 20 s saved in \(-t.timeIntervalSinceNow)s")
    }
}

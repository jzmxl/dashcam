import XCTest
@testable import DashKit

final class OfflineTests: XCTestCase {
    func file(_ s: String) -> CamFile { CamFile(name: s, folder: "//mnt/sd/Normal/Front", size: 1)! }

    func testSigning() {
        XCTAssertEqual(md5Hex(""), "d41d8cd98f00b204e9800998ecf8427e")
        XCTAssertEqual(md5Hex(String(repeating: "a", count: 200)), "887f30b43b2867f4a9accceee7d16e6c")
        XCTAssertTrue(Signing.pairKey("1935132").hasPrefix("b2426fa0"), "matches a published capture from a real camera")
        XCTAssertTrue(Signing.pairKey("1609430587").hasPrefix("6a75e504"))
    }
    func testNamesAndThumbnails() {
        let f = file("NO20260304-210826-000196F.MP4")
        XCTAssertEqual(f.thumbnailPath, "//mnt/sd/Normal/.s_Front/NO20260304-210826-000196F.THM")
        XCTAssertEqual(f.kind, .drive); XCTAssertEqual(f.side, .front)
        XCTAssertNil(CamFile(name: "NO20260304-210826-000196F.THM", folder: "//mnt/sd/Normal/.s_Front", size: 1))
        XCTAssertNil(CamFile(name: "../NO20260304-210826-000196F.MP4", folder: "/mnt", size: 1))
        XCTAssertNil(CamFile(name: "NO20269904-210826-000196F.MP4", folder: "/mnt", size: 1))
    }
    func testDrives() {
        var names: [String] = []
        for i in 0..<5 { names += [String(format: "NO20260304-10%02d00-%06dF.MP4", i, i), String(format: "NO20260304-10%02d01-%06dR.MP4", i, i + 1)] }
        names += ["NO20260304-113000-000009F.MP4", "EV20260304-100230-000050F.MP4", "PA20260304-120000-000051F.MP4"]
        let l = Library(files: names.map(file))
        XCTAssertEqual(l.drives.count, 2); XCTAssertEqual(l.clipLength, 60)
        let d = l.drives[1]
        XCTAssertEqual(d.shots.count, 5); XCTAssertTrue(d.shots.allSatisfy { $0.front != nil && $0.rear != nil })
        XCTAssertEqual(d.marks.count, 1); XCTAssertEqual(l.events.map(\.kind), [.parked, .event]); XCTAssertEqual(d.length, 300)
        XCTAssertEqual(d.locate(130).index, 2); XCTAssertEqual(d.locate(130).offset, 10); XCTAssertEqual(d.locate(9999).index, 4)
    }
    func testRearOnlyAndMissingRear() {
        let l = Library(files: ["NO20260304-100000-000001R.MP4", "NO20260304-100100-000002F.MP4", "NO20260304-100200-000003F.MP4", "NO20260304-100200-000004R.MP4"].map(file))
        XCTAssertEqual(l.drives.count, 1); XCTAssertEqual(l.drives[0].shots.map { $0.front == nil ? 1 : 0 }, [1, 0, 0]); XCTAssertNil(l.drives[0].shots[1].rear)
    }
    func testBrokenReplies() {
        let r = Reply("{\"ResultCode\":\"0\",\"Result\":[{\"path\":\"\\/mnt\\/sd\",\"name\":\"a\",\"size\":\"12\"},\n]}")
        XCTAssertTrue(r.ok); XCTAssertEqual(r.objects.count, 1); XCTAssertEqual(Reply.field("path", in: r.objects[0]), "/mnt/sd")
        XCTAssertEqual(Reply("{\"ResultCode\": -6677}").code, -6677); XCTAssertNil(Reply("<html>").code)
    }
    func testRubbishIsNotAMovie() async {
        for bytes in [Data(), Data(count: 5000), Data("not a video at all, really".utf8)] {
            do { _ = try await Movie.load(size: Int64(bytes.count)) { bytes.subdata(in: Int($0.lowerBound)..<Int($0.upperBound)) }; XCTFail() } catch { XCTAssertEqual(error as? CameraError, .stillRecording) }
        }
    }
}

import XCTest
@testable import PeaceDeskHostKit

final class VirtualDisplayRequestTests: XCTestCase {
    private func fitting(_ width: Double, _ height: Double, scale: Double = 1, refreshRate: Double = 60, isHDR: Bool = false) throws -> VirtualDisplayRequest {
        try .fitting(width: width, height: height, scale: scale, refreshRate: refreshRate, isHDR: isHDR)
    }

    private func assertFits(_ width: Double, _ height: Double, scale: Double, as expected: (width: Int, height: Int, scale: Int), line: UInt = #line) throws {
        let request = try fitting(width, height, scale: scale)
        XCTAssertEqual([request.width, request.height, request.scale], [expected.width, expected.height, expected.scale], line: line)
    }

    // MARK: 按主控端屏幕挑尺寸

    func testFollowsTheControllersScreen() throws {
        try assertFits(1728, 1117, scale: 2, as: (1728, 1116, 2))
        try assertFits(1512, 982, scale: 2, as: (1512, 982, 2))
        try assertFits(2560, 1440, scale: 2, as: (2560, 1440, 2))
        try assertFits(1920, 1080, scale: 1, as: (1920, 1080, 1))
        try assertFits(1080, 1920, scale: 1, as: (1080, 1920, 1))
    }

    func testAvoidsTheTwoWidthsThatNeverComeOnline() throws {
        try assertFits(3840, 2160, scale: 1, as: (3838, 2160, 1))
        try assertFits(3841, 2160, scale: 1, as: (3838, 2160, 1))
        try assertFits(4096, 2304, scale: 1, as: (4094, 2304, 1))
        try assertFits(3840, 2160, scale: 2, as: (3838, 2160, 2))
        // 高度不受影响
        try assertFits(2160, 3840, scale: 1, as: (2160, 3840, 1))
    }

    /// 1 倍屏像素太多时系统会退回 1080p，同样的像素改用 2 倍就正常。
    func testVeryLargePlainScreenBecomesRetinaWithTheSamePixels() throws {
        try assertFits(5120, 2160, scale: 1, as: (2560, 1080, 2))
        try assertFits(5120, 1440, scale: 1, as: (5120, 1440, 1))
    }

    func testOversizedScreenShrinksInProportionAndTinyOneGrows() throws {
        try assertFits(6720, 3780, scale: 2, as: (3838, 2160, 2))
        try assertFits(3780, 6720, scale: 2, as: (2160, 3840, 2))
        try assertFits(300, 200, scale: 1, as: (640, 480, 1))
        try assertFits(90_000, 10, scale: 1, as: (7680, 480, 1))
        // 2 倍屏太小会退回 1 倍。放大要照原来的形状，不然四周有黑边。
        try assertFits(640, 420, scale: 2, as: (822, 540, 2))
        try assertFits(700, 600, scale: 2, as: (800, 684, 2))
        try assertFits(640, 700, scale: 2, as: (730, 800, 2))
        try assertFits(800, 540, scale: 2, as: (800, 540, 2))
    }

    func testRefreshRateAndHDRFollowTheControllersScreen() throws {
        for (hertz, expected) in [(60, .hz60), (59.94, .hz60), (75, .hz60), (120, .hz120), (144, .hz120), (240, .hz120), (0, .hz60)] as [(Double, VirtualDisplayRequest.RefreshRate)] {
            XCTAssertEqual(try fitting(1920, 1080, refreshRate: hertz).refreshRate, expected, "\(hertz)")
        }
        XCTAssertEqual(try fitting(1920, 1080, refreshRate: .nan).refreshRate, .hz60)
        XCTAssertTrue(try fitting(1920, 1080, isHDR: true).isHDR)
        XCTAssertFalse(try fitting(1920, 1080).isHDR)
    }

    /// 尺寸来自网络，什么值都可能有。
    func testNonsenseScreenIsRefusedInsteadOfCrashing() {
        for bad in [Double.nan, .infinity, -.infinity, 0, -1, 1e300, .leastNonzeroMagnitude] {
            XCTAssertThrowsError(try fitting(bad, 1080), "\(bad)")
            XCTAssertThrowsError(try fitting(1920, bad), "\(bad)")
            XCTAssertThrowsError(try fitting(1920, 1080, scale: bad), "\(bad)")
        }
    }

    func testEveryPlausibleScreenGivesAUsableSize() throws {
        for scale in [1.0, 1.25, 1.5, 2, 3] {
            for width in stride(from: 320.0, through: 8_200, by: 97) {
                for height in stride(from: 200.0, through: 8_200, by: 211) {
                    let request = try fitting(width, height, scale: scale)
                    XCTAssertEqual(request.width % 2 + request.height % 2, 0)
                    XCTAssertFalse([3_840, 4_096].contains(request.width))
                    XCTAssertLessThanOrEqual(max(request.pixelWidth, request.pixelHeight), 7_680)
                    XCTAssertLessThanOrEqual(min(request.pixelWidth, request.pixelHeight), 4_320)
                }
            }
        }
    }

    // MARK: 收到的请求

    private func decode(_ json: String) throws -> VirtualDisplayRequest { try JSONDecoder().decode(VirtualDisplayRequest.self, from: Data(json.utf8)) }

    func testRequestSurvivesCoding() throws {
        let request = try VirtualDisplayRequest(width: 1728, height: 1116, scale: 2, refreshRate: .hz120, isHDR: true)
        XCTAssertEqual(try JSONDecoder().decode(VirtualDisplayRequest.self, from: JSONEncoder().encode(request)), request)
        XCTAssertEqual(try decode(#"{"width":1728,"height":1116,"scale":2,"refreshRate":120,"isHDR":true}"#), request)
        XCTAssertEqual(request.pixelWidth, 3456)
        XCTAssertEqual(request.pixelHeight, 2232)
    }

    func testRequestOutsideTheRulesIsRefused() {
        for (reason, json) in [
            ("奇数宽", #"{"width":1727,"height":1116,"scale":2,"refreshRate":60,"isHDR":false}"#),
            ("奇数高", #"{"width":1728,"height":1117,"scale":2,"refreshRate":60,"isHDR":false}"#),
            ("不上线的宽度", #"{"width":3840,"height":2160,"scale":1,"refreshRate":60,"isHDR":false}"#),
            ("不上线的宽度", #"{"width":4096,"height":2160,"scale":1,"refreshRate":60,"isHDR":false}"#),
            ("太小", #"{"width":320,"height":200,"scale":1,"refreshRate":60,"isHDR":false}"#),
            ("负数", #"{"width":-1728,"height":1116,"scale":1,"refreshRate":60,"isHDR":false}"#),
            ("乘以倍率会溢出", #"{"width":9223372036854775806,"height":9223372036854775806,"scale":2,"refreshRate":60,"isHDR":false}"#),
            ("像素太多", #"{"width":5000,"height":3000,"scale":2,"refreshRate":60,"isHDR":false}"#),
            ("倍率不到 1", #"{"width":1728,"height":1116,"scale":0,"refreshRate":60,"isHDR":false}"#),
            ("没有这种倍率", #"{"width":1728,"height":1116,"scale":3,"refreshRate":60,"isHDR":false}"#),
            ("没有这种刷新率", #"{"width":1728,"height":1116,"scale":2,"refreshRate":75,"isHDR":false}"#),
            ("缺字段", #"{"width":1728,"height":1116}"#),
            ("不是对象", "[]"),
        ] {
            XCTAssertThrowsError(try decode(json), reason)
        }
    }

    // MARK: 身份

    /// 系统按身份恢复上次的模式，同一身份又只能有一块屏：只要有一项不同，身份就必须不同。
    func testEveryDifferentScreenHasItsOwnIdentity() throws {
        var seen: Set<VirtualDisplayIdentity> = [], count = 0
        for (width, height) in [(1728, 1116), (1728, 1118), (1730, 1116), (1116, 1728), (640, 480), (3838, 2160), (7680, 4320), (4320, 7680)] {
            for scale in [1, 2] {
                for refreshRate in [VirtualDisplayRequest.RefreshRate.hz60, .hz120] {
                    guard let request = try? VirtualDisplayRequest(width: width, height: height, scale: scale, refreshRate: refreshRate, isHDR: false) else { continue }
                    for range in [VirtualDisplayDynamicRange.standard, .toneMappedHDR, .referenceHDR] {
                        for isSalted in [false, true] {
                            for slot in [nil, 1, 2] {
                                seen.insert(VirtualDisplaySpec(request: request, dynamicRange: range, isSalted: isSalted, slot: slot).identity)
                                count += 1
                            }
                        }
                    }
                }
            }
        }
        XCTAssertEqual(seen.count, count)
        XCTAssertGreaterThan(count, 100)
    }

    /// 同样的屏每次都用同一个身份，系统才认得出它；厂商编号不能和真显示器撞上。
    func testIdentityIsStableAndNeverARealMonitors() throws {
        let request = try VirtualDisplayRequest(width: 1728, height: 1116, scale: 2, refreshRate: .hz60, isHDR: false)
        let spec = VirtualDisplaySpec(request: request, dynamicRange: .standard, isSalted: false)
        XCTAssertEqual(spec.identity, VirtualDisplaySpec(request: request, dynamicRange: .standard, isSalted: false).identity)
        XCTAssertNotEqual(spec.identity.serial, 0)
        XCTAssertEqual(spec.identity.product, 1, "变了的话，系统替它记着的位置就都白记了")
        // 真显示器的厂商编号是三个 5 位字母，最高位总是 0
        XCTAssertEqual(spec.identity.vendor >> 15, 1)
    }
}

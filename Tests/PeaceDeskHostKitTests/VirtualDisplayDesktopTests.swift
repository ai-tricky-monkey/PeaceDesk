import CoreGraphics
import XCTest
@testable import PeaceDeskHostKit

/// 排列怎么算，以及只读的系统调用。改排列的系统调用只能在被控端上试。
final class VirtualDisplayDesktopTests: XCTestCase {
    private typealias Screen = VirtualDisplayDesktop.Screen

    func testMakingAScreenMainMovesEverythingTogether() {
        let screens = [
            Screen(id: 1, x: 0, y: 0, isMain: true, isMirroring: false), Screen(id: 2, x: -1080, y: -200, isMain: false, isMirroring: false),
            Screen(id: 3, x: 0, y: 0, isMain: false, isMirroring: true), Screen(id: 9, x: 1728, y: 37, isMain: false, isMirroring: false),
        ]
        XCTAssertEqual(
            VirtualDisplayDesktop.placements(makingMain: 9, in: screens),
            [.init(id: 1, x: -1728, y: -37), .init(id: 2, x: -2808, y: -237), .init(id: 9, x: 0, y: 0)])
        XCTAssertNil(VirtualDisplayDesktop.placements(makingMain: 8, in: screens), "还没上线")
        XCTAssertNotNil(VirtualDisplayDesktop.placements(makingMain: 9, in: [Screen(id: 9, x: .min, y: .max, isMain: false, isMirroring: false), Screen(id: 1, x: .max, y: .min, isMain: true, isMirroring: false)]))
    }

    func testReadingTheRealDesktop() async {
        let desktop = VirtualDisplayDesktop.live
        // 锁屏或没接显示器时可能一块都没有。
        for screen in desktop.screens() where screen.isMain {
            XCTAssertEqual([screen.x, screen.y], [0, 0])
            XCTAssertGreaterThan(desktop.reading(screen.id)?.pixelWidth ?? 0, 0)
        }
    }

    /// 只查不换。高清模式默认不列出来，漏掉它们的话，停在 1 倍模式的虚拟屏就换不回来。
    func testRetinaModeCanBePickedOut() throws {
        let main = CGMainDisplayID(), options = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        let modes = CGDisplayCopyAllDisplayModes(main, options) as? [CGDisplayMode] ?? []
        let requests = modes.filter { $0.pixelWidth == 2 * $0.width && $0.refreshRate == 60 }.compactMap { try? VirtualDisplayRequest(width: $0.width, height: $0.height, scale: 2, refreshRate: .hz60, isHDR: false) }
        guard let request = requests.first else { throw XCTSkip("主屏没有合适的高清模式") }
        let found = try XCTUnwrap(VirtualDisplayDesktop.mode(of: main, matching: request))
        XCTAssertEqual([found.width, found.height, found.pixelWidth, found.pixelHeight], [request.width, request.height, request.pixelWidth, request.pixelHeight])
    }

    /// 屏随时可能消失，拿着旧编号去问不能崩，也不能当成还在。
    func testAskingAboutAMissingScreenIsHarmless() async throws {
        let missing: CGDirectDisplayID = 987_654
        XCTAssertFalse(VirtualDisplayDesktop.live.screens().contains { $0.id == missing })
        XCTAssertNil(VirtualDisplayDesktop.live.reading(missing))
        XCTAssertNil(VirtualDisplayDesktop.mode(of: missing, matching: try VirtualDisplayRequest(width: 1728, height: 1116, scale: 2, refreshRate: .hz60, isHDR: false)))
        let headroom = await VirtualDisplayDesktop.live.headroom(missing)
        XCTAssertNil(headroom)
    }
}

@testable import PeaceDeskHostKit
import PeaceDeskCore
import XCTest

final class HostVirtualDisplaysTests: XCTestCase {
    func testAskingForTheControllersScreen() throws {
        let wish = VirtualDisplayWish(shape: .init(width: 1_728, height: 1_116, scale: 2), framesPerSecond: 120, wantsHDR: false)
        XCTAssertEqual(try HostVirtualDisplays.request(for: wish), try VirtualDisplayRequest(width: 1_728, height: 1_116, scale: 2, refreshRate: .hz120, isHDR: false))
    }
}

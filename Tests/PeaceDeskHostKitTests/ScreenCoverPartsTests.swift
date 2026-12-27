import CoreGraphics
import XCTest
@testable import PeaceDeskHostKit

/// 遮屏要问系统的两件事，只试怎么看懂系统的回答，不真的去问。
final class ScreenCoverPartsTests: XCTestCase {
    // MARK: 锁屏后多久要密码

    func testReadsWhenThePasswordIsRequired() {
        let answers: [(String, PasswordAfterLock)] = [
            ("2026-12-27 03:01:02.345 sysadminctl[4321:98765] screenLock delay is immediate\n", .immediately),
            ("screenLock delay is 0 seconds", .immediately),
            ("2026-12-27 03:01:02.345 sysadminctl[4321:98765] screenLock delay is 300 seconds\n", .later),
            ("screenLock delay is 5.000000 seconds", .later),
            ("2026-12-27 03:01:02.345 sysadminctl[4321:98765] screenLock is off\n", .later),
            ("", .unknown), ("usage: sysadminctl", .unknown), ("screenLock delay is unknown", .unknown), ("screenLock delay is ", .unknown),
        ]
        for (answer, expected) in answers { XCTAssertEqual(PasswordAfterLock(status: answer), expected, answer) }
    }

    // MARK: 锁屏界面画出来了没有

    private let builtIn = CGRect(x: 0, y: 0, width: 1_728, height: 1_117), external = CGRect(x: 1_728, y: -200, width: 2_560, height: 1_440)

    private func isDrawn(_ windows: [(CGRect, Double)]) -> Bool {
        LockScreenPicture.isDrawn(over: [builtIn, external], by: windows.map { .init(frame: $0.0, alpha: $0.1) })
    }

    func testLockScreenMustCoverEveryDisplay() {
        XCTAssertFalse(isDrawn([]))
        XCTAssertFalse(isDrawn([(builtIn, 1)]))
        XCTAssertTrue(isDrawn([(builtIn, 1), (external, 1)]))
        XCTAssertTrue(isDrawn([(builtIn.union(external), 1)]))
        XCTAssertFalse(isDrawn([(builtIn, 1), (external.insetBy(dx: 100, dy: 100), 1)]))
    }

    func testLockScreenThatIsStillFadingInDoesNotCount() {
        XCTAssertFalse(isDrawn([(builtIn, 1), (external, 0.4)]))
        XCTAssertFalse(isDrawn([(builtIn, 1), (external, 1), (external, 0.4)]))
        XCTAssertTrue(isDrawn([(builtIn, 1), (external, 1), (CGRect(x: 0, y: 0, width: 300, height: 40), 0.4)]), "时钟之类的小窗口不用管")
    }

    func testWithoutAnyDisplayThereIsNothingToSee() {
        XCTAssertFalse(LockScreenPicture.isDrawn(over: [], by: [.init(frame: builtIn, alpha: 1)]))
    }
}

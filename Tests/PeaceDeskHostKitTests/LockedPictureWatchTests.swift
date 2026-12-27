import PeaceDeskCore
import XCTest
@testable import PeaceDeskHostKit

/// 锁屏以后看不看得到，什么时候能下结论。
final class LockedPictureWatchTests: XCTestCase {
    private var watch = LockedPictureWatch(untilCertain: 2_000_000, untilBlank: 10_000_000)
    private var now: UInt64 = 1_000_000_000, frameAt: UInt64 = 0, isWaiting = false

    private func screen(_ state: ScreenState) { watch.screenChanged(to: state, at: now) }
    private func frame() { frameAt = now }

    /// 每四分之一秒看一眼，返回这当中下过的结论。
    private func wait(_ seconds: Double) -> [Bool] {
        (0..<Int(seconds * 4)).compactMap { _ in
            now += 250_000
            return watch.conclusion(at: now, frameAt: frameAt, isWaiting: isWaiting)
        }
    }

    func testThePictureOfALockedMacSettlesIt() {
        screen(.locked)
        XCTAssertEqual(wait(1), [])
        frame()
        XCTAssertEqual(wait(1.5), [], "再等一等，别是正好在解锁")
        XCTAssertEqual(wait(1), [false])
        isWaiting = true
        XCTAssertEqual(wait(60), [], "看到过一次就够了，后来断了也不改口")
    }

    func testTenSecondsWithoutAPictureIsBlank() {
        screen(.locked)
        isWaiting = true
        XCTAssertEqual(wait(9.5), [])
        XCTAssertEqual(wait(1), [true])
        XCTAssertEqual(wait(60), [], "说一遍就够")
        isWaiting = false
        frame()
        XCTAssertEqual(wait(3), [false], "后来又有了，就改口")
    }

    /// 锁屏界面自己不动，采集好好的也不来新画面。
    func testAStillLockScreenIsNotBlank() {
        screen(.unlocked)
        frame()
        screen(.locked)
        XCTAssertEqual(wait(60), [], "锁屏之前的那一张，两头都说明不了")
        frame()
        XCTAssertEqual(wait(3), [false], "时钟走了一格")
    }

    /// 锁屏的消息晚到，这时来的可能还是桌面。
    func testAPictureFromTheMomentOfLockingDoesNotCount() {
        screen(.unlocked)
        XCTAssertEqual(wait(1), [])
        screen(.locked)
        XCTAssertEqual(wait(1), [])
        frame()
        XCTAssertEqual(wait(30), [])
    }

    /// 看不到画面，照样能摸黑把密码打对。解开以后的桌面可能比「解锁了」先到，把它当成锁屏的画面，就会对看不到的 Mac 说看得到。
    func testThePictureThatComesWithUnlockingDoesNotCount() {
        screen(.locked)
        isWaiting = true
        XCTAssertEqual(wait(5), [])
        isWaiting = false
        frame()
        XCTAssertEqual(wait(1), [])
        screen(.unlocked)
        XCTAssertEqual(wait(30), [])
    }

    func testOnlyTheTimeSpentLockedCounts() {
        screen(.unlocked)
        isWaiting = true
        XCTAssertEqual(wait(30), [], "没锁的时候没有画面，不关锁屏的事")
        for _ in 0..<3 {
            screen(.locked)
            XCTAssertEqual(wait(6), [], "每锁一次重新算")
            screen(.unlocked)
            XCTAssertEqual(wait(1), [])
        }
        screen(.loginWindow)
        XCTAssertEqual(wait(30), [], "换到别人的登录窗口，本来就录不到")
        isWaiting = false
        frame()
        XCTAssertEqual(wait(30), [])
    }
}

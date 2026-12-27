import PeaceDeskCore
import XCTest
@testable import PeaceDeskHostKit

final class ScreenCoverGuardTests: XCTestCase {
    private var now: UInt64 = 1 << 50
    private lazy var state = ScreenCoverGuard(at: now)
    private var isLocked = false, isInputBlocked = true, isLockScreenDrawn = false
    private var isHostTalking = true

    private var sight: ScreenCoverGuard.Sight { .init(isLocked: { self.isLocked }, isInputBlocked: { self.isInputBlocked }, isLockScreenDrawn: { self.isLockScreenDrawn }) }

    private func hear(_ command: ScreenCoverCommand) -> [ScreenCoverGuard.Step] { state.handle(command, isLocked: { self.isLocked }, at: now) }

    /// 往后走这么久，到了它定的时刻才叫它。返回这段时间里做了什么，不算每半秒一次的核对窗口。
    private func run(for seconds: Double) -> [ScreenCoverGuard.Step] {
        let end = now + UInt64(seconds * 1_000_000)
        var steps: [ScreenCoverGuard.Step] = []
        while let wakeAt = state.wakeAt, wakeAt <= end {
            now = max(now, wakeAt)
            if isHostTalking { _ = hear(.beat) }
            steps += state.tick(at: now, sight)
        }
        now = end
        return steps.filter { $0 != .placeWindows }
    }

    private func cover() {
        XCTAssertEqual(hear(.show), [.show])
        XCTAssertEqual(state.showed(nil, isLocked: isLocked, at: now), isLocked ? [.reply(.shown)] : [.blockInput(true), .reply(.shown)])
    }

    // MARK: 遮上

    func testStaysOutOfSightUntilTold() {
        XCTAssertEqual(hear(.beat), [.reply(.beat)])
        XCTAssertEqual(run(for: 60), [])
        cover()
        XCTAssertEqual(hear(.show), [], "再说一遍也不重来")
        XCTAssertEqual(run(for: 3_600), [])
        XCTAssertFalse(state.isLeaving)
    }

    func testKeepsCheckingThatEveryScreenIsCovered() {
        XCTAssertEqual(state.screensChanged(), [.placeWindows])
        cover()
        XCTAssertEqual(state.screensChanged(), [.placeWindows])
        now += 500_000
        XCTAssertEqual(state.tick(at: now, sight), [.placeWindows])
    }

    func testGivesUpWhenItCannotCover() {
        XCTAssertEqual(hear(.show), [.show])
        XCTAssertEqual(state.showed(.inputNotBlocked, isLocked: false, at: now), [.reply(.failed(.inputNotBlocked)), .exit])
        XCTAssertTrue(state.isLeaving)
        XCTAssertNil(state.wakeAt)
        XCTAssertEqual(hear(.show) + hear(.beat) + hear(.leave(locksFirst: true)) + state.screensChanged() + state.takeBack(at: now), [], "走了就什么都不做了")
    }

    // MARK: 键鼠

    /// 锁着屏时人要输密码，不能挡。
    func testInputIsNotBlockedWhileTheScreenIsLocked() {
        isLocked = true
        cover()
        isInputBlocked = false
        XCTAssertEqual(run(for: 5), [], "没在挡，截获停着也不算出事")
        isLocked = false
        XCTAssertEqual(run(for: 0.5), [.blockInput(true)])
        isInputBlocked = true
        XCTAssertEqual(run(for: 5), [])
        isLocked = true
        XCTAssertEqual(run(for: 0.5), [.blockInput(false)])
    }

    /// 截获坏了，人看不见屏幕却能乱按。
    func testBrokenInputBlockEndsIt() {
        cover()
        isInputBlocked = false
        XCTAssertEqual(run(for: 0.5), [.reply(.failed(.inputNotBlocked)), .lock])
    }

    // MARK: 有人要收回

    func testTakingBackLocksThenGivesInputBackThenLeaves() {
        cover()
        XCTAssertEqual(state.takeBack(at: now), [.reply(.takenBack), .lock])
        XCTAssertEqual(state.takeBack(at: now), [], "多按几下也只做一次")
        XCTAssertEqual(run(for: 1), [], "没锁好之前不还键鼠，也不撤")
        isLocked = true
        XCTAssertEqual(state.lockFinished(true, at: now), [.blockInput(false)])
        XCTAssertEqual(run(for: 0.3), [], "锁屏界面还没画出来")
        isLockScreenDrawn = true
        XCTAssertEqual(run(for: 0.4), [], "还在淡入")
        XCTAssertEqual(run(for: 0.2), [.exit])
    }

    /// 淡入到一半又看不出来了，重新算。
    func testWaitsForTheLockScreenToSettle() {
        cover()
        _ = state.takeBack(at: now)
        isLocked = true
        _ = state.lockFinished(true, at: now)
        isLockScreenDrawn = true
        XCTAssertEqual(run(for: 0.4), [])
        isLockScreenDrawn = false
        XCTAssertEqual(run(for: 0.1), [])
        isLockScreenDrawn = true
        XCTAssertEqual(run(for: 0.4), [])
        XCTAssertEqual(run(for: 0.2), [.exit])
    }

    func testUnrecognisedLockScreenCountsAsDrawnAfterTwoSeconds() {
        cover()
        _ = state.takeBack(at: now)
        isLocked = true
        _ = state.lockFinished(true, at: now)
        XCTAssertEqual(run(for: 1.9), [])
        XCTAssertEqual(run(for: 0.2), [.exit])
    }

    func testSomeoneUnlockingRightAwayNeedNotWait() {
        cover()
        _ = state.takeBack(at: now)
        _ = state.lockFinished(true, at: now)
        isLocked = false
        XCTAssertEqual(run(for: 0.1), [.exit])
    }

    // MARK: 不能把人关在外面

    func testLeavesEvenIfTheScreenWouldNotLock() {
        cover()
        _ = state.takeBack(at: now)
        XCTAssertEqual(state.lockFinished(false, at: now), [.exit])
    }

    func testLeavesAfterEightSecondsEvenIfLockingHangs() {
        cover()
        _ = state.takeBack(at: now)
        XCTAssertEqual(run(for: 7.9), [])
        XCTAssertEqual(run(for: 0.2), [.exit])
        XCTAssertEqual(state.lockFinished(true, at: now), [])
    }

    func testHostThatGoesSilentIsLockedAwayAndEnded() {
        cover()
        isHostTalking = false
        XCTAssertEqual(run(for: 9.9), [])
        XCTAssertEqual(run(for: 0.2), [.lock])
        XCTAssertEqual(run(for: 7.9), [.killHost, .exit], "锁屏也卡住了，还是要撤，前后不超过十八秒")
    }

    func testHostThatDiesIsNotKilled() {
        cover()
        XCTAssertEqual(state.lockThenLeave(at: now), [.lock])
        isLocked = true
        isLockScreenDrawn = true
        XCTAssertEqual(state.lockFinished(true, at: now), [.blockInput(false)])
        XCTAssertEqual(run(for: 1), [.exit])
    }

    /// 还没黑过，桌面没变样，不用锁，也不用怪被控端。
    func testLeavesQuietlyIfItNeverCovered() {
        XCTAssertEqual(state.lockThenLeave(at: now), [.exit])
        state = ScreenCoverGuard(at: now)
        isHostTalking = false
        XCTAssertEqual(run(for: 10.1), [.exit])
        state = ScreenCoverGuard(at: now)
        XCTAssertEqual(hear(.leave(locksFirst: true)), [.exit])
        state = ScreenCoverGuard(at: now)
        XCTAssertEqual(hear(.leave(locksFirst: false)), [.exit])
    }

    // MARK: 被控端叫它走

    func testLeavesAtOnceWhenNotLocked() {
        cover()
        XCTAssertEqual(hear(.leave(locksFirst: false)), [.exit])
    }

    func testWaitsForTheLockScreenWhenAlreadyLocked() {
        cover()
        isLocked = true
        isLockScreenDrawn = true
        XCTAssertEqual(hear(.leave(locksFirst: false)), [.blockInput(false)])
        XCTAssertEqual(run(for: 0.4), [])
        XCTAssertEqual(run(for: 0.2), [.exit])
    }

    func testLocksFirstWhenTold() {
        cover()
        XCTAssertEqual(hear(.leave(locksFirst: true)), [.lock])
        XCTAssertEqual(hear(.leave(locksFirst: false)), [], "正在锁，不能因为又说了一声就提前露出来")
        XCTAssertEqual(state.lockThenLeave(at: now), [])
    }
}

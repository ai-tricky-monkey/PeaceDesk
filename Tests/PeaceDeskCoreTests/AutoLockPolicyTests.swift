import XCTest
@testable import PeaceDeskCore

/// 时间都是微秒。
final class AutoLockPolicyTests: XCTestCase {
    private let second: UInt64 = 1_000_000
    private let none = AutoLockPolicy.Decision(locksScreen: false, nextCheck: nil)
    private let lock = AutoLockPolicy.Decision(locksScreen: true, nextCheck: nil)

    private func connectedPolicy() -> AutoLockPolicy {
        var policy = AutoLockPolicy()
        XCTAssertEqual(policy.handle(.connected, at: 0), none)
        return policy
    }

    func testControllerLeavingOnPurposeLocksAtOnce() {
        var policy = connectedPolicy()
        XCTAssertEqual(policy.handle(.controllerLeft, at: 5 * second), lock)
        XCTAssertEqual(policy.check(at: 100 * second), none, "锁一次就够了")
    }

    func testLostConnectionLocksOnlyAfterThirtySecondsWithoutReturning() {
        var policy = connectedPolicy()
        let waiting = AutoLockPolicy.Decision(locksScreen: false, nextCheck: 40 * second)
        XCTAssertEqual(policy.handle(.connectionLost, at: 10 * second), waiting)
        XCTAssertEqual(policy.check(at: 40 * second - 1), waiting)
        XCTAssertEqual(policy.check(at: 40 * second), lock)
        XCTAssertEqual(policy.check(at: 41 * second), none)
    }

    func testReconnectingInTimeCancelsTheLockAndTheNextLossStartsOver() {
        var policy = connectedPolicy()
        _ = policy.handle(.connectionLost, at: 10 * second)
        XCTAssertEqual(policy.handle(.connected, at: 39 * second), none)
        XCTAssertEqual(policy.check(at: 60 * second), none)
        XCTAssertEqual(policy.handle(.connectionLost, at: 70 * second).nextCheck, 100 * second)
    }

    /// 断线时按下「断开」：不用再等满 30 秒。
    func testLeavingWhileDisconnectedLocksAtOnce() {
        var policy = connectedPolicy()
        _ = policy.handle(.connectionLost, at: 10 * second)
        XCTAssertEqual(policy.handle(.controllerLeft, at: 12 * second), lock)
    }

    func testUnfinishedSessionFoundAtLaunchLocksAtOnce() {
        var policy = AutoLockPolicy()
        XCTAssertEqual(policy.handle(.previousSessionUnfinished, at: 0), lock)
        XCTAssertEqual(policy.check(at: 60 * second), none)
    }

    /// 主控端连得比启动检查还快：已经有人在用，不能再锁。
    func testUnfinishedSessionReportedWhileConnectedIsIgnored() {
        var policy = connectedPolicy()
        XCTAssertEqual(policy.handle(.previousSessionUnfinished, at: 1), none)
        XCTAssertEqual(policy.handle(.connectionLost, at: 10 * second).nextCheck, 40 * second)
    }

    // MARK: 主动断开后过一会儿再锁

    private func leftPolicy(at time: UInt64 = 0) -> AutoLockPolicy {
        var policy = connectedPolicy()
        policy.delay = 60 * second
        XCTAssertEqual(policy.handle(.controllerLeft, at: time), AutoLockPolicy.Decision(locksScreen: false, nextCheck: time + 60 * second))
        return policy
    }

    func testLeavingWithADelayLocksWhenItIsOver() {
        var policy = leftPolicy(at: 10 * second)
        XCTAssertTrue(policy.hasControllerLeft)
        XCTAssertEqual(policy.check(at: 70 * second - 1).locksScreen, false)
        XCTAssertEqual(policy.check(at: 70 * second), lock)
        XCTAssertFalse(policy.hasControllerLeft)
        XCTAssertEqual(policy.check(at: 71 * second), none)
    }

    func testComingBackDuringTheDelayCancelsTheLock() {
        var policy = leftPolicy()
        XCTAssertEqual(policy.handle(.connected, at: 59 * second), none)
        XCTAssertEqual(policy.check(at: 100 * second), none)
        policy.delay = 0
        XCTAssertEqual(policy.handle(.controllerLeft, at: 200 * second), lock, "每次断开都照当时的设置")
    }

    /// 被控端要退出、停止接受连接，或者换了一台来。
    func testNobodyToWaitForLocksAtOnce() {
        var waiting = leftPolicy()
        XCTAssertEqual(waiting.handle(.controllerWillNotReturn, at: second), lock)
        XCTAssertEqual(waiting.handle(.controllerWillNotReturn, at: 2 * second), none, "锁一次就够了")
        var connected = connectedPolicy()
        connected.delay = 60 * second
        XCTAssertEqual(connected.handle(.controllerWillNotReturn, at: second), lock)
    }

    /// 有人回到那台 Mac 前面，锁过又解开在用，到点不能把他锁在外面。
    func testAScreenLockedDuringTheDelayIsNotLockedAgain() {
        var policy = leftPolicy()
        XCTAssertEqual(policy.handle(.screenLocked, at: 30 * second), none)
        XCTAssertEqual(policy.check(at: 60 * second), none)
        XCTAssertEqual(policy.handle(.controllerWillNotReturn, at: 61 * second), none)
        var lost = connectedPolicy()
        _ = lost.handle(.connectionLost, at: 0)
        XCTAssertEqual(lost.handle(.screenLocked, at: second).nextCheck, 30 * second, "断线的三十秒照旧")
        var connected = connectedPolicy()
        XCTAssertEqual(connected.handle(.screenLocked, at: 0), none)
        XCTAssertTrue(connected.isConnected)
    }

    func testTheDelayDoesNotApplyToALostConnection() {
        var policy = connectedPolicy()
        policy.delay = 300 * second
        XCTAssertEqual(policy.handle(.connectionLost, at: 0).nextCheck, 30 * second)
        XCTAssertEqual(policy.check(at: 30 * second), lock)
    }

    func testRepeatedGoodbyesDoNotPostponeTheLock() {
        var policy = leftPolicy()
        XCTAssertEqual(policy.handle(.controllerLeft, at: 30 * second).nextCheck, 60 * second)
        XCTAssertEqual(policy.handle(.connectionLost, at: 40 * second).nextCheck, 60 * second)
    }

    func testTakeoverNeverLocks() {
        var policy = connectedPolicy()
        XCTAssertEqual(policy.handle(.takenOver, at: 5 * second), none)
        XCTAssertEqual(policy.check(at: 500 * second), none)
        // 旧的主控端已经断线、还在等它回来时被接管，也不能到点就锁。
        _ = policy.handle(.connectionLost, at: 510 * second)
        XCTAssertEqual(policy.handle(.takenOver, at: 515 * second), none)
        XCTAssertEqual(policy.check(at: 600 * second), none)
        // 接管的那个会话自己断线，仍按断线算。
        XCTAssertEqual(policy.handle(.connectionLost, at: 700 * second).nextCheck, 730 * second)
    }

    func testNothingLocksWhileConnected() {
        var policy = connectedPolicy()
        for minute in 1...60 as ClosedRange<UInt64> { XCTAssertEqual(policy.check(at: minute * 60 * second), none) }
    }

    func testSwitchedOffNeverLocks() {
        for event in [AutoLockPolicy.Event.controllerLeft, .controllerWillNotReturn, .connectionLost, .takenOver] {
            var policy = AutoLockPolicy(isEnabled: false)
            policy.delay = 10 * second
            _ = policy.handle(.connected, at: 0)
            XCTAssertEqual(policy.handle(event, at: second), none, "\(event)")
            XCTAssertEqual(policy.check(at: 100 * second), none, "\(event)")
        }
        var policy = AutoLockPolicy(isEnabled: false)
        XCTAssertEqual(policy.handle(.previousSessionUnfinished, at: 0), none)
    }

    /// 以前断线后还算连着：遮着屏幕时断网，黑幕等不到锁屏，一直不撤。
    func testALostConnectionIsNoLongerConnectedEvenWhenSwitchedOff() {
        for isEnabled in [true, false] {
            var policy = AutoLockPolicy(isEnabled: isEnabled)
            _ = policy.handle(.connected, at: 0)
            _ = policy.handle(.connectionLost, at: second)
            XCTAssertFalse(policy.isConnected, "\(isEnabled)")
            _ = policy.handle(.connected, at: 2 * second)
            XCTAssertTrue(policy.isConnected, "\(isEnabled)")
        }
    }

    func testSwitchingOffWhileWaitingAbandonsTheLock() {
        var policy = connectedPolicy()
        _ = policy.handle(.connectionLost, at: 0)
        policy.isEnabled = false
        XCTAssertEqual(policy.check(at: 30 * second), none)
        policy.isEnabled = true
        XCTAssertEqual(policy.check(at: 31 * second), none, "关掉时已经放弃，不能过后又锁")

        var left = leftPolicy()
        left.isEnabled = false
        left.isEnabled = true
        XCTAssertEqual(left.check(at: 60 * second), none)
    }

    /// 实时通道先发现断线，TLS 通道过一会儿才报：不能因此推迟锁屏。
    func testRepeatedLossReportsDoNotPostponeTheLock() {
        var policy = connectedPolicy()
        _ = policy.handle(.connectionLost, at: 0)
        XCTAssertEqual(policy.handle(.connectionLost, at: 20 * second).nextCheck, 30 * second)
        XCTAssertEqual(policy.handle(.connectionLost, at: 30 * second), lock, "到点时恰好又报一次断线，也要锁")
    }

    /// 锁完之后人回到机器前解了锁，迟到的断线消息不能把他再锁在外面。
    func testLateReportsAfterLockingAreIgnored() {
        var policy = connectedPolicy()
        XCTAssertEqual(policy.handle(.controllerLeft, at: 0), lock)
        XCTAssertEqual(policy.handle(.connectionLost, at: 10 * second), none)
        XCTAssertEqual(policy.handle(.controllerLeft, at: 11 * second), none)
        XCTAssertEqual(policy.check(at: 100 * second), none)
    }
}

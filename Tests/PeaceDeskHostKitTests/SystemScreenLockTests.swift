import PeaceDeskCore
import Synchronization
import XCTest
@testable import PeaceDeskHostKit

final class SystemScreenLockTests: SystemTestCase {
    /// 一台假的 Mac：三种锁屏办法各自让它变成什么样由测试决定。
    private final class FakeMac: Sendable {
        typealias Effect = @Sendable (inout ScreenLock.Console) -> Void
        struct State {
            var console = ScreenLock.Console(isLocked: false, isMarkedLocked: false, isOnScreen: true)
            var attempts: [ScreenLock.Method] = []
            var pressed: [InputEvent] = []
            var reads = 0
            var notify: (@Sendable () -> Void)?
        }
        let state = Mutex(State())

        var attempts: [ScreenLock.Method] { state.withLock { $0.attempts } }

        func screenLock(systemCall: Effect? = { _ in }, shortcut: @escaping Effect = { _ in }, displaySleep: @escaping Effect = { _ in },
                        verifyWithin: Duration = .milliseconds(150), watchInterval: Duration = .milliseconds(5)) -> ScreenLock {
            let system = ScreenLock.System(
                readConsole: {
                    self.state.withLock {
                        $0.reads += 1
                        return $0.console
                    }
                },
                lockImmediately: systemCall.map { effect in { @Sendable in self.attempt(.systemCall, effect) } },
                sleepDisplay: { self.attempt(.displaySleep, displaySleep) },
                observeChanges: { notify in
                    self.state.withLock { $0.notify = notify }
                    return { self.state.withLock { $0.notify = nil } }
                }
            )
            return ScreenLock(system: system, verifyWithin: verifyWithin, pollInterval: .milliseconds(5), watchInterval: watchInterval) { event in
                self.state.withLock { $0.pressed.append(event) }
                // 最先按下的 ⌃ 最后松开，到这里才算按完。
                if case .key(code: 59, isDown: false, _, _) = event { self.attempt(.shortcut, shortcut) }
            }
        }

        func change(_ body: Effect) { state.withLock { body(&$0.console) } }

        private func attempt(_ method: ScreenLock.Method, _ effect: Effect) {
            state.withLock {
                $0.attempts.append(method)
                effect(&$0.console)
            }
        }
    }

    private let mac = FakeMac()
    private static let reallyLock: FakeMac.Effect = { $0.isLocked = true; $0.isMarkedLocked = true }

    func testLocksWithTheSystemCallFirst() async {
        let lock = mac.screenLock(systemCall: Self.reallyLock, verifyWithin: .seconds(5))
        XCTAssertFalse(lock.isLocked)
        let outcome = await lock.lock()
        XCTAssertEqual(outcome, .locked(by: .systemCall))
        XCTAssertEqual(mac.attempts, [.systemCall])
        XCTAssertTrue(lock.isLocked)
    }

    /// 设了「过几秒才要密码」时，会话字典会提前说已锁，桌面其实还能用。只认 IOConsoleLocked。
    func testMarkedLockedIsNotEnoughAndEveryMethodIsTried() async {
        let lock = mac.screenLock(systemCall: { $0.isMarkedLocked = true })
        let outcome = await lock.lock()
        XCTAssertEqual(outcome, .failed(isAwaitingPasswordDelay: true))
        XCTAssertEqual(mac.attempts, [.systemCall, .shortcut, .displaySleep])
        XCTAssertFalse(lock.isLocked)
    }

    func testFailureOfEveryMethodIsReported() async {
        let outcome = await mac.screenLock().lock()
        XCTAssertEqual(outcome, .failed(isAwaitingPasswordDelay: false))
        XCTAssertEqual(mac.attempts, [.systemCall, .shortcut, .displaySleep])
    }

    func testShortcutIsPressedLikeOnARealKeyboard() async {
        let lock = mac.screenLock(shortcut: Self.reallyLock)
        let outcome = await lock.lock()
        XCTAssertEqual(outcome, .locked(by: .shortcut))
        XCTAssertEqual(mac.state.withLock { $0.pressed }, [
            .key(code: 59, isDown: true, isRepeat: false, flags: .control),
            .key(code: 55, isDown: true, isRepeat: false, flags: [.control, .command]),
            .key(code: 12, isDown: true, isRepeat: false, flags: [.control, .command]),
            .key(code: 12, isDown: false, isRepeat: false, flags: [.control, .command]),
            .key(code: 55, isDown: false, isRepeat: false, flags: .control),
            .key(code: 59, isDown: false, isRepeat: false, flags: []),
        ], "修饰键要全部松开，否则下一次点击都带着 ⌃⌘")
    }

    func testMissingSystemCallFallsThrough() async {
        let outcome = await mac.screenLock(systemCall: nil, displaySleep: Self.reallyLock).lock()
        XCTAssertEqual(outcome, .locked(by: .displaySleep))
        XCTAssertEqual(mac.attempts, [.shortcut, .displaySleep])
    }

    func testAlreadyLockedDoesNothing() async {
        mac.change(Self.reallyLock)
        let outcome = await mac.screenLock().lock()
        XCTAssertEqual(outcome, .alreadyLocked)
        XCTAssertEqual(mac.attempts, [])
    }

    /// 快速切换到登录窗口或别的用户之后，按 ⌃⌘Q 会按在别人的桌面上。
    func testSessionNotOnScreenIsLeftAlone() async {
        mac.change { $0.isOnScreen = false }
        let lock = mac.screenLock()
        XCTAssertEqual(lock.state, .loginWindow)
        XCTAssertTrue(lock.isLocked)
        let outcome = await lock.lock()
        XCTAssertEqual(outcome, .alreadyLocked)
        XCTAssertEqual(mac.attempts, [])
    }

    func testUnreadableStateNeverCountsAsLocked() async {
        mac.change { $0.isLocked = nil; $0.isMarkedLocked = true }
        let lock = mac.screenLock()
        XCTAssertFalse(lock.isLocked)
        let outcome = await lock.lock()
        XCTAssertEqual(outcome, .failed(isAwaitingPasswordDelay: true))
        XCTAssertEqual(mac.attempts.count, 3)
    }

    /// 会话任务结束时常常连带取消子任务，锁屏不能跟着半途而废。
    func testCancellingTheCallerDoesNotStopLocking() async {
        let lock = mac.screenLock(displaySleep: Self.reallyLock)
        let caller = Task { await lock.lock() }
        caller.cancel()
        let outcome = await caller.value
        XCTAssertEqual(outcome, .locked(by: .displaySleep))
    }

    func testStuckSystemCallDoesNotBlockTheOtherMethods() async {
        let stuck = DispatchSemaphore(value: 0)
        let system = ScreenLock.System(
            readConsole: { [mac] in mac.state.withLock { $0.console } }, lockImmediately: { stuck.wait() },
            sleepDisplay: { [mac] in mac.change(Self.reallyLock) }, observeChanges: { _ in {} }
        )
        let outcome = await ScreenLock(system: system, verifyWithin: .milliseconds(150), pollInterval: .milliseconds(5), watchInterval: .seconds(1)) { _ in }.lock()
        stuck.signal()
        XCTAssertEqual(outcome, .locked(by: .displaySleep))
    }

    func testCallersAtTheSameTimeShareOneAttempt() async throws {
        let lock = mac.screenLock(verifyWithin: .seconds(5))
        let callers = [Task { await lock.lock() }, Task { await lock.lock() }]
        try await waitUntil { !self.mac.attempts.isEmpty }
        // 两个里总有一个晚一步，给它动手的时间。
        try await Task.sleep(for: .milliseconds(50))
        mac.change(Self.reallyLock)
        for caller in callers { _ = await caller.value }
        XCTAssertEqual(mac.attempts, [.systemCall])
        let later = await lock.lock()
        XCTAssertEqual(later, .alreadyLocked, "做完之后要能再次请求")
    }

    // MARK: 状态变化

    func testChangesAreReportedOnNotification() async throws {
        let lock = mac.screenLock(watchInterval: .seconds(60))
        var states = lock.stateChanges().makeAsyncIterator()
        var state = await states.next()
        XCTAssertEqual(state, .unlocked, "先给出当前状态")
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertLessThanOrEqual(mac.state.withLock { $0.reads }, 2, "常驻时一直在看，不能用锁屏核对的那个节奏")
        // 通知来早了：桌面还没真锁上，不能报。
        mac.change { $0.isMarkedLocked = true }
        try notify()
        mac.change(Self.reallyLock)
        try notify()
        state = await states.next()
        XCTAssertEqual(state, .locked)
        mac.change { $0.isLocked = false; $0.isMarkedLocked = false }
        try notify()
        state = await states.next()
        XCTAssertEqual(state, .unlocked)
    }

    func testChangesAreNoticedEvenWithoutNotifications() async {
        var states = mac.screenLock().stateChanges().makeAsyncIterator()
        var state = await states.next()
        XCTAssertEqual(state, .unlocked)
        mac.change(Self.reallyLock)
        state = await states.next()
        XCTAssertEqual(state, .locked)
        mac.change { $0.isOnScreen = false }
        state = await states.next()
        XCTAssertEqual(state, .loginWindow)
    }

    func testWatchingStopsWithItsConsumer() async throws {
        let lock = mac.screenLock()
        let consumer = Task { for await _ in lock.stateChanges() {} }
        try await waitUntil { self.mac.state.withLock { $0.notify != nil } }
        consumer.cancel()
        try await waitUntil { self.mac.state.withLock { $0.notify == nil } }
    }

    private func notify() throws { try XCTUnwrap(mac.state.withLock { $0.notify })() }

    // MARK: 这台机器上能只读验证的部分

    func testRealConsoleStateIsReadable() {
        XCTAssertNotNil(ScreenLock.System.live.readConsole().isLocked, "IORegistry 根节点应当有 IOConsoleLocked")
    }

    /// 用一个没人听的名字，走一遍真的分布式通知。菜单栏应用从不在前台，默认的投递方式会把通知压着不给。
    func testDistributedNotificationsArriveInTheBackground() async throws {
        let name = Notification.Name("io.peacedesk.test.\(UUID().uuidString)"), received = Mutex(0)
        // 应用不在前台时，AppKit 就是这样把通知压住的。
        DistributedNotificationCenter.default().suspended = true
        defer { DistributedNotificationCenter.default().suspended = false }
        let stop = ScreenLock.System.observeDistributed([name]) { received.withLock { $0 += 1 } }
        DistributedNotificationCenter.default().postNotificationName(name, object: nil, userInfo: nil, deliverImmediately: false)
        try await waitUntil { received.withLock { $0 } == 1 }
        stop()
        DistributedNotificationCenter.default().postNotificationName(name, object: nil, userInfo: nil, deliverImmediately: true)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(received.withLock { $0 }, 1)
    }
}

class SystemTestCase: XCTestCase {
    /// 还没有建出来的目录，测试结束时删掉。
    func temporaryDirectory() -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("PeaceDeskSystem-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    func waitUntil(within seconds: Double = 5, _ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while !condition() {
            guard ContinuousClock.now < deadline else { return XCTFail("等了 \(seconds) 秒也没等到", file: file, line: line) }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

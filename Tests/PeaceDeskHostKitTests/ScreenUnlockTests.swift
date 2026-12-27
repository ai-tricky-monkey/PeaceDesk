import PeaceDeskCore
import Synchronization
import XCTest
@testable import PeaceDeskHostKit

/// 走到哪一步、什么时候停。时间由测试给，微秒。
final class UnlockAttemptTests: XCTestCase {
    private typealias Screen = UnlockAttempt.Screen
    private let ready = Screen(isLocked: true, showsPasswordField: true, isTakingPassword: true, isOnScreen: true)
    private let unlocked = Screen(isLocked: false, showsPasswordField: false, isTakingPassword: false, isOnScreen: true)
    private let look = UnlockAttempt.Step.look(after: 50_000)

    private func attempt(length: Int = 2) -> UnlockAttempt { UnlockAttempt(length: length, timing: UnlockAttempt.Timing(), at: 0) }

    /// 每一条都不满足一次。
    private var unready: [Screen] {
        [\Screen.showsPasswordField, \.isTakingPassword, \.isOnScreen].map { condition in
            var screen = ready
            screen[keyPath: condition] = false
            return screen
        }
    }

    func testTypesEachCharacterThenReturnAndWaitsForTheLockToOpen() {
        var attempt = attempt()
        XCTAssertEqual(attempt.next(ready, at: 0), look)
        XCTAssertEqual(attempt.next(ready, at: 599_999), look, "密码框刚出来就打，头几个字会丢")
        XCTAssertEqual(attempt.next(ready, at: 600_000), .type(character: 0))
        XCTAssertEqual(attempt.next(ready, at: 615_000), .type(character: 1))
        XCTAssertEqual(attempt.next(ready, at: 630_000), .pressEnter)
        XCTAssertEqual(attempt.next(ready, at: 700_000), look)
        XCTAssertEqual(attempt.next(unlocked, at: 1_500_000), .finish(.unlocked))
    }

    func testAScreenThatIsOpenIsLeftAlone() {
        var attempt = attempt()
        XCTAssertEqual(attempt.next(unlocked, at: 0), .finish(.notLocked))
    }

    /// 等密码框的时候有人在本机解开了。
    func testUnlockedByHandBeforeAnythingIsTyped() {
        var attempt = attempt()
        XCTAssertEqual(attempt.next(ready, at: 0), look)
        XCTAssertEqual(attempt.next(unlocked, at: 300_000), .finish(.notLocked))
    }

    /// 四条少一条都不打，五秒以后作罢。登录窗口和别的用户的桌面也在这里挡住。
    func testNothingIsTypedUntilEveryConditionHolds() {
        for screen in unready {
            var attempt = attempt()
            for time in stride(from: UInt64(0), to: 5_000_000, by: 250_000) { XCTAssertEqual(attempt.next(screen, at: time), look) }
            XCTAssertEqual(attempt.next(screen, at: 5_000_000), .finish(.notReady))
        }
        var loginWindow = attempt()
        XCTAssertEqual(loginWindow.next(Screen(isLocked: false, showsPasswordField: false, isTakingPassword: false, isOnScreen: false), at: 0), look)
    }

    /// 密码框闪了一下又没了，等它再出来要从头等满。
    func testTheFieldHasToStayPutBeforeTyping() {
        var attempt = attempt()
        XCTAssertEqual(attempt.next(ready, at: 0), look)
        XCTAssertEqual(attempt.next(unready[0], at: 500_000), look)
        XCTAssertEqual(attempt.next(ready, at: 700_000), look)
        XCTAssertEqual(attempt.next(ready, at: 1_200_000), look)
        XCTAssertEqual(attempt.next(ready, at: 1_300_000), .type(character: 0))
    }

    /// 第五秒才出来的也来得及打。
    func testAFieldThatAppearsAtTheLastMomentIsStillUsed() {
        var attempt = attempt()
        XCTAssertEqual(attempt.next(unready[0], at: 4_900_000), look)
        XCTAssertEqual(attempt.next(ready, at: 4_950_000), look)
        XCTAssertEqual(attempt.next(ready, at: 5_550_000), .type(character: 0))
    }

    /// 打到一半，有人在那台 Mac 前面解了锁：剩下的字会打进他正开着的文稿里。
    func testTypingStopsTheMomentAConditionFailsAndNeverPressesReturn() {
        for (typed, screen) in [1, 2].flatMap({ typed in (unready + [unlocked]).map { (typed, $0) } }) {
            var attempt = attempt()
            _ = attempt.next(ready, at: 0)
            for index in 0..<typed { XCTAssertEqual(attempt.next(ready, at: 600_000), .type(character: index)) }
            XCTAssertEqual(attempt.next(screen, at: 700_000), .finish(.interrupted), "打了 \(typed) 个")
        }
    }

    func testStillLockedSixSecondsAfterReturnMeansTheWrongPassword() {
        var attempt = attempt(length: 1)
        _ = attempt.next(ready, at: 0)
        _ = attempt.next(ready, at: 600_000)
        XCTAssertEqual(attempt.next(ready, at: 615_000), .pressEnter)
        XCTAssertEqual(attempt.next(ready, at: 6_614_999), look)
        XCTAssertEqual(attempt.next(ready, at: 6_615_000), .finish(.rejected))
    }

    func testCancellingStopsAtOnceUnlessReturnWasPressed() {
        var waiting = attempt()
        XCTAssertEqual(waiting.next(ready, isCancelled: true, at: 0), .finish(.notReady))

        var typing = attempt()
        _ = typing.next(ready, at: 0)
        _ = typing.next(ready, at: 600_000)
        XCTAssertEqual(typing.next(ready, isCancelled: true, at: 615_000), .finish(.interrupted))

        var confirming = attempt(length: 1)
        _ = confirming.next(ready, at: 0)
        _ = confirming.next(ready, at: 600_000)
        XCTAssertEqual(confirming.next(ready, at: 615_000), .pressEnter)
        XCTAssertEqual(confirming.next(ready, isCancelled: true, at: 700_000), look, "回车收不回来，得知道锁开没开")
        XCTAssertEqual(confirming.next(unlocked, isCancelled: true, at: 800_000), .finish(.unlocked))
    }
}

final class ScreenUnlockTests: SystemTestCase {
    /// 假的锁屏界面。打进来的字按顺序记下，密码对了就解开。
    private final class LockScreen: Sendable {
        struct State {
            var isLocked = true, showsField = true
            var keys: [ScreenUnlock.Key] = []
            var wakes = 0
            /// 打到第几个时有人在本机解开。
            var unlocksByHandAfter: Int?
            var opened: [CheckedContinuation<Void, Never>] = []
        }
        let state = Mutex(State())
        static let password = "p4ss wörd"

        var now: State { state.withLock { $0 } }
        var typed: String { String(String.UnicodeScalarView(now.keys.compactMap { if case .character(let character) = $0 { character } else { nil } })) }
        var returns: Int { now.keys.count(where: { $0 == .enter }) }

        func setLocked(_ isLocked: Bool) {
            let waiting = state.withLock { state in
                state.isLocked = isLocked
                guard !isLocked else { return [CheckedContinuation<Void, Never>]() }
                defer { state.opened = [] }
                return state.opened
            }
            for waiter in waiting { waiter.resume() }
        }

        private func press(_ key: ScreenUnlock.Key) {
            let right = Self.password.unicodeScalars.map { ScreenUnlock.Key.character($0) } + [.enter]
            let opens = state.withLock { state in
                state.keys.append(key)
                return state.keys.count == state.unlocksByHandAfter || state.keys == right
            }
            if opens { setLocked(false) }
        }

        func unlocker() -> ScreenUnlock {
            var timing = UnlockAttempt.Timing()
            (timing.untilReady, timing.untilSettled, timing.betweenKeys, timing.untilRejected, timing.betweenLooks) = (150_000, 10_000, 1_000, 150_000, 2_000)
            return ScreenUnlock(system: .init(
                readScreen: { [self] in
                    let now = now, isReady = now.isLocked && now.showsField
                    return .init(isLocked: now.isLocked, showsPasswordField: isReady, isTakingPassword: isReady, isOnScreen: true)
                },
                wakeDisplay: { [self] in state.withLock { $0.wakes += 1 } }, press: { [self] in press($0) },
                untilUnlocked: { [self] in
                    await withCheckedContinuation { waiter in
                        let isOpen = state.withLock { state in
                            if state.isLocked { state.opened.append(waiter) }
                            return !state.isLocked
                        }
                        if isOpen { waiter.resume() }
                    }
                }), timing: timing)
        }
    }

    private let screen = LockScreen()

    override func tearDown() async throws { screen.setLocked(false) }

    func testTheRightPasswordOpensTheLock() async {
        let isTyped = Mutex(false)
        let result = await screen.unlocker().unlock(with: Data(LockScreen.password.utf8)) { [screen] in
            XCTAssertEqual(screen.returns, 1, "打完了才算")
            isTyped.withLock { $0 = true }
        }
        XCTAssertEqual(result, .unlocked)
        XCTAssertEqual(screen.typed, LockScreen.password)
        XCTAssertEqual(screen.returns, 1)
        XCTAssertGreaterThan(screen.now.wakes, 0, "关着屏时要先点亮，密码框才出来")
        XCTAssertTrue(isTyped.withLock { $0 })
    }

    func testAScreenThatIsNotLockedGetsNothing() async {
        screen.setLocked(false)
        let result = await screen.unlocker().unlock(with: Data(LockScreen.password.utf8))
        XCTAssertEqual(result, .notLocked)
        XCTAssertEqual(screen.now.keys, [])
    }

    /// 一次锁屏最多替人打一遍。解开过再锁上，才又能打。
    func testAWrongPasswordIsNotTypedAgainUntilTheScreenHasBeenOpened() async throws {
        let unlocker = screen.unlocker()
        for password in ["wrong", LockScreen.password] {
            let result = await unlocker.unlock(with: Data(password.utf8))
            XCTAssertEqual(result, .rejected)
        }
        XCTAssertEqual(screen.typed, "wrong")
        XCTAssertEqual(screen.returns, 1)

        screen.setLocked(false)
        screen.setLocked(true)
        screen.state.withLock { $0.keys = [] }
        await pause(for: .milliseconds(50))
        let result = await unlocker.unlock(with: Data(LockScreen.password.utf8))
        XCTAssertEqual(result, .unlocked)
    }

    /// 打到一半有人在本机解开，停在那里，不按回车。
    func testUnlockingByHandHalfwayStopsTheTyping() async {
        screen.state.withLock { $0.unlocksByHandAfter = 3 }
        let result = await screen.unlocker().unlock(with: Data(LockScreen.password.utf8))
        XCTAssertEqual(result, .interrupted)
        XCTAssertEqual(screen.now.keys.count, 3)
        XCTAssertEqual(screen.returns, 0)
    }

    /// 密码框没出来就一个字都不打，这样的不算打过。
    func testAMissingPasswordFieldLeavesTheOneTryUnused() async {
        screen.state.withLock { $0.showsField = false }
        let unlocker = screen.unlocker()
        let first = await unlocker.unlock(with: Data(LockScreen.password.utf8))
        XCTAssertEqual(first, .notReady)
        XCTAssertEqual(screen.now.keys, [])
        screen.state.withLock { $0.showsField = true }
        let second = await unlocker.unlock(with: Data(LockScreen.password.utf8))
        XCTAssertEqual(second, .unlocked)
    }

    func testRequestsAtTheSameTimeTypeOnce() async {
        let unlocker = screen.unlocker()
        async let first = unlocker.unlock(with: Data(LockScreen.password.utf8))
        async let second = unlocker.unlock(with: Data(LockScreen.password.utf8))
        let results = await [first, second]
        XCTAssertEqual(Set(results), [.unlocked, .notLocked])
        XCTAssertEqual(screen.returns, 1)
    }

    func testCancellingStopsTheTyping() async throws {
        let unlocker = screen.unlocker(), long = Data(String(repeating: "a", count: 256).utf8)
        let typing = Task { await unlocker.unlock(with: long) }
        try await waitUntil { !screen.now.keys.isEmpty }
        typing.cancel()
        let result = await typing.value
        XCTAssertEqual(result, .interrupted)
        XCTAssertLessThan(screen.now.keys.count, 256)
        XCTAssertEqual(screen.returns, 0)
    }

    /// 主控端发来的东西不可信：换行会变成回车，太长的能打上半天。
    func testOnlyAPasswordThatCouldBeTypedByHandIsAccepted() async {
        let limit = String(repeating: "a", count: 256)
        XCTAssertEqual(ScreenUnlock.characters(of: Data(limit.utf8))?.count, 256)
        XCTAssertEqual(ScreenUnlock.characters(of: Data("密码 1".utf8)).map { String(String.UnicodeScalarView($0)) }, "密码 1")
        for bad in [Data(), Data((limit + "a").utf8), Data("two\nlines".utf8), Data("nul\0".utf8), Data("esc\u{1B}".utf8), Data([0xFF, 0xFE])] {
            XCTAssertNil(ScreenUnlock.characters(of: bad))
            let result = await screen.unlocker().unlock(with: bad)
            XCTAssertEqual(result, .rejected)
        }
        XCTAssertEqual(screen.now.keys, [])
    }

    private func pause(for duration: Duration) async { try? await Task.sleep(for: duration) }
}

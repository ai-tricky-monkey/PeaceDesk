import CoreGraphics
import PeaceDeskCore
import Synchronization
import XCTest
@testable import PeaceDeskHostKit

/// 小进程一侧。这里从不真的画窗口、拦键鼠、锁屏，也不真的把小进程跑起来：它一起来就要画窗口。
@MainActor final class ScreenCoverHelperTests: XCTestCase {
    /// 记下小进程想做的每一件事。时钟由测试拨；要在主线程上做的先攒着，测试让做才做。
    private final class FakeSystem: Sendable {
        enum Act: Equatable { case reply(ScreenCoverReply), show, blockInput(Bool), lock, killHost, exit }

        struct State {
            var now: UInt64 = 1 << 50
            var acts: [Act] = []
            var lives: [UInt64] = []
            var onMain: [@MainActor @Sendable () -> Void] = []
            var takeBack: (@Sendable () -> Void)?
            var windows: [CGWindowID]? = [7, 8]
            var isInputBlockable = true, isEveryScreenCovered = true, isLocked = false
        }

        let state = Mutex(State())
        var acts: [Act] { state.withLock(\.acts) }

        private func append(_ act: Act) { state.withLock { $0.acts.append(act) } }

        var system: ScreenCoverHelperSession.System {
            .init(
                now: { self.state.withLock(\.now) }, onMain: { work in self.state.withLock { $0.onMain.append(work) } },
                placeWindows: {
                    self.state.withLock { state in
                        defer { state.windows = nil }
                        return state.windows
                    }
                },
                showWindows: {
                    self.append(.show)
                    return self.state.withLock(\.isEveryScreenCovered)
                },
                prepareInputBlock: { takeBack in
                    self.state.withLock {
                        $0.takeBack = takeBack
                        return $0.isInputBlockable
                    }
                },
                blockInput: { self.append(.blockInput($0)) }, isInputBlocked: { true },
                lockScreen: {
                    self.append(.lock)
                    self.state.withLock { $0.isLocked = true }
                    return true
                },
                isScreenLocked: { self.state.withLock(\.isLocked) }, isLockScreenDrawn: { self.state.withLock(\.isLocked) },
                limitLife: { life in self.state.withLock { $0.lives.append(life) } }, reply: { self.append(.reply($0)) },
                killHost: { self.append(.killHost) }, exit: { self.append(.exit) })
        }
    }

    private let fake = FakeSystem()
    private lazy var session = ScreenCoverHelperSession(system: fake.system)

    /// 队列上、主线程上排着的事都做完。
    private func settle() {
        for _ in 0..<3 {
            session.queue.sync {}
            fake.state.withLock { state in
                defer { state.onMain = [] }
                return state.onMain
            }.forEach { $0() }
        }
        session.queue.sync {}
    }

    private func run(for seconds: Double) {
        for _ in 0..<Int((seconds * 20).rounded(.up)) {
            let now = fake.state.withLock {
                $0.now += 50_000
                return $0.now
            }
            session.queue.sync { if let alarm = session.alarm, let at = alarm.at, now >= at { alarm.fire() } }
            settle()
        }
    }

    /// 锁屏在别的线程上做，做完要一会儿。
    private func waitUntil(_ act: FakeSystem.Act) {
        let deadline = Date.now + 5
        while !fake.acts.contains(act) {
            guard Date.now < deadline else { return XCTFail("等不到 \(act)，只有 \(fake.acts)") }
            usleep(1_000)
            settle()
        }
    }

    private func cover() {
        settle()
        session.handle(.show)
        settle()
        XCTAssertEqual(fake.acts, [.reply(.placed([7, 8])), .show, .blockInput(true), .reply(.shown)])
    }

    // MARK: 启动参数

    func testOnlyTheExactArgumentTurnsTheProcessIntoAHelper() {
        XCTAssertTrue(ScreenCoverHelper.isRequested(["/Applications/PeaceDeskHost.app/Contents/MacOS/PeaceDeskHost", "--screen-cover-helper"]))
        for arguments in [[], ["PeaceDeskHost"], [ScreenCoverHelper.argument], ["PeaceDeskHost", "--other"], ["PeaceDeskHost", ScreenCoverHelper.argument, "--other"], ["PeaceDeskHost", VirtualDisplayHelper.argument]] {
            XCTAssertFalse(ScreenCoverHelper.isRequested(arguments), "\(arguments)")
        }
        ScreenCoverHelper.runIfRequested(arguments: CommandLine.arguments)
    }

    func testMessagesSurviveCoding() throws {
        let commands: [ScreenCoverCommand] = [.beat, .show, .leave(locksFirst: true), .leave(locksFirst: false)]
        XCTAssertEqual(try commands.map { try JSONDecoder().decode(ScreenCoverCommand.self, from: VirtualDisplayLines.encode($0)) }, commands)
        let replies: [ScreenCoverReply] = [.beat, .placed([7, 8]), .shown, .takenBack, .loggingOut, .failed(.accessibilityDenied)]
        XCTAssertEqual(try replies.map { try JSONDecoder().decode(ScreenCoverReply.self, from: VirtualDisplayLines.encode($0)) }, replies)
        // 两个线程都会往管道里写，这么短的一行系统保证不会被拆开。
        let longest = VirtualDisplayLines.encode(ScreenCoverReply.placed(Array(repeating: .max, count: 32)))
        XCTAssertLessThanOrEqual(longest.count, Int(PIPE_BUF))
    }

    // MARK: 遮上

    func testPlacesTheWindowsFirstAndSaysWhich() {
        settle()
        XCTAssertEqual(fake.acts, [.reply(.placed([7, 8]))])
        run(for: 3)
        XCTAssertEqual(fake.acts, [.reply(.placed([7, 8]))], "窗口没换过就不用再说")
        fake.state.withLock { $0.windows = [9] }
        session.screensChanged()
        settle()
        XCTAssertEqual(fake.acts.last, .reply(.placed([9])))
    }

    func testGoesBlackThenBlocksInputThenSaysSo() { cover() }

    /// 键鼠挡不住就别黑：人看不见，却还能乱按。
    func testStaysOutOfSightIfInputCannotBeBlocked() {
        fake.state.withLock { $0.isInputBlockable = false }
        settle()
        session.handle(.show)
        settle()
        XCTAssertEqual(fake.acts, [.reply(.placed([7, 8])), .reply(.failed(.inputNotBlocked)), .exit])
    }

    func testGivesUpIfAnyScreenIsLeftUncovered() {
        fake.state.withLock { $0.isEveryScreenCovered = false }
        settle()
        session.handle(.show)
        settle()
        XCTAssertEqual(fake.acts, [.reply(.placed([7, 8])), .show, .reply(.failed(.interrupted)), .exit])
    }

    /// 主线程卡住了，窗口就管不了了。这时不能还说自己好好的。
    func testBeatIsAnsweredFromTheMainThread() {
        settle()
        session.handle(.beat)
        session.queue.sync {}
        XCTAssertFalse(fake.acts.contains(.reply(.beat)))
        settle()
        XCTAssertEqual(fake.acts.last, .reply(.beat))
    }

    // MARK: 撤

    func testTakingBack() throws {
        cover()
        try XCTUnwrap(fake.state.withLock(\.takeBack))()
        waitUntil(.blockInput(false))
        run(for: 1)
        XCTAssertEqual(fake.acts.dropFirst(4), [.reply(.takenBack), .lock, .blockInput(false), .exit])
    }

    func testHostThatIsGoneMeansLockingFirst() {
        cover()
        session.lockThenLeave()
        waitUntil(.blockInput(false))
        run(for: 1)
        XCTAssertEqual(fake.acts.dropFirst(4), [.lock, .blockInput(false), .exit])
    }

    // MARK: 不管怎样都会结束

    /// 自己的队列卡住了，什么都轮不到。那个硬上限不靠它。
    func testLifeIsLimitedEvenIfItsOwnQueueIsStuck() {
        cover()
        let gate = DispatchSemaphore(value: 0), before = fake.state.withLock { $0.lives.count }
        session.queue.async { gate.wait() }
        session.lockThenLeave()
        XCTAssertEqual(fake.state.withLock { $0.lives.dropFirst(before) }, [ScreenCoverHelperSession.longestLeaving])
        gate.signal()
        settle()
    }

    func testLifeIsProlongedOnlyWhileItIsStaying() {
        cover()
        session.handle(.beat)
        run(for: 3)
        XCTAssertEqual(Set(fake.state.withLock(\.lives)), [18_000_000])
        XCTAssertGreaterThan(fake.state.withLock { $0.lives.count }, 6, "每半秒往后推一次")
        fake.state.withLock { $0.lives = [] }
        session.handle(.leave(locksFirst: true))
        waitUntil(.blockInput(false))
        run(for: 0.3)
        XCTAssertEqual(fake.state.withLock(\.lives), [8_500_000], "决定要撤以后，再怎么拖也只有这么久")
    }
}

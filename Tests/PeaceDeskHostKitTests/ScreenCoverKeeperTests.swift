import CoreGraphics
import PeaceDeskCore
import Synchronization
import XCTest
@testable import PeaceDeskHostKit

/// 次序本身在 `ScreenCoverSequenceTests` 里试过了，这里只看它有没有真的照着做：小进程、采集、锁屏都是假的，时钟由测试拨。
final class ScreenCoverKeeperTests: XCTestCase {
    private final class FakeHost: Sendable {
        enum Act: Equatable {
            case launch, send(ScreenCoverCommand), kill, exclude(Set<CGWindowID>), suppress(Bool), lock
            case report(ScreenCoverState, lockFailed: Bool)
        }

        struct State {
            var now: UInt64 = 1 << 50
            var acts: [Act] = []
            var children: [@Sendable (ScreenCoverChildEvent) -> Void] = []
            var password = PasswordAfterLock.immediately
            var launches = true, excludes = true, locks = true, isLocked = false
        }

        let state = Mutex(State())
        var acts: [Act] { state.withLock(\.acts) }
        func append(_ act: Act) { state.withLock { $0.acts.append(act) } }

        var system: ScreenCoverKeeper.System {
            .init(
                now: { self.state.withLock(\.now) }, readPasswordSetting: { self.state.withLock(\.password) },
                launchHelper: { onEvent in
                    self.append(.launch)
                    guard self.state.withLock(\.launches) else { throw CocoaError(.executableNotLoadable) }
                    self.state.withLock { $0.children.append(onEvent) }
                    return ScreenCoverChild(send: { if $0 != .beat { self.append(.send($0)) } }, kill: { self.append(.kill) })
                },
                exclude: { windows, completion in
                    self.append(.exclude(windows))
                    completion(self.state.withLock(\.excludes))
                },
                suppressLocalKeyboard: { self.append(.suppress($0)) },
                lockScreen: {
                    self.append(.lock)
                    return self.state.withLock {
                        $0.isLocked = $0.locks
                        return $0.locks
                    }
                },
                isScreenLocked: { self.state.withLock(\.isLocked) }, confirmedAt: { 0 })
        }
    }

    private let fake = FakeHost()
    private lazy var keeper = ScreenCoverKeeper(system: fake.system)

    private func report(_ state: ScreenCoverState, lockFailed: Bool = false) -> FakeHost.Act { .report(state, lockFailed: lockFailed) }

    /// 小进程说了什么。`index` 是第几个启动的。
    private func helper(_ event: ScreenCoverChildEvent, from index: Int = 0) { fake.state.withLock { $0.children[index] }(event) }

    private func run(for seconds: Double, while isPresent: Bool = true) {
        for _ in 0..<Int((seconds * 20).rounded(.up)) {
            let now = fake.state.withLock {
                $0.now += 50_000
                return $0.now
            }
            if isPresent { keeper.controllerHasBeenSilent(for: 0) }
            keeper.queue.sync { if let alarm = keeper.alarm, let at = alarm.at, now >= at { alarm.fire() } }
        }
        keeper.queue.sync {}
    }

    /// 有的事在别的线程上做，等它做到这一件。
    private func waitUntil(_ act: FakeHost.Act, times: Int = 1, line: UInt = #line) {
        let deadline = Date.now + 5
        while fake.acts.count(where: { $0 == act }) < times {
            guard Date.now < deadline else { return XCTFail("等不到 \(act)，只有 \(fake.acts)", line: line) }
            usleep(1_000)
        }
        keeper.queue.sync {}
    }

    private func start() {
        keeper.report { [fake] in fake.append(.report($0, lockFailed: $1)) }
        waitUntil(report(.off))
        fake.state.withLock { $0.acts = [] }
        keeper.cover()
        waitUntil(.launch)
    }

    private func cover() {
        start()
        helper(.reply(.placed([7, 8])))
        waitUntil(.exclude([7, 8]))
        run(for: 0.2)
        helper(.reply(.shown))
        waitUntil(report(.on))
        run(for: 0.1)
        XCTAssertEqual(fake.acts, [.launch, .exclude([7, 8]), .send(.show), report(.on), .suppress(true)])
        fake.state.withLock { $0.acts = [] }
    }

    func testCoversAndUncovers() async {
        let isWantedAtFirst = await keeper.isWanted
        XCTAssertFalse(isWantedAtFirst)
        cover()
        let isWanted = await keeper.isWanted
        XCTAssertTrue(isWanted)
        keeper.uncover()
        waitUntil(.send(.leave(locksFirst: false)))
        let isStillWanted = await keeper.isWanted
        XCTAssertFalse(isStillWanted)
        helper(.exited)
        waitUntil(report(.off))
        XCTAssertEqual(fake.acts, [.suppress(false), .send(.leave(locksFirst: false)), .exclude([]), report(.off)])
    }

    func testHelperThatCannotStartIsReported() {
        fake.state.withLock { $0.launches = false }
        start()
        waitUntil(report(.failed(.interrupted)))
    }

    func testPasswordSettingIsCheckedFirst() {
        fake.state.withLock { $0.password = .later }
        keeper.report { [fake] in fake.append(.report($0, lockFailed: $1)) }
        keeper.cover()
        waitUntil(report(.failed(.passwordNotImmediate)))
        XCTAssertFalse(fake.acts.contains(.launch))
    }

    func testPictureThatCannotLeaveTheWindowsOutStopsIt() {
        fake.state.withLock { $0.excludes = false }
        start()
        helper(.reply(.placed([7])))
        waitUntil(report(.failed(.pictureNotExcluded)))
        XCTAssertEqual(fake.acts, [.launch, .exclude([7]), .kill, .exclude([]), report(.failed(.pictureNotExcluded))])
    }

    /// 前一个小进程迟到的话，不能算到后一个头上。
    func testLateWordsFromAnEarlierHelperDoNotCount() {
        cover()
        keeper.uncover()
        run(for: 9)
        waitUntil(report(.off))
        keeper.cover()
        waitUntil(.launch)
        fake.state.withLock { $0.acts = [] }
        helper(.reply(.placed([1])), from: 0)
        helper(.exited, from: 0)
        run(for: 0.2)
        XCTAssertEqual(fake.acts, [])
        helper(.reply(.placed([9])), from: 1)
        waitUntil(.exclude([9]))
    }

    func testDeadHelperIsAnsweredByLocking() {
        cover()
        helper(.exited)
        waitUntil(report(.failed(.interrupted)))
        XCTAssertEqual(fake.acts, [.suppress(false), .lock, .exclude([]), report(.failed(.interrupted))])

        fake.state.withLock { ($0.acts, $0.isLocked, $0.locks) = ([], false, false) }
        keeper.cover()
        waitUntil(.launch)
        helper(.reply(.placed([7])), from: 1)
        waitUntil(.exclude([7]))
        run(for: 0.2)
        helper(.reply(.shown), from: 1)
        waitUntil(report(.on))
        helper(.exited, from: 1)
        waitUntil(report(.failed(.interrupted), lockFailed: true))
    }

    /// 主控端没了，也没有别的人来收尾。
    func testAbsentControllerEndsIt() {
        cover()
        run(for: 9, while: true)
        XCTAssertEqual(fake.acts, [])
        for _ in 0..<9 {
            helper(.reply(.beat))
            run(for: 1, while: false)
        }
        XCTAssertEqual(fake.acts, [])
        helper(.reply(.beat))
        run(for: 2, while: false)
        XCTAssertEqual(fake.acts, [.suppress(false), .send(.leave(locksFirst: true))])
        helper(.exited)
        waitUntil(report(.off))
        XCTAssertTrue(fake.acts.contains(.lock))
    }

    /// 这台 Mac 睡过一觉的话，没有动静的时间比开机以来醒着的时间还长。
    func testVeryLongSilenceEndsItAtOnce() {
        cover()
        keeper.controllerHasBeenSilent(for: .max)
        run(for: 0.1, while: false)
        waitUntil(.send(.leave(locksFirst: true)))
    }

    /// 换一台主控端来接替，黑幕接着用，马上告诉新来的。
    func testNextSessionIsToldAtOnce() {
        cover()
        let next = FakeHost()
        keeper.report { next.append(.report($0, lockFailed: $1)) }
        keeper.queue.sync {}
        XCTAssertEqual(next.acts, [report(.on)])
        keeper.uncover()
        helper(.exited)
        keeper.queue.sync {}
        XCTAssertEqual(next.acts, [report(.on), report(.off)])
        XCTAssertFalse(fake.acts.contains(report(.off)))
    }

    /// 上一个会话的黑幕正在撤：新来的等撤完了再听，不会先听到一个马上就不对的。
    func testNextSessionIsToldOnceItIsSettled() {
        cover()
        keeper.uncover()
        let next = FakeHost()
        keeper.report { next.append(.report($0, lockFailed: $1)) }
        keeper.queue.sync {}
        XCTAssertEqual(next.acts, [])
        helper(.exited)
        keeper.queue.sync {}
        XCTAssertEqual(next.acts, [report(.off)])
    }

    func testCaptureThatLostTheWindowsEndsIt() {
        cover()
        keeper.captureLostWindows()
        waitUntil(.send(.leave(locksFirst: true)))
    }
}

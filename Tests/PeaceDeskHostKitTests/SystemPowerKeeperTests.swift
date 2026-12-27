import IOKit.pwr_mgt
import Synchronization
import XCTest
@testable import PeaceDeskHostKit

final class SystemPowerKeeperTests: XCTestCase {
    /// 记下系统里还挂着哪些声明。这台机器上不真的申请。
    private final class FakePower: Sendable {
        struct State {
            var held: [IOPMAssertionID: String] = [:]
            var requests = 0
            var isRefusing = false
            var activity: [(type: IOPMUserActiveType, previous: IOPMAssertionID?)] = []
        }
        let state = Mutex(State())

        var held: [String] { state.withLock { $0.held.values.sorted() } }

        var system: PowerKeeper.System {
            .init(
                hold: { type, _ in self.add(type) },
                declareUserActivity: { type, previous in
                    self.state.withLock { $0.activity.append((type, previous)) }
                    if let previous, self.state.withLock({ !$0.isRefusing && $0.held[previous] != nil }) { return previous }
                    return self.add("UserIsActive")
                },
                release: { id in self.state.withLock { _ = $0.held.removeValue(forKey: id) } }
            )
        }

        private func add(_ type: String) -> IOPMAssertionID? {
            state.withLock {
                $0.requests += 1
                guard !$0.isRefusing else { return nil }
                $0.held[IOPMAssertionID($0.requests)] = type
                return IOPMAssertionID($0.requests)
            }
        }
    }

    private let power = FakePower()

    func testWaitingForConnectionsKeepsTheSystemAwakeButNotTheScreen() {
        let keeper = PowerKeeper(system: power.system)
        XCTAssertTrue(keeper.keepSystemAwake())
        XCTAssertEqual(power.held, ["PreventUserIdleSystemSleep"], "屏幕该熄就熄，系统自己的闲置锁屏才会生效")
        keeper.allowSystemSleep()
        XCTAssertEqual(power.held, [], "不接受连接了，就让它睡")
    }

    /// NetworkClientActive 是给暗醒准备的：防闲置睡眠的那条在暗醒里不起作用，刚连上就又睡过去了。
    func testScreenStaysOnOnlyDuringASession() {
        let keeper = PowerKeeper(system: power.system)
        keeper.keepSystemAwake()
        XCTAssertTrue(keeper.sessionStarted())
        XCTAssertEqual(power.held, ["NetworkClientActive", "PreventUserIdleDisplaySleep", "PreventUserIdleSystemSleep"])
        keeper.sessionEnded()
        XCTAssertEqual(power.held, ["PreventUserIdleSystemSleep"])
    }

    func testRepeatedCallsAreHarmless() {
        let keeper = PowerKeeper(system: power.system)
        for _ in 0..<3 {
            keeper.keepSystemAwake()
            keeper.sessionStarted()
        }
        XCTAssertEqual(power.held.count, 3)
        for _ in 0..<3 { keeper.sessionEnded() }
        XCTAssertEqual(power.held, ["PreventUserIdleSystemSleep"])
        keeper.sessionStarted()
        XCTAssertEqual(power.held.count, 3, "结束之后还能再开始")
        keeper.releaseAll()
        keeper.releaseAll()
        XCTAssertEqual(power.held, [])
    }

    func testRefusedRequestIsReportedAndRetriedNextTime() {
        let keeper = PowerKeeper(system: power.system)
        power.state.withLock { $0.isRefusing = true }
        XCTAssertFalse(keeper.keepSystemAwake())
        XCTAssertFalse(keeper.sessionStarted())
        XCTAssertFalse(keeper.wakeDisplay())
        power.state.withLock { $0.isRefusing = false }
        XCTAssertTrue(keeper.keepSystemAwake())
        XCTAssertTrue(keeper.sessionStarted())
        XCTAssertEqual(power.held.count, 3)
    }

    /// 头文件要求带上次返回的编号，否则每点亮一次就多挂一条。
    func testWakingTheScreenAgainReusesTheSameDeclaration() {
        let keeper = PowerKeeper(system: power.system)
        XCTAssertTrue(keeper.wakeDisplay())
        XCTAssertTrue(keeper.wakeDisplay(as: .local))
        XCTAssertEqual(power.held, ["UserIsActive"])
        let activity = power.state.withLock { $0.activity }
        XCTAssertEqual(activity.map(\.type), [kIOPMUserActiveRemote, kIOPMUserActiveLocal])
        XCTAssertEqual(activity.map(\.previous), [nil, 1])
        // 显示器设成「永不关闭」时这条声明不会自己过期，会话结束要一起放掉。
        keeper.sessionEnded()
        XCTAssertEqual(power.held, [])
    }

    /// 第二次点亮失败，不能把第一次的编号弄丢，否则它再也放不掉。
    func testFailingToWakeAgainDoesNotLeakTheFirstDeclaration() {
        let keeper = PowerKeeper(system: power.system)
        keeper.wakeDisplay()
        power.state.withLock { $0.isRefusing = true }
        XCTAssertFalse(keeper.wakeDisplay())
        keeper.sessionEnded()
        XCTAssertEqual(power.held, [])
    }

    func testNothingIsLeftHeldWhenTheKeeperGoesAway() {
        do {
            let keeper = PowerKeeper(system: power.system)
            keeper.keepSystemAwake()
            keeper.sessionStarted()
            keeper.wakeDisplay()
            XCTAssertEqual(power.held.count, 4)
        }
        XCTAssertEqual(power.held, [])
    }
}

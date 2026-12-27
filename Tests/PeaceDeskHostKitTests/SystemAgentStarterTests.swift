import Synchronization
import XCTest
@testable import PeaceDeskHostKit

/// 人在外面时，任何一条路走完都得还有一份在跑，而且尽量归 launchd 管。
final class SystemAgentStarterTests: SystemTestCase {
    private struct Refusal: Error {}

    /// 把叫过谁记下来的替身。
    private final class Calls: Sendable {
        private let log = Mutex<[String]>([])
        var made: [String] { log.withLock { $0 } }

        func starter(isRunByLaunchd: Bool, launchdAgrees: Bool = true, canOpen: Bool = true) -> AgentStarter {
            AgentStarter(isRunByLaunchd: isRunByLaunchd,
                         handToLaunchd: { [self] in
                             log.withLock { $0.append("launchd") }
                             guard launchdAgrees else { throw Refusal() }
                         },
                         openDirectly: { [self] in
                             log.withLock { $0.append("直接打开") }
                             guard canOpen else { throw Refusal() }
                         })
        }
    }

    /// 直接打开的那一份，启动参数和 launchd 拉起的一模一样，只有这个变量分得出来。
    func testACopyOpenedDirectlyIsNotTakenForOneRunByLaunchd() {
        XCTAssertTrue(HostLaunchAgent.isRunning(["XPC_SERVICE_NAME": "io.peacedesk.host"]))
        for other in [["XPC_SERVICE_NAME": "application.io.peacedesk.host.1234.5678"], ["XPC_SERVICE_NAME": "0"], [:]] { XCTAssertFalse(HostLaunchAgent.isRunning(other), "\(other)") }
    }

    /// 在「登录项与扩展」里关掉了它，launchd 就不肯拉起来。
    func testARefusalByLaunchdStillLeavesACopyRunning() async throws {
        let refused = Calls()
        try await refused.starter(isRunByLaunchd: false, launchdAgrees: false).start()
        XCTAssertEqual(refused.made, ["launchd", "直接打开"])
        let accepted = Calls()
        try await accepted.starter(isRunByLaunchd: false).start()
        XCTAssertEqual(accepted.made, ["launchd"], "归它管的才会在崩溃以后再拉起来，它肯就不另开")
    }

    /// 更新时退回「直接打开」的那一份，以前点「重新打开」或者画面恢复不了时一退就没有了，从外面再也连不上。
    func testNoCopyLeavesBeforeAnotherIsStarted() async {
        let managed = Calls()
        var canLeave = await managed.starter(isRunByLaunchd: true).hasSuccessor()
        XCTAssertTrue(canLeave)
        XCTAssertEqual(managed.made, [], "launchd 自己会再拉起来，不多开")

        let orphan = Calls()
        canLeave = await orphan.starter(isRunByLaunchd: false, launchdAgrees: false).hasSuccessor()
        XCTAssertTrue(canLeave)
        XCTAssertEqual(orphan.made, ["launchd", "直接打开"], "退之前先叫起接班的")

        canLeave = await Calls().starter(isRunByLaunchd: false, launchdAgrees: false, canOpen: false).hasSuccessor()
        XCTAssertFalse(canLeave, "没有接班的就不能退：带着毛病在跑，也比一份都没有强")
    }
}

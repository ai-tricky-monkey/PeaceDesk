@testable import PeaceDeskHostKit
import XCTest

@MainActor final class HostApplicationTests: XCTestCase {
    /// 同一个可执行文件，按打开的方式做不同的事。放错地方时绝不能开始监听：授权跟着路径走，搬一次就全没了。
    func testWhatThisCopyIsFor() {
        func launch(_ arguments: String..., from location: InstallLocation = .applications) -> HostApplication.Launch {
            HostApplication.Launch(arguments: ["PeaceDeskHost"] + arguments, location: location)
        }
        XCTAssertEqual(launch(), .handOver, "人打开的那一份只负责交给 launchd")
        XCTAssertEqual(launch("-psn_0_1234"), .handOver)
        XCTAssertEqual(launch("--agent"), .agent)
        for location in [InstallLocation.elsewhere, .translocated] {
            XCTAssertEqual(launch(from: location), .explainInstallation)
            XCTAssertEqual(launch("--agent", from: location), .explainInstallation)
            XCTAssertEqual(launch("--version", from: location), .showVersion)
            XCTAssertEqual(launch("--remove-device", "随身的 Mac", from: location), .command)
        }
    }

    func testInstallationShownInTheWindow() {
        for agent in [HostLaunchAgent.Status.loaded, .unknown] { XCTAssertEqual(HostInstallation(agent), .ready, "launchctl 没回应不等于没装好") }
        for agent in [HostLaunchAgent.Status.notInstalled, .outdated, .notLoaded] { XCTAssertEqual(HostInstallation(agent), .notStartedAtLogin) }
    }

    /// 覆盖安装后正在跑的还是旧的，要认得出来。
    func testReplacingTheExecutableIsNoticed() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "peacedesk-version-\(UUID().uuidString)"), newer = file.appendingPathExtension("new")
        addTeardownBlock { try? FileManager.default.removeItem(at: file) }
        try Data("旧".utf8).write(to: file)
        let running = ExecutableVersion(at: file.path)
        XCTAssertEqual(running, ExecutableVersion(at: file.path))
        try Data("新".utf8).write(to: newer)
        _ = try FileManager.default.replaceItemAt(file, withItemAt: newer)
        XCTAssertNotEqual(running, ExecutableVersion(at: file.path))
    }
}

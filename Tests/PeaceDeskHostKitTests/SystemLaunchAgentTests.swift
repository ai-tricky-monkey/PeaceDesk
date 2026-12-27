import Synchronization
import XCTest
@testable import PeaceDeskHostKit

final class SystemLaunchAgentTests: SystemTestCase {
    /// 假的 launchctl。真的卸载要等旧的那份退出才算完，之后还可能有一小会儿装不上。
    private final class FakeLaunchd: Sendable {
        struct State {
            var loaded: NSDictionary?
            var commands: [String] = []
            /// 卸载之后，再查几次才查不到它。
            var queriesUntilGone = 0
            var isLeaving = false
            /// 查不到之后，还有几次装载会失败。
            var refusalsAfterGone = 0
            var refusesToLoad = false
            var refusesToUnload = false
            var isUnresponsive = false
        }
        let state: Mutex<State>
        init(_ change: (inout State) -> Void = { _ in }) {
            var initial = State()
            change(&initial)
            state = Mutex(initial)
        }

        var commands: [String] { state.withLock { $0.commands } }
        var loaded: NSDictionary? { state.withLock { $0.loaded } }

        @Sendable func run(_ executable: String, _ arguments: [String]) async -> SystemCommand.Result {
            XCTAssertEqual(executable, "/bin/launchctl")
            return state.withLock { state in
                state.commands.append(arguments.joined(separator: " "))
                guard !state.isUnresponsive else { return .init(exitCode: nil, output: "") }
                switch arguments.first {
                case "print":
                    if state.isLeaving, state.queriesUntilGone == 0 { state.loaded = nil }
                    if state.isLeaving { state.queriesUntilGone -= 1 }
                    return state.loaded == nil ? .init(exitCode: 113, output: "Bad request.\nCould not find service") : .init(exitCode: 0, output: "state = running")
                case "bootout":
                    guard state.loaded != nil else { return .init(exitCode: 3, output: "Boot-out failed: 3: No such process") }
                    guard !state.refusesToUnload else { return .init(exitCode: 1, output: "Operation not permitted") }
                    state.isLeaving = true
                    return .init(exitCode: 0, output: "")
                case "bootstrap":
                    state.refusalsAfterGone -= 1
                    guard state.refusalsAfterGone < 0, state.loaded == nil, !state.refusesToLoad else {
                        return .init(exitCode: 5, output: "Bootstrap failed: 5: Input/output error")
                    }
                    state.isLeaving = false
                    state.loaded = NSDictionary(contentsOfFile: arguments[2])
                    return .init(exitCode: 0, output: "")
                default:
                    return .init(exitCode: 0, output: "")
                }
            }
        }
    }

    private lazy var directory = temporaryDirectory()
    private var file: URL { directory.appendingPathComponent("io.peacedesk.host.plist") }
    private let target = "gui/501/io.peacedesk.host"

    private func agent(_ launchd: FakeLaunchd, isRunningAsAgent: Bool = false) -> HostLaunchAgent {
        HostLaunchAgent(directory: directory, run: launchd.run, userID: 501, isRunningAsAgent: isRunningAsAgent, retryPause: .milliseconds(1))
    }

    /// 上一个版本留下的自启文件，内容和现在不同。
    private func writeOldFile() throws -> NSDictionary {
        let old: NSDictionary = ["Label": "io.peacedesk.host", "ProgramArguments": ["/Applications/Old.app"], "KeepAlive": true]
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try old.write(to: file)
        return old
    }

    func testFileContainsExactlyTheAgreedKeys() async throws {
        _ = try await agent(FakeLaunchd()).install(from: .applications)
        let plist = try XCTUnwrap(NSDictionary(contentsOf: file) as? [String: Any])
        XCTAssertEqual(plist["Label"] as? String, "io.peacedesk.host")
        XCTAssertEqual(plist["ProgramArguments"] as? [String], ["/Applications/PeaceDeskHost.app/Contents/MacOS/PeaceDeskHost", "--agent"])
        XCTAssertTrue(plist["RunAtLoad"] as AnyObject === kCFBooleanTrue)
        let keepAlive = try XCTUnwrap(plist["KeepAlive"] as? [String: Any], "写成 true 的话，点「退出」会马上又被拉起来")
        XCTAssertEqual(Array(keepAlive.keys), ["SuccessfulExit"])
        XCTAssertTrue(keepAlive["SuccessfulExit"] as AnyObject === kCFBooleanFalse)
        XCTAssertEqual(plist["ProcessType"] as? String, "Interactive", "不写会被限制 CPU 和磁盘")
        XCTAssertEqual(plist["LimitLoadToSessionType"] as? String, "Aqua")
        XCTAssertEqual(plist["AssociatedBundleIdentifiers"] as? [String], ["io.peacedesk.host"])
        XCTAssertEqual(plist.count, 7)
    }

    func testInstallingLoadsIt() async throws {
        let launchd = FakeLaunchd()
        let result = try await agent(launchd).install(from: .applications)
        XCTAssertEqual(result, .loaded)
        XCTAssertEqual(launchd.commands, ["print \(target)", "bootstrap gui/501 \(file.path)"])
        XCTAssertEqual(launchd.loaded, NSDictionary(contentsOf: file))
    }

    func testSameContentIsNotLoadedTwice() async throws {
        let launchd = FakeLaunchd()
        _ = try await agent(launchd).install(from: .applications)
        launchd.state.withLock { $0.commands = [] }
        var result = try await agent(launchd).install(from: .applications)
        XCTAssertEqual(result, .alreadyLoaded)
        XCTAssertEqual(launchd.commands, ["print \(target)", "kickstart \(target)"], "不重新装载；点过「退出」的话它没在跑，要叫起来，但不能带 -k 把正在用的杀掉")
        launchd.state.withLock { $0.commands = [] }
        result = try await agent(launchd, isRunningAsAgent: true).install(from: .applications)
        XCTAssertEqual(result, .alreadyLoaded)
        XCTAssertEqual(launchd.commands, ["print \(target)"])
    }

    func testSameContentThatIsNotLoadedIsJustLoaded() async throws {
        _ = try await agent(FakeLaunchd()).install(from: .applications)
        // 换成二进制格式，内容不变。
        let plist = try XCTUnwrap(NSDictionary(contentsOf: file))
        try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0).write(to: file)
        let before = try Data(contentsOf: file), launchd = FakeLaunchd()
        let result = try await agent(launchd).install(from: .applications)
        XCTAssertEqual(result, .loaded)
        XCTAssertEqual(launchd.commands, ["print \(target)", "bootstrap gui/501 \(file.path)"])
        XCTAssertEqual(try Data(contentsOf: file), before, "内容相同就不重写")
    }

    func testChangedContentIsUnloadedFirst() async throws {
        let old = try writeOldFile()
        // 旧的那份退出得慢，这期间一直查得到它，也装不上新的。
        let launchd = FakeLaunchd { $0.loaded = old; $0.queriesUntilGone = 35; $0.refusalsAfterGone = 3 }
        let result = try await agent(launchd).install(from: .applications)
        XCTAssertEqual(result, .loaded)
        XCTAssertEqual(launchd.commands, ["print \(target)", "bootout \(target)"] + Array(repeating: "print \(target)", count: 36)
            + Array(repeating: "bootstrap gui/501 \(file.path)", count: 4))
        XCTAssertEqual(launchd.loaded?["ProcessType"] as? String, "Interactive")
    }

    /// 旧的卸不掉就别往下走，但新内容要写好，下次登录就对了。
    func testStuckOldJobIsReportedAfterSavingTheNewFile() async throws {
        let old = try writeOldFile()
        let launchd = FakeLaunchd { $0.loaded = old; $0.refusesToUnload = true }
        do {
            _ = try await agent(launchd).install(from: .applications)
            XCTFail("旧的还在跑，不能算装好")
        } catch HostLaunchAgent.Failure.launchctl(let reason) {
            XCTAssertTrue(reason.contains("Operation not permitted"), reason)
        }
        XCTAssertEqual(NSDictionary(contentsOf: file)?["ProcessType"] as? String, "Interactive")
    }

    /// 自己就是 launchd 拉起的那一份：卸载等于杀掉自己，后面的装载就没人做了。
    func testTheAgentItselfOnlyUpdatesTheFile() async throws {
        let old = try writeOldFile()
        let launchd = FakeLaunchd { $0.loaded = old }
        let result = try await agent(launchd, isRunningAsAgent: true).install(from: .applications)
        XCTAssertEqual(result, .savedForNextLogin)
        XCTAssertEqual(launchd.commands, ["print \(target)"])
        XCTAssertEqual(NSDictionary(contentsOf: file)?["ProcessType"] as? String, "Interactive")
    }

    func testNothingIsWrittenOutsideApplications() async {
        for location in [InstallLocation.translocated, .elsewhere] {
            let launchd = FakeLaunchd()
            do {
                _ = try await agent(launchd).install(from: location)
                XCTFail("不在「应用程序」里不该装")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("应用程序"), error.localizedDescription)
            }
            XCTAssertEqual(launchd.commands, [])
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        }
    }

    func testRefusalToLoadIsExplained() async {
        for launchd in [FakeLaunchd { $0.refusesToLoad = true }, FakeLaunchd { $0.isUnresponsive = true }] {
            do {
                _ = try await agent(launchd).install(from: .applications)
                XCTFail("没装上不能算成功")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("登录项与扩展"), "要告诉人去哪里看")
            }
        }
    }

    func testUninstallRemovesTheFileAndUnloads() async throws {
        let launchd = FakeLaunchd()
        _ = try await agent(launchd).install(from: .applications)
        try await agent(launchd).uninstall()
        XCTAssertNil(launchd.loaded)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        try await agent(launchd).uninstall()
    }

    /// 关掉「登录时自动打开」以后，又从访达里打开了一次。装载着的那一份还在跑，不能为了补一个文件把它杀掉。
    func testOpeningAgainAfterTurningItOffKeepsTheRunningCopy() async throws {
        let launchd = FakeLaunchd()
        _ = try await agent(launchd).install(from: .applications)
        for _ in 0..<2 { try agent(launchd).stopOpeningAtLogin() }
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertNotNil(launchd.loaded, "正在跑的不受影响")
        launchd.state.withLock { $0.commands = [] }
        let result = try await agent(launchd).install(from: .applications)
        XCTAssertEqual(result, .alreadyLoaded)
        XCTAssertEqual(launchd.commands, ["print \(target)", "kickstart \(target)"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }

    /// 换成新版之前要先停下旧的，退出了才算停好。
    func testStoppingWaitsUntilItIsGone() async throws {
        let launchd = FakeLaunchd { $0.queriesUntilGone = 3 }
        _ = try await agent(launchd).install(from: .applications)
        launchd.state.withLock { $0.commands = [] }
        try await agent(launchd).stop()
        XCTAssertNil(launchd.loaded)
        XCTAssertEqual(launchd.commands, ["bootout \(target)"] + Array(repeating: "print \(target)", count: 4))
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), "只是停下，下次登录照样打开")
        try await agent(launchd).stop()
    }

    func testFailureToUnloadIsReported() async throws {
        let launchd = FakeLaunchd { $0.refusesToUnload = true }
        _ = try await agent(launchd).install(from: .applications)
        do {
            try await agent(launchd).uninstall()
            XCTFail("还装着不能算卸载成功")
        } catch HostLaunchAgent.Failure.launchctl(let reason) {
            XCTAssertTrue(reason.contains("Operation not permitted"), reason)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "至少下次登录不会再起来")
    }

    func testStatusTellsWhatIsMissing() async throws {
        var status = await agent(FakeLaunchd()).status()
        XCTAssertEqual(status, .notInstalled)
        let old = try writeOldFile()
        status = await agent(FakeLaunchd { $0.loaded = old }).status()
        XCTAssertEqual(status, .outdated)
        let launchd = FakeLaunchd()
        _ = try await agent(launchd).install(from: .applications)
        status = await agent(launchd).status()
        XCTAssertEqual(status, .loaded)
        status = await agent(FakeLaunchd()).status()
        XCTAssertEqual(status, .notLoaded)
        status = await agent(FakeLaunchd { $0.isUnresponsive = true }).status()
        XCTAssertEqual(status, .unknown, "launchctl 没回应时不能说没装")
    }

    /// 覆盖安装之后，跑着的还是旧版。
    func testRestartReplacesTheRunningCopy() async throws {
        let launchd = FakeLaunchd()
        try await agent(launchd).restart()
        XCTAssertEqual(launchd.commands, ["kickstart -k \(target)"])
    }

    /// 系统的原话是英文，只进日志。弹框里只说人该做什么。
    func testTheSystemsOwnWordsStayOutOfTheMessage() {
        let message = HostLaunchAgent.Failure.launchctl("Bootstrap failed: 5: Input/output error").localizedDescription
        XCTAssertFalse(message.contains("Bootstrap"), message)
        XCTAssertTrue(message.contains("登录项与扩展"), message)
    }

    // MARK: 安装位置

    func testOnlyTheFixedPathCountsAsInstalled() {
        XCTAssertEqual(InstallLocation(bundlePath: "/Applications/PeaceDeskHost.app"), .applications)
        XCTAssertEqual(InstallLocation(bundlePath: "/Applications/PeaceDeskHost.app/"), .applications)
        for path in ["/Users/me/Downloads/PeaceDeskHost.app", "/Users/me/Applications/PeaceDeskHost.app", "/Applications/Tools/PeaceDeskHost.app",
                     "/Applications/PeaceDeskHost 2.app", "/Volumes/PeaceDesk/PeaceDeskHost.app", "/opt/build/debug", ""] {
            XCTAssertEqual(InstallLocation(bundlePath: path), .elsewhere, "自启文件写死了路径，别处的一份不算：\(path)")
        }
    }

    func testTranslocatedCopyIsRecognised() {
        XCTAssertEqual(InstallLocation(bundlePath: "/private/var/folders/zz/abc/T/AppTranslocation/0A1B2C3D/d/PeaceDeskHost.app"), .translocated)
    }

    func testTestRunnerIsNotInstalled() { XCTAssertEqual(InstallLocation.current, .elsewhere) }
}

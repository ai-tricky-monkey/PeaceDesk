import PeaceDeskCore
import PeaceDeskLink
import Foundation
import os

/// 登录后自动运行被控端，崩溃后自动重启。
public struct HostLaunchAgent: Sendable {
    public static let label = "io.peacedesk.host"
    private static let log = Logger(subsystem: "peacedesk", category: "agent")

    public enum Installation: Equatable, Sendable {
        /// 已经装载着同样的内容，只确认了它在跑。
        case alreadyLoaded
        /// 刚装载好，launchd 随即拉起带 `--agent` 的那一份。
        case loaded
        /// 自己就是 launchd 拉起的那一份，只更新了文件，下次登录生效。这时去卸载等于杀掉自己，后面的装载就没人做了。
        case savedForNextLogin
    }

    public enum Status: Equatable, Sendable {
        case notInstalled
        /// 自启文件是旧版本留下的，或者被改过。
        case outdated
        case notLoaded
        case loaded
        /// launchctl 没有回应。
        case unknown
    }

    public enum Failure: LocalizedError, Equatable {
        case wrongLocation(InstallLocation)
        case launchctl(String)

        public var errorDescription: String? {
            switch self {
            case .wrongLocation: String(localized: "先把 PeaceDeskHost 拖进「应用程序」文件夹，再从那里打开")
            case .launchctl: String(localized: "登录后自动运行没有设置成功。到「系统设置 → 通用 → 登录项与扩展」看看 PeaceDeskHost 有没有被关掉")
            }
        }
    }

    private let file: URL
    private let run: SystemCommand.Runner
    private let domain: String
    private let isRunningAsAgent: Bool
    private let retryPause: Duration

    /// 看启动参数分不出来：launchd 不肯时直接打开的那一份也带着 `--agent`，却不归它管。
    static func isRunning(_ environment: [String: String]) -> Bool { environment["XPC_SERVICE_NAME"] == label }
    static let isRunningThisProcess = isRunning(ProcessInfo.processInfo.environment)

    public init() {
        self.init(directory: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents"),
                  run: { await SystemCommand.run($0, $1) }, userID: getuid(),
                  isRunningAsAgent: Self.isRunningThisProcess, retryPause: .milliseconds(500))
    }

    init(directory: URL, run: @escaping SystemCommand.Runner, userID: uid_t, isRunningAsAgent: Bool, retryPause: Duration) {
        file = directory.appendingPathComponent("\(Self.label).plist")
        self.run = run
        domain = "gui/\(userID)"
        self.isRunningAsAgent = isRunningAsAgent
        self.retryPause = retryPause
    }

    private var target: String { "\(domain)/\(Self.label)" }

    static var propertyList: NSDictionary {
        [
            "Label": label,
            "ProgramArguments": ["\(InstallLocation.bundlePath)/Contents/MacOS/PeaceDeskHost", "--agent"],
            "RunAtLoad": true,
            // 只在崩溃后重启。点「退出」是以 0 结束，不会又被拉起来。
            "KeepAlive": ["SuccessfulExit": false],
            // 不写就按后台任务限制 CPU 和磁盘，采集和发送的节奏会受影响。
            "ProcessType": "Interactive",
            "LimitLoadToSessionType": "Aqua",
            // 有了它，系统设置里的登录项和授权才认得出这是 PeaceDeskHost。
            "AssociatedBundleIdentifiers": [label],
        ]
    }

    /// 装好，并保证有一份在跑。手动打开的那一份调用它之前要先放掉单实例锁，否则拉起来的那份会以为已经有人在跑。
    @discardableResult
    public func install(from location: InstallLocation = .current) async throws -> Installation {
        guard location == .applications else { throw Failure.wrongLocation(location) }
        guard let isLoaded = await isLoaded() else { throw Failure.launchctl("launchctl 没有回应") }
        let saved = NSDictionary(contentsOf: file), isCurrent = saved == Self.propertyList
        // 文件没了还装载着，是人关掉了「登录时自动打开」。装载着的那一份是好的，不能为了补一个文件把它杀掉。
        if isLoaded, isCurrent || saved == nil {
            if !isCurrent { try save() }
            // 从菜单退出过之后，它仍然装载着，但没有在跑。
            if !isRunningAsAgent { _ = await launchctl("kickstart", target) }
            return .alreadyLoaded
        }
        // 先写文件：后面哪一步没成功，下次登录也已经是新的。
        if !isCurrent { try save() }
        if isLoaded {
            if isRunningAsAgent { return .savedForNextLogin }
            try await unload()
        }
        var result = await launchctl("bootstrap", domain, file.path)
        // 刚卸载完的一小会儿里，装载会报「Input/output error」。
        for _ in 1..<10 where result.exitCode != 0 && result.exitCode != nil {
            try? await Task.sleep(for: retryPause)
            result = await launchctl("bootstrap", domain, file.path)
        }
        guard result.exitCode == 0 else { throw Failure.launchctl(result.output) }
        return .loaded
    }

    private func save() throws { try PrivateFile.write(PropertyListSerialization.data(fromPropertyList: Self.propertyList, format: .xml, options: 0), to: file) }

    /// 自己就是 launchd 拉起的那一份时，会在这里被一起结束，所以要最后调。
    public func uninstall() async throws {
        // 先删文件：就算卸载没成功，下次登录也不会再起来。
        try stopOpeningAtLogin()
        try await unload()
    }

    /// 下次登录不再自动打开。正在跑的不受影响，崩溃了也照样会被拉起来。
    func stopOpeningAtLogin() throws {
        do { try FileManager.default.removeItem(at: file) } catch CocoaError.fileNoSuchFile {}
    }

    /// 结束正在跑的那一份，换成磁盘上现在的版本。覆盖安装之后要调。
    public func restart() async throws {
        let result = await launchctl("kickstart", "-k", target)
        guard result.exitCode == 0 else { throw Failure.launchctl(result.output) }
    }

    public func status() async -> Status {
        guard FileManager.default.fileExists(atPath: file.path) else { return .notInstalled }
        guard NSDictionary(contentsOf: file) == Self.propertyList else { return .outdated }
        return switch await isLoaded() {
        case true: .loaded
        case false: .notLoaded
        default: .unknown
        }
    }

    /// 停下正在跑的那一份，退出了才返回。本来就没在跑也算停好了。
    func stop() async throws { try await unload() }

    /// 正在跑的那份退出了才算卸载完。launchd 等多久才强行结束它由系统定，26.7.1 上是 5 秒。36 是「正在卸载」，别的失败不必等。
    private func unload() async throws {
        let result = await launchctl("bootout", target)
        for _ in 0..<(result.exitCode == 0 || result.exitCode == 36 ? 50 : 1) {
            guard let isLoaded = await isLoaded() else { throw Failure.launchctl("launchctl 没有回应") }
            guard isLoaded else { return }
            try? await Task.sleep(for: retryPause)
        }
        throw Failure.launchctl(result.output)
    }

    private func isLoaded() async -> Bool? {
        switch await launchctl("print", target).exitCode {
        case 0: true
        // 查了 26.7.1：没有这一项时以 113 退出。
        case 113: false
        default: nil
        }
    }

    private func launchctl(_ arguments: String...) async -> SystemCommand.Result {
        let result = await run("/bin/launchctl", arguments)
        // 原话是英文，只有修它的人看得懂，不放进给人看的话里。
        if result.exitCode != 0 { Self.log.notice("launchctl \(arguments.joined(separator: " "), privacy: .public)：\(result.output, privacy: .public)") }
        return result
    }
}

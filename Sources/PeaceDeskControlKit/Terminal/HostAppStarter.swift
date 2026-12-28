import PeaceDeskCore
import PeaceDeskLink
import Foundation

/// PeaceDeskHost 没在运行时，从那台 Mac 的 SSH 把它打开。
enum HostAppStarter {
    /// 写死的，不拼任何那台 Mac 给的内容。没授权过钥匙时，拷给人自己去运行。
    static let command = "launchctl kickstart -k gui/$(id -u)/io.peacedesk.host"

    struct Failure: LocalizedError, Equatable {
        var reason: String
        var errorDescription: String? { String(localized: "没能把 PeaceDeskHost 叫起来：\(reason)") }
    }

    /// 依次试每个地址，在那台 Mac 上运行成了才返回。登录要用钥匙，可能会弹指纹框。
    /// - Parameter timeout: 每个地址最多等这么久，人按指纹的时间也在里面。
    static func start(through shell: RemoteShell, agent: SSHAgent, sshPath: String, timeout: Duration = .seconds(60)) async throws {
        var last = Failure(reason: "")
        for index in shell.addresses.indices {
            let files = SSHFiles(in: agent.folder)
            try files.writeKnownHosts(of: shell)
            defer { files.remove() }
            // 登录 shell 是哪一种都不一定，都交给 sh。
            let arguments = shell.arguments(agent: agent, files: files, misses: index, running: "exec /bin/sh -c '\(command)'")
            let (exitCode, wasWaitingForUser) = try await run(sshPath, arguments, agent, timeout)
            try Task.checkCancellation()
            switch exitCode {
            case 0: return
            case _ where wasWaitingForUser: throw Failure(reason: String(localized: "没有等到你确认身份"))
            // 连不上的 ssh 自己会报错。等到时限还没结束，是连上了却没做完，换个地址也一样。
            case nil: throw Failure(reason: String(localized: "那台 Mac 没有回音"))
            // 别的退出码来自那边的 launchctl。
            case let code? where code != 255: throw Failure(reason: String(localized: "那台 Mac 可能停在登录窗口，或者没有让它登录后自动运行"))
            default:
                let log = files.readLog(), outcome = TerminalConnection.outcome(exitCode: exitCode, log: log)
                // 指纹框点了取消，ssh 只会说登录被拒绝。
                last = Failure(reason: log.contains("signing failed") ? String(localized: "没有确认是你本人") : outcome.reason)
                guard outcome.retries || outcome.isAnotherMachine else { throw last }
            }
        }
        throw last
    }

    /// - Returns: 到时间还没结束、被信号结束，退出码都是 nil。
    private static func run(_ sshPath: String, _ arguments: [String], _ agent: SSHAgent, _ timeout: Duration) async throws -> (exitCode: Int32?, wasWaitingForUser: Bool) {
        let process = Process(), (exits, exit) = AsyncStream<Int32?>.makeStream()
        process.executableURL = URL(fileURLWithPath: sshPath)
        process.arguments = arguments
        process.environment = RemoteShell.environment.reduce(into: [:]) { environment, entry in
            let parts = entry.split(separator: "=", maxSplits: 1).map(String.init)
            environment[parts[0]] = parts[1]
        }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { exit.yield($0.terminationReason == .exit ? $0.terminationStatus : nil) }
        let pid = try agent.startClient {
            try process.run()
            return process.processIdentifier
        }
        let deadline = Task {
            try await Task.sleep(for: timeout)
            exit.finish()
        }
        defer { deadline.cancel() }
        let exitCode = await exits.first { _ in true } ?? nil
        // 到时间了，或者应用正要退出。
        if process.isRunning { process.terminate() }
        return (exitCode, agent.endClient(pid))
    }
}

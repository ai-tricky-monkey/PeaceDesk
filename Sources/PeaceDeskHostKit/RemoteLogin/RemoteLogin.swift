import PeaceDeskCore
import PeaceDeskLink
import Foundation

public enum RemoteLoginError: Error, LocalizedError, Equatable {
    case sessionsSurvived(String)
    case noResponse(String)

    public var errorDescription: String? {
        switch self {
        case .sessionsSurvived(let detail): String(localized: "没能结束远程终端：\(detail)")
        case .noResponse(let command): String(localized: "\(command) 没有响应")
        }
    }
}

/// 本机的系统「远程登录」：主控端开终端要知道的信息，以及取消配对时的收尾。
public struct RemoteLogin: Sendable {
    /// 执行一条命令，返回退出码和合在一起的输出。
    public typealias CommandRunner = @Sendable (_ executable: String, _ arguments: [String]) async throws -> (status: Int32, output: String)

    /// 主控端的远端命令只认这几个位置，两边必须一致，否则取消配对时会漏掉会话。
    public static let tmuxPaths = ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/opt/local/bin/tmux"]
    static let screenPath = "/usr/bin/screen"
    /// 主控端的远端命令放在主目录里的两个小文件，让系统的 screen 能往上翻。两边必须一致。没了也不要紧，下次连上会再写。
    static let terminalFiles = "Library/Caches/io.peacedesk.host/Terminal"

    private let hostKeyFolder: URL
    private let sshPort: UInt16
    private let tmuxPaths: [String]
    private let run: CommandRunner
    /// 结束之后隔多久再看一遍，测试里调快。
    var recheckInterval = Duration.milliseconds(100)

    public init(hostKeyFolder: URL = URL(fileURLWithPath: "/etc/ssh"), sshPort: UInt16 = 22, tmuxPaths: [String] = RemoteLogin.tmuxPaths,
                run: CommandRunner? = nil) {
        self.hostKeyFolder = hostKeyFolder
        self.sshPort = sshPort
        self.tmuxPaths = tmuxPaths
        self.run = run ?? { try await Self.runCommand($0, $1) }
    }

    public var userName: String { NSUserName() }

    /// 主机公钥，每行「类型 base64」。从没打开过「远程登录」的机器还没有生成，返回空。
    public func hostPublicKeys() -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: hostKeyFolder.path)) ?? []
        return names.filter { $0.hasPrefix("ssh_host_") && $0.hasSuffix("_key.pub") }.sorted().compactMap { name in
            guard let content = try? String(contentsOf: hostKeyFolder.appendingPathComponent(name), encoding: .utf8) else { return nil }
            let fields = content.split(whereSeparator: \.isWhitespace)
            // 公钥内部还带一份类型，对不上说明文件坏了，发过去也连不上。
            guard fields.count >= 2, let blob = Data(base64Encoded: String(fields[1])),
                  blob.starts(with: Data([0, 0, 0, UInt8(truncatingIfNeeded: fields[0].utf8.count)]) + Data(fields[0].utf8)) else { return nil }
            return "\(fields[0]) \(fields[1])"
        }
    }

    /// 「远程登录」开着没有。只连 127.0.0.1，最多等 1 秒。每问一次系统都会起一个 sshd，不要高频轮询。
    public func isListening() -> Bool {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        guard fcntl(descriptor, F_SETFL, O_NONBLOCK) == 0 else { return false }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = sshPort.bigEndian
        address.sin_addr.s_addr = UInt32(INADDR_LOOPBACK).bigEndian
        let result = withUnsafePointer(to: address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        if result == 0 { return true }
        guard errno == EINPROGRESS else { return false }
        var waiting = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0), failure: Int32 = 0, size = socklen_t(MemoryLayout<Int32>.size)
        guard poll(&waiting, 1, 1_000) == 1, getsockopt(descriptor, SOL_SOCKET, SO_ERROR, &failure, &size) == 0 else { return false }
        return failure == 0
    }

    /// 结束这台设备开的全部终端，断开它映射端口的连接。先撤销它的公钥再调用，否则它会马上连回来。
    public func endSessions(of device: DeviceID) async throws {
        let group = "peacedesk-\(device)"
        var alive: [String] = []
        // 收到结束命令不等于已经结束，要再看一遍，确认没有了才算数。
        for attempt in 0..<10 {
            if attempt > 0 { try await Task.sleep(for: recheckInterval) }
            alive = try await stopSessions(in: group)
            if alive.isEmpty { return }
        }
        throw RemoteLoginError.sessionsSurvived(alive.joined(separator: String(localized: "、")))
    }

    /// 给还活着的会话都发一遍结束命令，返回它们的名字。
    private func stopSessions(in group: String) async throws -> [String] {
        var alive: [String] = []
        for tmux in tmuxPaths where FileManager.default.isExecutableFile(atPath: tmux) {
            let result = try await run(tmux, ["-L", group, "kill-server"])
            if result.status == 0 { alive.append(group); continue }
            // 「本来就没有」也算失败退出。其他失败说明会话可能还在，不能当作已经结束。
            guard result.output.contains("no server running") || result.output.contains("error connecting") else {
                throw RemoteLoginError.sessionsSurvived(result.output.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }
        // 第一行以 `\r\n` 结尾，按 `\n` 切会把它和第一个会话粘在一起，漏掉那个会话。
        for line in try await run(Self.screenPath, ["-ls"]).output.split(whereSeparator: \.isNewline) where line.hasPrefix("\t") {
            let columns = line.split(separator: "\t")
            // 状态在最后一列。异常退出留下的死套接字结束不掉，也没有进程。
            guard columns.count >= 2, !columns[columns.count - 1].lowercased().contains("dead"),
                  let dot = columns[0].firstIndex(of: "."), columns[0][dot...].hasPrefix(".\(group)-") else { continue }
            _ = try await run(Self.screenPath, ["-S", String(columns[0]), "-X", "quit"])
            alive.append(String(columns[0]))
        }
        // 映射端口的连接上没有会话可以结束。主控端在上面放了一个带记号的命令（`PortForwarding.remoteCommand`），它的父进程就是承载这条连接的 sshd。
        let processes = try await run("/bin/ps", ["-axwwo", "pid=,ppid=,command="]).output.split(whereSeparator: \.isNewline).map { $0.split(separator: " ", maxSplits: 2) }.filter { $0.count == 3 }
        for process in processes where process[2].hasSuffix(" \(group)-ports") {
            // 只断开 sshd。这台 Mac 上也开着 PeaceDesk 的话，它启动的 ssh 命令行里有同样的记号，父进程却是 PeaceDesk。
            guard let connection = processes.first(where: { $0[0] == process[1] && $0[2].contains("sshd") }) else { continue }
            _ = try await run("/bin/kill", [String(connection[0])])
            alive.append("\(group)-ports")
        }
        return alive
    }

    static func runCommand(_ executable: String, _ arguments: [String], timeout: Duration = .seconds(5)) async throws -> (status: Int32, output: String) {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process(), pipe = Pipe(), exited = DispatchSemaphore(value: 0)
                process.executableURL = URL(fileURLWithPath: executable)
                process.arguments = arguments
                // 不继承环境：用户设过 TMUX_TMPDIR 或 SCREENDIR 的话，会去别的地方找会话。
                process.environment = ["HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8"]
                process.standardInput = FileHandle.nullDevice
                process.standardOutput = pipe
                process.standardError = pipe
                process.terminationHandler = { _ in exited.signal() }
                do { try process.run() } catch { return continuation.resume(throwing: error) }
                let pid = process.processIdentifier, deadline = DispatchWorkItem { kill(pid, SIGKILL) }
                DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(Int(timeout / .milliseconds(1))), execute: deadline)
                let output = pipe.fileHandleForReading.readDataToEndOfFile()
                exited.wait()
                deadline.cancel()
                guard process.terminationReason == .exit else { return continuation.resume(throwing: RemoteLoginError.noResponse(executable)) }
                continuation.resume(returning: (process.terminationStatus, String(decoding: output, as: UTF8.self)))
            }
        }
    }
}

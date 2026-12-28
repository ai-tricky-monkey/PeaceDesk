import AppKit
import PeaceDeskCore
import PeaceDeskLink

/// 配对过的 Mac 开的一个终端。那边关了窗口，它还在这台 Mac 上跑着。
public struct RunningTerminal: Equatable, Sendable {
    /// 跑在哪里面，决定了怎么接。
    enum Session: Equatable, Sendable {
        case tmux(path: String)
        /// 全名，例如「4321.peacedesk-0a0a0a0a-1.」。
        case screen(name: String)
    }

    public var device: DeviceID
    /// 在那台 Mac 上是第几个终端。
    public var number: Int
    /// 最后一次有人在里面按键。查不出来是 nil。
    public var lastUsedAt: Date?
    var session: Session
}

/// 找出还在跑的远程终端，在系统的「终端」里接着用。
///
/// 会话的名字这台 Mac 上谁都能起，所以只认主控端的起法（`RemoteShell.remoteCommand`）。人自己开的 tmux、screen 会话不列，也不碰。
struct RunningTerminals: Sendable {
    /// 也可能是 tmux 自己卡住了，所以不说死。
    struct Gone: LocalizedError { var errorDescription: String? { String(localized: "那个终端找不到了，多半已经结束。") } }

    var tmuxPaths = RemoteLogin.tmuxPaths
    var screenPath = RemoteLogin.screenPath
    var ttyFolder = "/dev"
    var run: RemoteLogin.CommandRunner = { try await RemoteLogin.runCommand($0, $1) }
    /// 测试时换掉，不能真的打开「终端」。
    var open: @Sendable (URL) async throws -> Void = { try await openInTerminal($0) }
    /// 「终端」什么时候读到、什么时候接上，都没法知道，只能隔这么久再看一次。
    var retryInterval = Duration.milliseconds(500)

    // MARK: 找

    /// - Parameter devices: 配对过的那几台。查不出来的当作没有，下一次再查。
    func opened(by devices: [DeviceID]) async -> [RunningTerminal] {
        guard !devices.isEmpty else { return [] }
        let screens = (try? await run(screenPath, ["-ls"]).output) ?? ""
        let processes = screens.contains(".peacedesk-") ? (try? await run("/bin/ps", ["-axo", "ppid=,tty="]).output) ?? "" : ""
        var found: [RunningTerminal] = []
        for device in devices { found += await (inTmux(of: device) + inScreen(of: device, listed: screens, processes: processes)).sorted { $0.number < $1.number } }
        return found
    }

    private func inTmux(of device: DeviceID) async -> [RunningTerminal] {
        // 那边的命令也是用第一个装着的。没有会话时它会出错退出。
        guard let tmux = tmuxPaths.first(where: FileManager.default.isExecutableFile),
              let result = try? await run(tmux, ["-L", Self.group(of: device), "list-sessions", "-F", "#{session_activity} #{session_name}"]), result.status == 0 else { return [] }
        return result.output.split(whereSeparator: \.isNewline).compactMap { line in
            let parts = line.split(separator: " ", maxSplits: 1)
            guard parts.count == 2, let usedAt = UInt32(parts[0]), let number = Self.number(parts[1]) else { return nil }
            return RunningTerminal(device: device, number: number, lastUsedAt: Date(timeIntervalSince1970: TimeInterval(usedAt)), session: .tmux(path: tmux))
        }
    }

    /// 一行一个，前后都是制表符，状态在最后一列。死掉的接不上。
    private func inScreen(of device: DeviceID, listed: String, processes: String) -> [RunningTerminal] {
        listed.split(whereSeparator: \.isNewline).compactMap { line in
            let columns = line.split(separator: "\t")
            guard columns.count >= 2, !columns[columns.count - 1].lowercased().contains("dead"), let process = UInt32(columns[0].prefix { $0 != "." }) else { return nil }
            let name = String(columns[0]), start = "\(process).\(Self.group(of: device))-"
            // 照这三样重新拼一遍，一模一样的才是我们起的。
            guard name.hasPrefix(start), let number = Self.number(name.dropFirst(start.count).dropLast()), name == "\(start)\(number)." else { return nil }
            return RunningTerminal(device: device, number: number, lastUsedAt: lastRead(inside: process, listed: processes), session: .screen(name: name))
        }
    }

    /// screen 自己不说多久没动。和系统的 `w` 一样，看它启动的程序最后一次从终端设备读按键是什么时候，只有输出不算。
    private func lastRead(inside screen: UInt32, listed processes: String) -> Date? {
        processes.split(whereSeparator: \.isNewline).compactMap { line in
            let columns = line.split(separator: " ")
            var device = stat()
            guard columns.count == 2, columns[0] == String(screen), stat("\(ttyFolder)/\(columns[1])", &device) == 0 else { return nil }
            return Date(timeIntervalSince1970: TimeInterval(device.st_atimespec.tv_sec))
        }.max()
    }

    private static func group(of device: DeviceID) -> String { "peacedesk-\(device)" }

    /// 主控端的标签页从 1 数起，会话就叫这个号。
    private static func number(_ name: Substring) -> Int? {
        guard let number = Int(name), (1...9_999).contains(number), String(number) == name else { return nil }
        return number
    }

    // MARK: 接

    /// 在系统的「终端」里接着用。
    /// - Parameter folder: 每次都写同一个文件，用过就没了。
    func continueHere(_ terminal: RunningTerminal, in folder: URL) async throws {
        // 菜单上看到的可能是半分钟以前的。
        guard await opened(by: [terminal.device]).contains(where: { $0.session == terminal.session && $0.number == terminal.number }) else { throw Gone() }
        if case .tmux(let tmux) = terminal.session {
            // 那边还连着时，大小按最后动过的那边算，免得被小窗口挤成一条。只改这台设备自己的那一份；老的 tmux 不认这个选项，就照它原来的。
            _ = try? await run(tmux, ["-L", Self.group(of: terminal.device), "set-window-option", "-g", "window-size", "latest"])
            // 那边往上滑过的话，画面停在前面的输出上，在这边敲的字也到不了 shell。没有滑过，它会出错退出。
            _ = try? await run(tmux, ["-L", Self.group(of: terminal.device), "send-keys", "-t", "=\(terminal.number):", "-X", "cancel"])
        }
        let file = folder.appending(path: "terminal.command")
        while Self.isStillToBeRead(file) { try await Task.sleep(for: retryInterval) }
        try PrivateFile.write(Data("#!/bin/sh\n/bin/rm -f \"$0\"\nexec \(command(for: terminal))\n".utf8), to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        try await open(file)
        // 那边还连着时，screen 不会照这边的窗口改大小，字会叠在一起。不知道哪一次说的时候已经接上了，所以多说几遍，说多了也没有坏处。
        guard case .screen(let name) = terminal.session else { return }
        for _ in 0..<20 {
            try await Task.sleep(for: retryInterval)
            _ = try? await run(screenPath, ["-S", name, "-X", "fit"])
        }
    }

    /// 接连挑两个时，「终端」可能刚启动，还没读到上一个。这时盖掉它，两个窗口接到的会是同一个终端。过了 10 秒还在，就是没人会读了。
    private static func isStillToBeRead(_ file: URL) -> Bool {
        guard let writtenAt = try? FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date else { return false }
        return abs(writtenAt.timeIntervalSinceNow) < 10
    }

    /// 接回去的那一条命令，不挤掉还连着的。
    ///
    /// 先去掉四个变量：人在「终端」的配置里设过的话，会到别的地方去找会话，或者以为是套在另一个 tmux、screen 里，不让接。
    private func command(for terminal: RunningTerminal) -> String {
        let attach = switch terminal.session {
        // 「=」是名字要一模一样。
        case .tmux(let tmux): [tmux, "-u", "-L", Self.group(of: terminal.device), "attach-session", "-t", "=\(terminal.number)"]
        case .screen(let name): [screenPath, "-U", "-x", name]
        }
        return (["/usr/bin/env", "-u", "TMUX", "-u", "TMUX_TMPDIR", "-u", "STY", "-u", "SCREENDIR"] + attach).map(Self.quoted).joined(separator: " ")
    }

    /// 单引号里什么都不会被 shell 当成命令，除了单引号自己。
    static func quoted(_ word: String) -> String { "'" + word.replacing("'", with: "'\\''") + "'" }

    /// 指明用系统自带的那个：`.command` 文件可能被人改成用编辑器打开。
    private static func openInTerminal(_ file: URL) async throws {
        guard let terminal = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") else { throw CocoaError(.fileNoSuchFile) }
        _ = try await NSWorkspace.shared.open([file], withApplicationAt: terminal, configuration: NSWorkspace.OpenConfiguration())
    }
}

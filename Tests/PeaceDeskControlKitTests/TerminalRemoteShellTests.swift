@testable import PeaceDeskHostKit
import PeaceDeskLink
import XCTest
@testable import PeaceDeskControlKit

final class TerminalRemoteShellTests: XCTestCase {
    private static let hostKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8g"
    private var folder = URL(fileURLWithPath: "/")

    override func setUpWithError() throws {
        // 真实的位置在 Application Support 里，名字带空格。
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("peacedesk \(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: folder) }

    private func shell(addresses: [String] = ["192.168.1.5"], port: UInt16 = 22, userName: String = "me", hostPublicKeys: [String] = [hostKey],
                       session: String = "1", isKeyAuthorized: Bool = true) throws -> RemoteShell {
        try RemoteShell(host: terminalDevice(0x0A), addresses: addresses, port: port, userName: userName, hostPublicKeys: hostPublicKeys,
                        controller: terminalDevice(0xC0), session: session, isKeyAuthorized: isKeyAuthorized)
    }

    // MARK: ssh 参数

    /// 以 ssh 自己解析出来的为准，写错一个选项名或引号都会在这里露出来。`-G` 只打印，不联网。
    func testSSHUnderstandsEveryOption() throws {
        let agent = try SSHAgent(key: .temporary(), in: folder)
        defer { agent.stop() }
        let files = SSHFiles(knownHosts: URL(fileURLWithPath: "/tmp/known hosts"), log: URL(fileURLWithPath: "/dev/null"))
        func effective(_ shell: RemoteShell, running command: String? = nil) throws -> [String: [String]] {
            let result = try TerminalCommand.run("/usr/bin/ssh", ["-G"] + shell.arguments(agent: agent, files: files, running: command))
            XCTAssertEqual(result.status, 0, result.text)
            let options = result.text.split(separator: "\n").map { $0.split(separator: " ", maxSplits: 1).map(String.init) }
            return Dictionary(grouping: options) { $0[0] }.mapValues { $0.map { $0.count > 1 ? $0[1] : "" } }
        }
        let authorized = try effective(shell(addresses: ["fe80::1%en0"], port: 2222, userName: "me.too"))
        for (option, value) in [
            "hostname": "fe80::1%en0", "port": "2222", "user": "me.too", "requesttty": "force", "escapechar": "none",
            "identitiesonly": "yes", "identityagent": agent.socketPath, "identityfile": agent.publicKeyPath,
            "forwardagent": "no", "clearallforwardings": "yes", "forwardx11": "no", "permitlocalcommand": "no", "controlmaster": "false",
            "stricthostkeychecking": "true", "hostkeyalias": "peacedesk-0a0a0a0a", "updatehostkeys": "false",
            "userknownhostsfile": "/tmp/known hosts", "globalknownhostsfile": "/dev/null",
            "passwordauthentication": "no", "kbdinteractiveauthentication": "no",
            "serveraliveinterval": "5", "serveralivecountmax": "3", "connecttimeout": "10", "sendenv": "LANG"
        ] { XCTAssertEqual(authorized[option], [value], option) }

        // 还没授权免密时，要能用密码登录。
        let password = try effective(shell(isKeyAuthorized: false))
        XCTAssertEqual(password["passwordauthentication"], ["yes"])
        XCTAssertEqual(password["kbdinteractiveauthentication"], ["yes"])

        // 只运行一条命令的，除了不开终端，别的都一样。
        var once = try effective(shell(addresses: ["fe80::1%en0"], port: 2222, userName: "me.too"), running: "true")
        XCTAssertEqual(once["requesttty"], ["false"])
        once["requesttty"] = authorized["requesttty"]
        XCTAssertEqual(once, authorized)
    }

    /// 这台 Mac 上的钥匙代理和其他环境变量都不能带过去。
    func testEnvironmentHasOnlyWhatIsNeeded() {
        let names = RemoteShell.environment.map { String($0.prefix { $0 != "=" }) }
        XCTAssertEqual(names.sorted(), ["HOME", "LANG", "PATH", "TERM"])
        XCTAssertTrue(RemoteShell.environment.contains("LANG=en_US.UTF-8"))
    }

    // MARK: 对方给的值

    /// 这些值来自网络，会成为 ssh 的参数和对方 shell 里的命令。
    func testValuesThatCouldBecomeOptionsOrCommandsAreRefused() throws {
        let long = String(repeating: "a", count: 300)
        for bad in ["", "-oProxyCommand=id", "-", "a b", "a'b", "a\"b", "a;id", "$(id)", "`id`", "a\\b", "a\nb", "me\n", "a\0b", "a%b", "用户", "me@host", ".a", long] {
            XCTAssertThrowsError(try shell(userName: bad), bad)
        }
        for bad in ["", "-oProxyCommand=id", "a b", "a'b", "a;id", "$(id)", "a/b", "me@host", "ssh://host", "a\nb", "10.0.0.1\n", "主机", "[::1]", "%h", long] {
            XCTAssertThrowsError(try shell(addresses: ["10.0.0.1", bad]), bad)
        }
        XCTAssertThrowsError(try shell(addresses: []))
        for bad in ["", "-1", "a b", "a'b", "a;id", "$(id)", "a.b", "a:b", "a\nb", "1\n", "a!b", String(repeating: "1", count: 33)] {
            XCTAssertThrowsError(try shell(session: bad), bad)
        }
        XCTAssertThrowsError(try shell(port: 0))
        for good in ["me", "_www", "john.doe", "j-d_1", "Me2"] { XCTAssertNoThrow(try shell(userName: good), good) }
        for good in ["10.0.0.1", "::1", "fe80::1%en0", "mac-mini.local", "100.64.0.7"] { XCTAssertNoThrow(try shell(addresses: [good]), good) }
        for good in ["1", "12", "logs_2-a"] { XCTAssertNoThrow(try shell(session: good), good) }
    }

    // MARK: 主机指纹

    func testKnownHostsIsAcceptedByOpenSSH() throws {
        let file = folder.appendingPathComponent("known_hosts")
        try Data(shell().knownHosts.utf8).write(to: file)
        let found = try TerminalCommand.run("/usr/bin/ssh-keygen", ["-F", "peacedesk-0a0a0a0a", "-f", file.path])
        XCTAssertEqual(found.status, 0, found.text)
        XCTAssertTrue(found.text.contains("peacedesk-0a0a0a0a \(Self.hostKey)"), found.text)
    }

    /// 对方给的字符串不原样写进文件：备注、换行、`@cert-authority` 都会改变 ssh 信任谁。
    func testHostKeysAreRebuiltAndUnusableOnesAreSkipped() throws {
        let other = "ecdsa-sha2-nistp256 " + TerminalKey.temporary().publicKeyLine.split(separator: " ")[1]
        XCTAssertEqual(try shell(hostPublicKeys: ["\(Self.hostKey) root@mac", "ssh-dss AAAAB3NzaC1kc3M=", other]).knownHosts,
                       "peacedesk-0a0a0a0a \(Self.hostKey)\npeacedesk-0a0a0a0a \(other)\n")
        for bad in ["", "ssh-ed25519", "ssh-ed25519 !!!", "ssh-dss AAAAB3NzaC1kc3M=", "@cert-authority * \(Self.hostKey)", "* \(Self.hostKey)",
                    "\(Self.hostKey)\n* \(Self.hostKey)", Self.hostKey.replacingOccurrences(of: "ssh-ed25519 ", with: "ssh-rsa "),
                    "ssh-ed25519 " + String(repeating: "A", count: 100_000)] {
            XCTAssertThrowsError(try shell(hostPublicKeys: [bad]), bad.prefix(80).description)
        }
        XCTAssertThrowsError(try shell(hostPublicKeys: []))
        XCTAssertThrowsError(try shell(hostPublicKeys: Array(repeating: Self.hostKey, count: 100)))
    }

    // MARK: 对方执行的命令

    /// 两边找 tmux 的位置不一样的话，取消配对时会漏掉会话。
    func testTheHostLooksForTmuxInTheSamePlaces() {
        XCTAssertEqual(RemoteShell.remoteCommand(group: "g", session: "1"), RemoteShell.remoteCommand(group: "g", session: "1", tmuxPaths: RemoteLogin.tmuxPaths))
    }

    /// 原来在 screen 里跑着的东西，后来装上了 tmux 也要接回那一个。换成一个空的，人会以为内容丢了。
    func testAScreenSessionIsResumedEvenAfterTmuxIsInstalled() throws {
        let behavior = folder.appendingPathComponent("screen and tmux"), group = anyGroup()
        func ran(sessions: String, isAutomatic: Bool) throws -> String {
            let command = RemoteShell.remoteCommand(group: group, session: "1", isAutomatic: isAutomatic, tmuxPaths: ["/nonexistent/tmux", TerminalStandIn.path], screenPath: TerminalStandIn.path)
            try Data("case \"$1\" in -V) echo tmux 3.5a;; -ls) printf \"\\t123.\(sessions)\\t(Detached)\\r\\n\";; -D) echo kicked > \"$BEHAVIOR.kicked\";; *) echo \"$*\";; esac".utf8).write(to: behavior)
            return try TerminalCommand.run("/bin/zsh", ["-c", command], environment: ["BEHAVIOR": behavior.path, "HOME": folder.path]).text
        }
        // 断线后自己连回去的，不挤掉已经坐在那台 Mac 前接着用的人。
        for (isAutomatic, screen, tmux) in [(true, "-U -x", "new-session -A -s 1"), (false, "-U -d -R -S", "new-session -A -D -s 1")] {
            let resumed = try ran(sessions: "\(group)-1.", isAutomatic: isAutomatic)
            XCTAssertTrue(resumed.hasSuffix("\n\(screen) \(group)-1.\n"), resumed)
            XCTAssertEqual(FileManager.default.fileExists(atPath: behavior.path + ".kicked"), !isAutomatic, "人点的照旧")
            let other = try ran(sessions: "\(group)-10.", isAutomatic: isAutomatic)
            XCTAssertTrue(other.contains("-u -L \(group) ") && other.contains(" \(tmux) "), "别的会话不算：\(other)")
        }
    }

    /// 自己连回去时真的会去挂断同名的，名字不能和别的测试一样。
    private func anyGroup() -> String { "peacedesk-\(terminalDevice(Data((0..<32).map { _ in .random(in: 0...255) })))" }

    /// 3.0 以前的 tmux 不认后来才有的写法，坏掉的起不来。那样也要能连上，用系统的 screen。
    func testATmuxThatIsTooOldOrBrokenIsNotUsed() throws {
        let behavior = folder.appendingPathComponent("tmux")
        let command = RemoteShell.remoteCommand(group: "peacedesk-c0c0c0c0", session: "1", tmuxPaths: [TerminalStandIn.path], screenPath: "/usr/bin/true")
        for (version, isUsed) in [("echo tmux 1.8", false), ("echo tmux 2.9a", false), ("exit 134", false), ("echo tmux 3.0", true), ("echo tmux next-3.6", true), ("echo tmux 10.1", true)] {
            try Data("case \"$1\" in -V) \(version);; *) echo used;; esac".utf8).write(to: behavior)
            let result = try TerminalCommand.run("/bin/zsh", ["-c", command], environment: ["BEHAVIOR": behavior.path, "HOME": folder.path])
            XCTAssertEqual(result.text.contains("used"), isUsed, "\(version)：\(result.text)")
            XCTAssertEqual(result.status, 0, version)
        }
    }

    /// 对方的登录 shell 是什么都有可能，命令要能原样传到 /bin/sh。
    func testRemoteCommandSurvivesEveryLoginShell() throws {
        let folder = folder, behavior = folder.appendingPathComponent("behavior"), group = anyGroup()
        try Data("""
            case "$1" in
            -V) echo tmux 3.5a;;
            -ls) printf '\\t123.\(group)-2.\\t(Detached)\\r\\n';;
            -D) ;;
            *) printf '<%s>' "$@" "${TMUX_TMPDIR:-unset}" "${SCREENDIR:-unset}"; [ -z "$SCREENRC" ] || cat "$SCREENRC";;
            esac
            """.utf8).write(to: behavior)
        @Sendable func result(of shell: String, _ command: String) throws -> String {
            // 每个用自己的主目录：没有 tmux 的要往里面写文件。
            let home = folder.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
            return try TerminalCommand.run(shell, ["-c", command], environment: ["TMUX_TMPDIR": "/x", "SCREENDIR": "/y", "attach": "/z", "BEHAVIOR": behavior.path, "HOME": home.path]).text
        }
        // 在 tmux 里新开的，和接回原来的 screen 的。后一种会多说一句中文。
        for (session, isAutomatic, landmarks) in [("1", false, ["<-u><-L><\(group)>", "<new-session><-A><-D><-s><1>", "<unset><unset>"]),
                                                  ("1", true, ["<-u><-L><\(group)>", "<new-session><-A><-s><1>", "<unset><unset>"]),
                                                  ("2", false, ["按 ⌃A 再按 [", "<-U><-d><-R><-S><\(group)-2.><unset><unset>defscrollback 10000\n"]),
                                                  ("2", true, ["按 ⌃A 再按 [", "<-U><-x><\(group)-2.><unset><unset>defscrollback 10000\n"])] {
            let command = RemoteShell.remoteCommand(group: group, session: session, isAutomatic: isAutomatic, tmuxPaths: ["/nonexistent/tmux", TerminalStandIn.path], screenPath: TerminalStandIn.path)
            let expected = try result(of: "/bin/sh", String(command.dropFirst("exec /bin/sh -c '".count).dropLast()))
            for landmark in landmarks { XCTAssertTrue(expected.contains(landmark), "\(landmark) 不在 \(expected) 里") }
            let shells = ["/bin/zsh", "/bin/bash", "/bin/sh", "/bin/tcsh", "/bin/ksh", "/bin/dash"]
            DispatchQueue.concurrentPerform(iterations: shells.count) { index in XCTAssertEqual(try? result(of: shells[index], command), expected, shells[index]) }
        }
    }

    /// 整行放在单引号里。改了那句说明，或者翻译成英文，都不能带上这几样。
    func testRemoteCommandStaysInsideItsQuotes() {
        for isAutomatic in [false, true] {
            let script = RemoteShell.remoteCommand(group: "peacedesk-c0c0c0c0", session: "1", isAutomatic: isAutomatic).dropFirst("exec /bin/sh -c '".count).dropLast()
            XCTAssertFalse(script.contains { "'\\!\n".contains($0) }, String(script))
        }
    }

    /// 命令放在那台 Mac 上的文件，取消配对时由 PeaceDeskHost 收走。两边说的不是一个地方，就留在那里了。
    func testTheHostRemovesWhatTheCommandLeaves() throws {
        let command = RemoteShell.remoteCommand(group: "peacedesk-c0c0c0c0", session: "1", tmuxPaths: [], screenPath: "/usr/bin/true")
        XCTAssertEqual(try TerminalCommand.run("/bin/zsh", ["-c", command], environment: ["HOME": folder.path]).status, 0)
        let files = folder.appending(path: RemoteLogin.terminalFiles)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: files.path)), ["73", "screenrc"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: files.deletingLastPathComponent().path), ["Terminal"])
    }
}

/// 编号的每个字节都是 `byte` 的设备。
func terminalDevice(_ byte: UInt8) -> DeviceID { terminalDevice(Data(repeating: byte, count: 32)) }

func terminalDevice(_ raw: Data) -> DeviceID { try! JSONDecoder().decode(DeviceID.self, from: JSONEncoder().encode(raw)) }

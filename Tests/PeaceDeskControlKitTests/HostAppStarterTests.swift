@testable import PeaceDeskControlKit
@testable import PeaceDeskHostKit
import PeaceDeskLink
import Foundation
import XCTest

/// 从那台 Mac 的 SSH 把 PeaceDeskHost 叫起来。用替身脚本顶替 ssh，真的命令不会运行。
@MainActor final class HostAppStarterTests: XCTestCase {
    private var folder = URL(fileURLWithPath: "/")
    private var agent: SSHAgent!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("peacedesk-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        agent = try SSHAgent(key: .temporary(), in: folder)
    }

    override func tearDown() async throws {
        agent.stop()
        try FileManager.default.removeItem(at: folder)
    }

    /// `ssh` 是替身要做的事。
    private func start(ssh: String, addresses: [String] = ["192.0.2.5"], timeout: Duration = .seconds(20)) async throws {
        try TerminalStandIn.write(ssh, for: agent)
        try await HostAppStarter.start(through: terminalShell(addresses: addresses), agent: agent, sshPath: TerminalStandIn.path, timeout: timeout)
    }

    private func failure(ssh: String, addresses: [String] = ["192.0.2.5"], timeout: Duration = .seconds(20), line: UInt = #line) async -> String? {
        do { try await start(ssh: ssh, addresses: addresses, timeout: timeout) } catch { return error.localizedDescription }
        XCTFail("本应失败", line: line)
        return nil
    }

    private func contents(_ name: String) throws -> String { try String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8) }

    /// 命令是写死的。那边登录用的是哪一种 shell 都不一定，要能原样传到 launchctl。
    func testItRunsOneFixedCommandThroughAnyLoginShell() async throws {
        try await start(ssh: """
            for argument; do printf '%s\\0' "$argument"; done > "$dir/arguments"
            cat "$hosts" > "$dir/hosts"
            """)
        let arguments = try contents("arguments").split(separator: "\0", omittingEmptySubsequences: false).dropLast().map(String.init)
        XCTAssertEqual(arguments.suffix(3).dropLast(), ["--", "192.0.2.5"])
        XCTAssertTrue(arguments.contains("-T") && arguments.contains("PasswordAuthentication=no"), "没有人能输密码")
        XCTAssertEqual(try contents("hosts"), try terminalShell().knownHosts, "只登录核对过的那台")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: agent.folder.path).sorted(), ["agent", "key.pub"], "用完的文件不留下")

        // 让 PATH 里先找到假的 launchctl。
        try FileManager.default.createSymbolicLink(atPath: folder.appendingPathComponent("launchctl").path, withDestinationPath: TerminalStandIn.path)
        let behavior = folder.appendingPathComponent("launchctl-behavior"), command = try XCTUnwrap(arguments.last)
        try Data("echo \"$*\"".utf8).write(to: behavior)
        for shell in ["/bin/zsh", "/bin/bash", "/bin/sh", "/bin/tcsh", "/bin/ksh"] {
            let result = try TerminalCommand.run(shell, ["-c", command], environment: ["PATH": "\(folder.path):/usr/bin:/bin", "HOME": folder.path, "BEHAVIOR": behavior.path])
            XCTAssertEqual(result.text, "kickstart -k gui/\(getuid())/\(HostLaunchAgent.label)\n", shell)
        }
    }

    /// 钥匙只借给自己启动的 ssh，这一个也要登记过才能用。
    func testTheKeyIsAvailableToThisSSH() async throws {
        try await start(ssh: "export SSH_AUTH_SOCK='\(agent.socketPath)'; exec /usr/bin/ssh-add -L > \"$dir/keys\"")
        XCTAssertTrue(try contents("keys").hasPrefix("ecdsa-sha2-nistp256 "))
    }

    /// 眼前的 Wi-Fi 里，家里那个地址可能没有机器，也可能是别人的。
    func testItTriesTheNextAddress() async throws {
        for problem in ["ssh: connect to host 192.0.2.5 port 22: Operation timed out", "Host key verification failed."] {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent("tried"))
            try await start(ssh: """
                while [ "$1" != -- ]; do shift; done
                echo "$2" >> "$dir/tried"
                [ "$2" = 192.0.2.6 ] && exit 0
                echo '\(problem)' > "$log"; exit 255
                """, addresses: ["192.0.2.5", "192.0.2.6"])
            XCTAssertEqual(try contents("tried"), "192.0.2.5\n192.0.2.6\n", problem)
        }
    }

    func testEachFailureSaysWhatWentWrong() async {
        let prefix = "没能把 PeaceDeskHost 叫起来："
        for (log, reason) in [("ssh: connect to host 192.0.2.5 port 22: Connection refused", "那台 Mac 没有打开「远程登录」"),
                              ("me@192.0.2.5: Permission denied (publickey).", "登录被拒绝"),
                              ("sign_and_send_pubkey: signing failed for ECDSA\nme@192.0.2.5: Permission denied (publickey).", "没有确认是你本人"),
                              ("Host key verification failed.", "找到的多半不是那台 Mac，没有登录")] {
            let said = await failure(ssh: "printf '%s\\n' '\(log)' > \"$log\"; exit 255")
            XCTAssertEqual(said, prefix + reason, log)
        }
        // launchctl 说找不到：没有人登录着，或者从来没让它登录后自动运行。
        let notLoaded = await failure(ssh: "exit 113")
        XCTAssertEqual(notLoaded, prefix + "那台 Mac 可能停在登录窗口，或者没有让它登录后自动运行")
        let missing = await failure(ssh: "echo tried >> \"$dir/tried\"; exit 113", addresses: ["192.0.2.5", "192.0.2.6"])
        XCTAssertNotNil(missing)
        XCTAssertEqual(try? contents("tried"), "tried\n", "已经登录进去了，换个地址还是它")
    }

    /// 一直不结束的 ssh 要收掉，不能让人一直看着「正在把 PeaceDeskHost 叫起来」。
    func testAnSSHThatNeverEndsIsGivenUp() async throws {
        let said = await failure(ssh: "echo $$ > \"$dir/pid\"; exec sleep 60", timeout: .milliseconds(1_500))
        XCTAssertEqual(said, "没能把 PeaceDeskHost 叫起来：那台 Mac 没有回音")
        let pid = try XCTUnwrap(pid_t(try contents("pid").trimmingCharacters(in: .whitespacesAndNewlines)))
        await expect("进程也结束了") { kill(pid, 0) != 0 }
    }

    func testQuittingTheAppEndsIt() async throws {
        let starting = Task { try await start(ssh: "echo $$ > \"$dir/pid\"; exec sleep 60") }
        await expect("ssh 起来了") { (try? contents("pid"))?.hasSuffix("\n") == true }
        starting.cancel()
        let result = await starting.result
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
        let pid = try XCTUnwrap(pid_t(try contents("pid").trimmingCharacters(in: .whitespacesAndNewlines)))
        await expect("进程也结束了") { kill(pid, 0) != 0 }
    }
}

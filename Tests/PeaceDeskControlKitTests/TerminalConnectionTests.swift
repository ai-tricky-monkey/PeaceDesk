import CryptoKit
@testable import PeaceDeskHostKit
import PeaceDeskLink
import Synchronization
import XCTest
@testable import PeaceDeskControlKit

/// 用替身脚本顶替 ssh，看启动、断线、重连和结束。
@MainActor
final class TerminalConnectionTests: XCTestCase {
    private var folder = URL(fileURLWithPath: "/")
    private var agent: SSHAgent!

    override func setUp() async throws {
        // tmux 的套接字放在这里面，整条路径最多 103 个字符，所以名字要短。
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("tmux-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        agent = try SSHAgent(key: .temporary(), in: folder)
    }

    override func tearDown() async throws {
        agent.stop()
        try FileManager.default.removeItem(at: folder)
    }

    // MARK: 启动

    func testSSHGetsOnlyTheFixedArgumentsAndEnvironment() async throws {
        let shell = try terminalShell()
        let connection = try connect(shell: { shell }, ssh: """
            for argument; do printf '%s\\0' "$argument"; done > "$dir/arguments"
            env > "$dir/environment"
            cat "$hosts" > "$dir/hosts"
            stty size
            exec sleep 60
            """)
        try await wait { connection.text.contains("30 100") }
        XCTAssertEqual(connection.statuses, [.connecting, .connected])
        let arguments = try contents("arguments").split(separator: "\0", omittingEmptySubsequences: false).dropLast().map(String.init)
        let log = URL(fileURLWithPath: try XCTUnwrap(arguments.first { $0.hasSuffix(".log") }))
        XCTAssertEqual(arguments, shell.arguments(agent: agent, files: SSHFiles(knownHosts: log.deletingPathExtension().appendingPathExtension("hosts"), log: log)))
        XCTAssertEqual(try contents("hosts"), shell.knownHosts)
        // 后三个是替身脚本的 shell 自己加的。
        let environment = try contents("environment").split(separator: "\n").map(String.init).filter { !$0.hasPrefix("PWD=") && !$0.hasPrefix("SHLVL=") && !$0.hasPrefix("_=") }
        XCTAssertEqual(environment.sorted(), RemoteShell.environment.sorted())
    }

    func testTypingAndResizingReachTheRemoteEnd() async throws {
        let connection = try connect(ssh: """
            read line; echo "<$line>"
            trap 'stty size; exit 0' WINCH
            echo ready
            while :; do sleep 0.05; done
            """)
        connection.value.send(Array("你好\n".utf8)[...])
        try await wait { connection.text.contains("<你好>") && connection.text.contains("ready") }
        connection.value.resize(columns: 132, rows: 40)
        try await wait { connection.text.contains("40 132") }
    }

    // MARK: 断线

    func testLostConnectionIsRetriedWithGrowingDelays() async throws {
        let connection = try connect(ssh: "echo 'ssh: connect to host 10.0.0.1 port 22: Connection refused' > \"$log\"; exit 255")
        let reason = "那台 Mac 没有打开「远程登录」（ssh: connect to host 10.0.0.1 port 22: Connection refused）"
        try await wait { connection.statuses.filter { $0 == .connecting }.count == 4 }
        XCTAssertEqual(connection.statuses.prefix(11), [
            .connecting, .waiting(reason: reason, seconds: 1),
            .connecting, .waiting(reason: reason, seconds: 2), .waiting(reason: reason, seconds: 1),
            .connecting, .waiting(reason: reason, seconds: 4), .waiting(reason: reason, seconds: 3), .waiting(reason: reason, seconds: 2), .waiting(reason: reason, seconds: 1),
            .connecting
        ])
    }

    /// 断线期间保留最后的画面；新画面到来时先复位，否则会叠在旧画面和旧的终端模式上。
    func testScreenIsResetWhenTheNewConnectionStartsTalking() async throws {
        let connection = try connect(ssh: "echo x >> \"$dir/runs\"; [ $(wc -l < \"$dir/runs\") -gt 1 ] || { printf first; exit 255; }; printf second; exec sleep 60")
        try await wait { connection.text.contains("second") }
        XCTAssertEqual(connection.text, "\(TerminalScrollback.freshScreen)first\(TerminalScrollback.freshScreen)second")
    }

    func testRetryingNowSkipsTheRestOfTheWait() async throws {
        let connection = try connect(ssh: "echo x >> \"$dir/runs\"; [ $(wc -l < \"$dir/runs\") -gt 1 ] || exit 255; echo back; exec sleep 60", second: .seconds(60))
        try await wait { if case .waiting = connection.value.status { true } else { false } }
        connection.value.connect()
        try await wait { connection.value.status == .connected }
        // 已经连着时再点一次，不能多开一个。
        connection.value.connect()
        XCTAssertEqual(connection.value.status, .connected)
        XCTAssertEqual(try contents("runs"), "x\nx\n")
    }

    /// 断了线自己连回去时，那边可能已经有人坐下来接着用了，要和人点的分得开。
    func testOnlyComingBackByItselfIsAutomatic() async throws {
        let shell = try terminalShell(), files = SSHFiles(in: folder)
        let connection = try connect(shell: { shell }, ssh: """
            for argument; do :; done
            echo "$argument" >> "$dir/commands"
            [ $(wc -l < "$dir/commands") = 1 ] && exit 255
            exit 1
            """)
        try await wait { if case .stopped = connection.value.status { true } else { false } }
        connection.value.connect()
        try await wait { (try? contents("commands"))?.filter(\.isNewline).count == 3 }
        let clicked = try XCTUnwrap(shell.arguments(agent: agent, files: files).last), automatic = try XCTUnwrap(shell.arguments(agent: agent, files: files, isAutomatic: true).last)
        XCTAssertNotEqual(clicked, automatic)
        XCTAssertEqual(try contents("commands").split(separator: "\n").map(String.init), [clicked, automatic, clicked])
    }

    /// 眼前的 Wi-Fi 和家里是同一个网段时，家里的地址会排在前面，却连不上。换到通的那个以后，断了再连还是它。
    func testAnAddressThatDoesNotAnswerGivesWayToTheNext() async throws {
        let connection = try connect(shell: { try terminalShell(addresses: ["192.0.2.5", "192.0.2.6"]) }, ssh: """
            while [ "$1" != -- ]; do shift; done
            echo "$2" >> "$dir/tried"
            [ $(wc -l < "$dir/tried") -gt 3 ] && exec sleep 60
            [ "$2" = 192.0.2.6 ] && { echo hello; exit 255; }
            echo 'ssh: connect to host 192.0.2.5 port 22: Operation timed out' > "$log"; exit 255
            """)
        try await wait { (try? contents("tried"))?.filter(\.isNewline).count == 4 }
        XCTAssertEqual(try contents("tried"), "192.0.2.5\n192.0.2.6\n192.0.2.6\n192.0.2.6\n")
        XCTAssertTrue(connection.text.contains("hello"))
    }

    /// 家里的地址在眼前的 Wi-Fi 里是别人的机器，它也开着 SSH。以前就停在这里，点「重新连接」连的还是它。
    func testAnotherMachineAtAnAddressGivesWayToTheNext() async throws {
        let connection = try connect(shell: { try terminalShell(addresses: ["192.0.2.5", "192.0.2.6"]) }, ssh: """
            while [ "$1" != -- ]; do shift; done
            echo "$2" >> "$dir/tried"
            [ "$2" = 192.0.2.6 ] && { echo hello; exec sleep 60; }
            echo 'Host key verification failed.' > "$log"; exit 255
            """)
        try await wait { connection.value.status == .connected }
        XCTAssertEqual(try contents("tried"), "192.0.2.5\n192.0.2.6\n")
    }

    /// 每个地址上都不是那台 Mac，就停下来让人看。再点一次，还是每个都试一遍。
    func testStopsOnceEveryAddressIsAnotherMachine() async throws {
        let connection = try connect(shell: { try terminalShell(addresses: ["192.0.2.5", "192.0.2.6"]) }, ssh: """
            while [ "$1" != -- ]; do shift; done
            echo "$2" >> "$dir/tried"
            echo 'Host key verification failed.' > "$log"; exit 255
            """)
        let stopped = TerminalConnection.Status.stopped(reason: "找到的多半不是那台 Mac，没有登录（Host key verification failed.）")
        try await wait { connection.value.status == stopped }
        XCTAssertEqual(try contents("tried"), "192.0.2.5\n192.0.2.6\n")
        connection.value.connect()
        try await wait { connection.value.status == stopped }
        XCTAssertEqual(try contents("tried"), "192.0.2.5\n192.0.2.6\n192.0.2.5\n192.0.2.6\n")
    }

    /// 地址还没拿到之类的问题也要显示出来，过一会儿再试。
    func testProblemsBeforeStartingAreShownAndRetried() async throws {
        let calls = Mutex(0)
        let connection = try connect(shell: {
            if calls.withLock({ $0 += 1; return $0 }) == 1 { throw LinkError.timedOut }
            return try terminalShell()
        }, ssh: "echo hello; exec sleep 60")
        try await wait { connection.value.status == .connected }
        XCTAssertEqual(connection.statuses, [.connecting, .waiting(reason: "连接超时", seconds: 1), .connecting, .connected])
    }

    func testMissingSSHIsReported() async throws {
        let connection = try connect(ssh: "", sshPath: "/nonexistent/ssh")
        try await wait { connection.value.status == .stopped(reason: "终端已结束（退出码 127）") }
    }

    // MARK: 不该重连的

    func testNormalEndIsNotRetried() async throws {
        let connection = try connect(ssh: "echo bye; exit 0")
        try await wait { connection.value.status == .stopped(reason: "终端已结束") }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(connection.statuses, [.connecting, .connected, .stopped(reason: "终端已结束")])
    }

    func testReasonsAreExplained() {
        func outcome(_ code: Int32?, _ log: String) -> TerminalConnection.Outcome { TerminalConnection.outcome(exitCode: code, log: log) }
        // 再试也一样，还会反复弹指纹框，要人来处理。
        XCTAssertEqual(outcome(255, "sign_and_send_pubkey: signing failed\nme@10.0.0.1: Permission denied (publickey).\n"),
                       .init(reason: "登录被拒绝", detail: "me@10.0.0.1: Permission denied (publickey).", retries: false))
        XCTAssertEqual(outcome(255, "@@@ WARNING @@@\nHost key verification failed.\n"),
                       .init(reason: "找到的多半不是那台 Mac，没有登录", detail: "Host key verification failed.", retries: false, isAnotherMachine: true))
        XCTAssertFalse(outcome(255, "Host key verification failed.").reason.contains("指纹"), "开终端本来就要按指纹，人会以为是自己的指纹没认出来")
        // 输错过一次密码，后来因为断网掉线，仍然要重连。
        XCTAssertTrue(outcome(255, "Permission denied, please try again.\nTimeout, server 10.0.0.1 not responding.\n").retries)
        XCTAssertEqual(outcome(255, "").reason, "连接已断开")
        XCTAssertEqual(outcome(nil, ""), .init(reason: "连接已断开", retries: true), "ssh 被别的程序结束")
        XCTAssertEqual(outcome(1, "Connection refused"), .init(reason: "终端已结束（退出码 1）", retries: false))
        // 日志里有对方发来的文字。
        let hostile = outcome(255, "Received disconnect: \u{1b}]0;x\u{7}\u{202E}\(String(repeating: "长", count: 5_000))\r\n").text
        XCTAssertLessThan(hostile.count, 220)
        XCTAssertFalse(hostile.unicodeScalars.contains { $0.properties.generalCategory == .control || $0.properties.generalCategory == .format })
    }

    /// 没等到用户按指纹，服务器就断开了。自动重连只会一遍遍弹框，每次还留下一条等着的线程。
    func testUnansweredFingerprintPromptIsNotRepeated() async throws {
        let asked = Atomic(false), answer = DispatchSemaphore(value: 0)
        let key = TerminalKey(publicKey: P256.Signing.PrivateKey().publicKey) { asked.store(true, ordering: .relaxed); answer.wait(); throw CancellationError() }
        defer { answer.signal() }
        agent.stop()
        agent = try SSHAgent(key: key, in: folder)
        var body = SSHWriter(), request = SSHWriter()
        body.byte(13)
        body.string(key.publicKeyBlob)
        body.string(Data([1]))
        body.number(0)
        request.string(body.data)
        try request.data.write(to: folder.appendingPathComponent("request"))
        let connection = try connect(ssh: "echo $$; exec nc -U '\(agent.socketPath)' < \"$dir/request\"")
        try await wait { asked.load(ordering: .relaxed) && connection.pid != nil }
        kill(try XCTUnwrap(connection.pid), SIGKILL)
        try await wait { connection.value.status == .stopped(reason: "没有等到你确认身份") }
    }

    // MARK: 关闭

    func testStoppingEndsSSHAndRemovesItsFiles() async throws {
        // 不理会 SIGTERM 的也要能结束掉。
        let connection = try connect(ssh: "trap '' TERM HUP; echo $$; while :; do sleep 0.05; done")
        try await wait { connection.pid != nil }
        let pid = try XCTUnwrap(connection.pid)
        connection.value.stop()
        try await wait { kill(pid, 0) != 0 }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: agent.folder.path).sorted(), ["agent", "key.pub"])
        XCTAssertEqual(connection.statuses, [.connecting, .connected])
    }

    func testStoppingCancelsThePendingRetry() async throws {
        let connection = try connect(ssh: "echo x >> \"$dir/runs\"; exit 255", second: .milliseconds(50))
        try await wait { if case .waiting = connection.value.status { true } else { false } }
        connection.value.stop()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(try contents("runs"), "x\n")
    }

    // MARK: 真实的 tmux 和 screen

    /// 断线再接回来，还是原来那个 shell；被控端取消配对时能一次结束。
    func testTmuxSessionSurvivesADropAndIsEndedByTheHost() async throws {
        try XCTSkipUnless(RemoteLogin.tmuxPaths.contains(where: FileManager.default.isExecutableFile), "这台 Mac 没装 tmux")
        try await checkSessionSurvivesADrop(tmuxPaths: RemoteLogin.tmuxPaths)
    }

    func testScreenSessionSurvivesADropAndIsEndedByTheHost() async throws { try await checkSessionSurvivesADrop(tmuxPaths: []) }

    private func checkSessionSurvivesADrop(tmuxPaths: [String]) async throws {
        let controller = terminalDevice(Data((0..<32).map { _ in .random(in: 0...255) })), host = RemoteLogin()
        addTeardownBlock {
            try? await host.endSessions(of: controller)
            try? FileManager.default.removeItem(atPath: "/private/tmp/tmux-\(getuid())/peacedesk-\(controller)")
        }
        let command = RemoteShell.remoteCommand(group: "peacedesk-\(controller)", session: "1", tmuxPaths: tmuxPaths)
        try Data(command.utf8).write(to: folder.appendingPathComponent("command"))
        // 单独的 HOME，不读用户的 shell 和 tmux 配置。系统的 screen 总是用真的主目录，所以历史另外说一声不存，免得记进这台 Mac 的人自己的历史里。
        let connection = try connect(ssh: "echo $$ > \"$dir/pid\"; HISTFILE=/dev/null HOME=$dir SHELL=/bin/sh exec /bin/zsh -fc \"$(cat \"$dir/command\")\"")
        try await wait { connection.value.status == .connected }
        connection.value.send(Array("KEPT=yes; echo ready-$((40 + 2))\r".utf8)[...])
        try await wait { connection.text.contains("ready-42") }
        kill(try XCTUnwrap(pid_t(contents("pid").trimmingCharacters(in: .whitespacesAndNewlines))), SIGKILL)
        try await wait { connection.statuses.filter { $0 == .connected }.count == 2 }
        connection.value.send(Array("echo again-$KEPT\r".utf8)[...])
        try await wait { connection.text.contains("again-yes") }
        try await host.endSessions(of: controller)
        try await wait { if case .stopped = connection.value.status { true } else { false } }
    }

    /// 系统的 screen 开场说一句「New screen...」的话，要等它收起来才显示里面的东西，每次都白等 5 秒。
    func testANewScreenSessionShowsItsPromptRightAway() async throws {
        let device = terminalDevice(Data((0..<32).map { _ in .random(in: 0...255) })), (_, screen) = try isolated(tmux: nil, for: device)
        try Data(RemoteShell.remoteCommand(group: "peacedesk-\(device)", session: "2", tmuxPaths: [], screenPath: screen).utf8).write(to: folder.appending(path: "command"))
        let connection = try connect(ssh: "HISTFILE=/dev/null HOME=$dir SHELL=/bin/sh exec /bin/zsh -fc \"$(cat \"$dir/command\")\"")
        try await wait { connection.text.contains("$ ") }
        XCTAssertFalse(connection.text.contains("New screen"), connection.text)
    }

    // MARK: 回到那台跟前接着用

    func testATmuxTerminalContinuesOnTheHost() async throws {
        guard let tmux = RemoteLogin.tmuxPaths.first(where: FileManager.default.isExecutableFile) else { throw XCTSkip("这台 Mac 没装 tmux") }
        try await checkTheHostPicksUpTheTerminal(tmux: tmux)
    }

    func testAScreenTerminalContinuesOnTheHost() async throws { try await checkTheHostPicksUpTheTerminal(tmux: nil) }

    /// 名字对得上，接上就是原来那一屏，那边也不会被挤掉。「终端」不打开，直接运行要交给它的那个文件。
    private func checkTheHostPicksUpTheTerminal(tmux: String?) async throws {
        let device = terminalDevice(Data((0..<32).map { _ in .random(in: 0...255) })), (tmuxPaths, screen) = try isolated(tmux: tmux, for: device)
        try Data(RemoteShell.remoteCommand(group: "peacedesk-\(device)", session: "2", tmuxPaths: tmuxPaths, screenPath: screen).utf8).write(to: folder.appending(path: "command"))
        let away = try connect(ssh: "HISTFILE=/dev/null HOME=$dir SHELL=/bin/sh exec /bin/zsh -fc \"$(cat \"$dir/command\")\"")
        try await wait { away.value.status == .connected }
        away.value.send(Array("KEPT=yes; echo ready-$((40 + 2))\r".utf8)[...])
        try await wait { away.text.contains("ready-42") }

        let terminals = RunningTerminals(tmuxPaths: tmuxPaths, screenPath: screen, open: { _ in }, retryInterval: .milliseconds(1)), found = await terminals.opened(by: [terminalDevice(0x0B), device])
        XCTAssertEqual(found.map(\.device), [device])
        XCTAssertEqual(found.map(\.number), [2])
        XCTAssertLessThan(try abs(XCTUnwrap(found.first?.lastUsedAt).timeIntervalSinceNow), 60, "刚在里面按过键")
        // 那边往上滑过，看了一半人就走了。在这边接上要看见现在的样子，不然敲的字到不了 shell。
        for tmux in tmuxPaths {
            away.value.send(Array(TerminalScrollback.TmuxKey.back.bytes.utf8)[...])
            try await wait(untilLookingBack: true, in: tmux, of: device)
        }
        try await terminals.continueHere(XCTUnwrap(found.first), in: folder)
        for tmux in tmuxPaths { try await wait(untilLookingBack: false, in: tmux, of: device) }
        let here = try connect(ssh: "HOME=$dir SHELL=/bin/sh exec /bin/sh \"$dir/terminal.command\"")
        try await wait { here.text.contains("ready-42") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appending(path: "terminal.command").path), "用过就没了")
        here.value.send(Array("echo again-$KEPT\r".utf8)[...])
        try await wait { here.text.contains("again-yes") && away.text.contains("again-yes") }
        XCTAssertEqual(away.statuses.filter { $0 == .connected }.count, 1, "那边一直连着")
        here.value.send(Array("exit\r".utf8)[...])
        for side in [here, away] { try await wait { if case .stopped = side.value.status { true } else { false } } }
    }

    func testComingBackToTmuxKicksNobodyOut() async throws {
        guard let tmux = RemoteLogin.tmuxPaths.first(where: FileManager.default.isExecutableFile) else { throw XCTSkip("这台 Mac 没装 tmux") }
        try await checkComingBackKicksNobodyOut(tmux: tmux)
    }

    func testComingBackToScreenKicksNobodyOut() async throws { try await checkComingBackKicksNobodyOut(tmux: nil) }

    /// 人回到那台跟前接着用，留在别处的那台断了线，自己连回去：他还在用，那边也接得上。
    ///
    /// 断线以前的那一个还接在会话里，再也没有人读它的输出。系统的 screen 会让所有人都等它，一起卡住。
    private func checkComingBackKicksNobodyOut(tmux: String?) async throws {
        let device = terminalDevice(Data((0..<32).map { _ in .random(in: 0...255) })), (tmuxPaths, screen) = try isolated(tmux: tmux, for: device)
        // 断了线的都不再重试，由这里另开一个来顶替它。都不用 exec：被挤掉时，screen 会把它的上一级也挂断，那就是测试自己了。
        func connect(isAutomatic: Bool) throws -> Observed {
            let command = RemoteShell.remoteCommand(group: "peacedesk-\(device)", session: "2", isAutomatic: isAutomatic, tmuxPaths: tmuxPaths, screenPath: screen)
            try Data(command.utf8).write(to: folder.appending(path: "command"))
            return try self.connect(ssh: "HISTFILE=/dev/null HOME=$dir SHELL=/bin/sh /bin/zsh -fc \"$(cat \"$dir/command\")\"", second: .seconds(60))
        }
        var lost = try connect(isAutomatic: false), everyone = [lost]
        defer { for one in everyone { one.output.isRead.store(true, ordering: .relaxed) } }
        try await wait { lost.value.status == .connected }
        lost.value.send(Array("KEPT=yes; echo ready-$((40 + 2))\r".utf8)[...])
        try await wait { lost.text.contains("ready-42") }

        let terminals = RunningTerminals(tmuxPaths: tmuxPaths, screenPath: screen, open: { _ in }, retryInterval: .milliseconds(1)), found = await terminals.opened(by: [device])
        try await terminals.continueHere(XCTUnwrap(found.first), in: folder)
        let here = try self.connect(ssh: "HOME=$dir SHELL=/bin/sh /bin/sh \"$dir/terminal.command\"")
        try await wait { here.text.contains("ready-42") }

        // 第二次断的，是自己连回来的那一个。
        for round in 1...2 {
            lost.output.isRead.store(false, ordering: .relaxed)
            // 他正往上翻着看，那边连回来，不能把他拽回最下面。
            for tmux in tmuxPaths {
                here.value.send(Array("\u{2}[".utf8)[...])
                try await wait(untilLookingBack: true, in: tmux, of: device)
            }
            let back = try connect(isAutomatic: true)
            everyone.append(back)
            try await wait { back.value.status == .connected }
            for tmux in tmuxPaths {
                try await wait(untilLookingBack: true, in: tmux, of: device)
                here.value.send(Array("q".utf8)[...])
                try await wait(untilLookingBack: false, in: tmux, of: device)
            }
            back.value.send(Array("seq 1 20000; echo again-$KEPT-\(round)\r".utf8)[...])
            try await wait { back.text.contains("again-yes-\(round)") && here.text.contains("again-yes-\(round)") }
            here.value.send(Array("echo typed-$KEPT-\(round)\r".utf8)[...])
            try await wait { back.text.contains("typed-yes-\(round)") && here.text.contains("typed-yes-\(round)") }
            XCTAssertEqual(here.statuses, [.connecting, .connected], "坐在那台跟前的人一直在用")
            lost = back
        }
        here.value.send(Array("exit\r".utf8)[...])
        try await wait { if case .stopped = here.value.status { true } else { false } }
    }

    /// 画面停在前面的输出上，还是跟着最新的走。
    private func wait(untilLookingBack expected: Bool, in tmux: String, of device: DeviceID) async throws {
        let deadline = ContinuousClock.now + .seconds(10), question = ["-L", "peacedesk-\(device)", "display-message", "-p", "-t", "=2:", "#{pane_in_mode}"]
        while try await RemoteLogin.runCommand(tmux, question).output.hasPrefix("1") != expected {
            guard .now < deadline else { return XCTFail("等不到") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// tmux 和 screen 都套了一层，只用临时目录里的，碰不到这台 Mac 上别的会话。
    private func isolated(tmux: String?, for device: DeviceID) throws -> (tmuxPaths: [String], screen: String) {
        let sockets = folder.appending(path: "s").path
        try FileManager.default.createDirectory(atPath: sockets, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        func wrap(_ name: String, _ command: String) -> String {
            let file = folder.appending(path: name).path
            FileManager.default.createFile(atPath: file, contents: Data("#!/bin/sh\n\(command) \"$@\"\n".utf8), attributes: [.posixPermissions: 0o700])
            return file
        }
        let screen = wrap("screen", "SCREENDIR=\(sockets) exec /usr/bin/screen"), tmuxPaths = tmux.map { [wrap("tmux", "TMUX_TMPDIR=\(sockets) exec \($0) -f /dev/null")] } ?? []
        addTeardownBlock {
            // 半路出错时也要收掉，正常的话这时已经没有了。
            for tmux in tmuxPaths { _ = try? await RemoteLogin.runCommand(tmux, ["-L", "peacedesk-\(device)", "kill-server"]) }
            _ = try? await RemoteLogin.runCommand(screen, ["-S", "peacedesk-\(device)-2.", "-X", "quit"])
        }
        return (tmuxPaths, screen)
    }

    // MARK: 工具

    /// 连同收到的输出和经过的状态。
    @MainActor
    private final class Observed {
        let value: TerminalConnection
        let output: Output
        private(set) var statuses: [TerminalConnection.Status] = []
        var text: String { output.bytes.withLock { String(decoding: $0, as: UTF8.self) } }
        /// 替身用 `echo $$` 打印的进程号。
        var pid: pid_t? { text.dropFirst(TerminalScrollback.freshScreen.count).wholeMatch(of: /(\d+)\s+/).flatMap { pid_t($0.1) } }

        init(_ value: TerminalConnection, _ output: Output) {
            self.value = value
            self.output = output
            value.onStatus = { [weak self] in self?.statuses.append($0) }
        }
    }

    private final class Output: Sendable {
        let bytes = Mutex<[UInt8]>([])
        /// 断线以后，留在那边的那一个就没有人读了。
        let isRead = Atomic(true)
    }

    /// `ssh` 是替身要做的事。
    private func connect(shell: @escaping () throws -> RemoteShell = { try terminalShell() }, ssh: String, sshPath: String = TerminalStandIn.path,
                         second: Duration = .milliseconds(5)) throws -> Observed {
        try TerminalStandIn.write(ssh, for: agent)
        let output = Output()
        let connection = TerminalConnection(agent: agent, sshPath: sshPath, second: second, makeShell: shell) { bytes in
            while !output.isRead.load(ordering: .relaxed) { usleep(1_000) }
            output.bytes.withLock { $0 += bytes }
        }
        connection.resize(columns: 100, rows: 30)
        let observed = Observed(connection, output)
        addTeardownBlock { @MainActor in connection.stop() }
        connection.connect()
        return observed
    }

    private func contents(_ name: String) throws -> String { try String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8) }

    private func wait(_ condition: () throws -> Bool, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while try !condition() {
            guard .now < deadline else { return XCTFail("等不到", line: line) }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

/// 顶替 ssh 和 tmux 的脚本。全部测试共用一个文件，具体做什么从别处读：新的可执行文件第一次运行要过一遍系统检查，每个慢半秒到几秒。
enum TerminalStandIn {
    static let path: String = {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("peacedesk-ssh-\(UUID().uuidString)").path
        let script = "#!/bin/sh\nlog=$5 hosts=${5%.log}.hosts dir=${5%/*/*}\n. \"${BEHAVIOR:-$dir/behavior}\"\n"
        FileManager.default.createFile(atPath: path, contents: Data(script.utf8), attributes: [.posixPermissions: 0o755])
        atexit { unlink(TerminalStandIn.path) }
        return path
    }()

    /// 顶替 ssh 时要做的事，里面可以用 `$dir`（代理的上一级目录）、`$log`、`$hosts`。
    static func write(_ behavior: String, for agent: SSHAgent) throws {
        try Data(behavior.utf8).write(to: agent.folder.deletingLastPathComponent().appendingPathComponent("behavior"))
    }
}

/// 一个能用的 `RemoteShell`，地址只有替身会看到。
func terminalShell(controller: DeviceID = terminalDevice(0xC0), addresses: [String] = ["127.0.0.1"]) throws -> RemoteShell {
    try RemoteShell(host: terminalDevice(0x0A), addresses: addresses, userName: "me",
                    hostPublicKeys: ["ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8g"],
                    controller: controller, session: "1", isKeyAuthorized: true)
}

import AppKit
import XCTest
@testable import PeaceDeskControlKit
@testable import PeaceDeskHostKit

/// 在终端里往上滑。跑的是真的 tmux 和系统的 screen，套接字和主目录都在临时目录里，碰不到这台 Mac 上别的会话。窗口全程不上屏。
@MainActor
final class TerminalScrollbackTests: XCTestCase {
    /// 自己连回去时会挂断这台 Mac 上所有同名的，名字固定的话，同时跑着的另一份测试会停在「New screen...」。
    private static let group = "peacedesk-\(terminalDevice(Data((0..<32).map { _ in .random(in: 0...255) })))"
    private var folder = URL(fileURLWithPath: "/")
    private var agent: SSHAgent!
    private var pasteboard: NSPasteboard!
    private var terminal: TerminalWindowController!
    /// 发给那台 Mac 的全部字节。
    private var sent = ""
    private var commands = 0
    private var tmuxPaths: [String] = []
    private var screenPath = ""

    override func setUp() async throws {
        TerminalFont.shared = .inMemory(TerminalFont.Memory())
        // tmux 的套接字放在这里面，整条路径最多 103 个字符，所以名字要短。
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("tmux-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        agent = try SSHAgent(key: .temporary(), in: folder)
        pasteboard = NSPasteboard(name: .init("peacedesk-test-\(UUID().uuidString)"))
        sent = ""
    }

    override func tearDown() async throws {
        terminal?.close()
        terminal = nil
        TerminalFont.shared = TerminalFont()
        agent.stop()
        pasteboard.releaseGlobally()
        try FileManager.default.removeItem(at: folder)
    }

    // MARK: 往上滑

    func testSwipingUpInTmuxReachesTheFirstLine() async throws {
        try await openTmux()
        try await checkTheFirstLineIsReachable()
    }

    func testSwipingUpInScreenReachesTheFirstLine() async throws {
        try await openScreen()
        try await checkTheFirstLineIsReachable()
        // 断开的时候那边什么都没出，接回来整屏重画，不能多出一遍，也不能少。
        XCTAssertEqual(numbers(in: kept), Array(1...1000))
    }

    private func checkTheFirstLineIsReachable() async throws {
        try await run("seq 1000")
        try await swipeUp { numbers(in: shown).contains(1) }
        // 翻着的时候打字，直接回到最下面，字也要到得了 shell。
        try await run("echo typed")
        // 断了线自己连回去的，和人点的，两种接法不一样。后两次断的时候正翻着。
        for isAutomatic in [true, false, true] {
            try await dropAndReconnect(isAutomatic: isAutomatic)
            try await run("echo again")
            try await swipeUp { numbers(in: shown).contains(1) }
        }
        // 提示符下发一个 ↑ 过去，换出来的是旧命令，顺手一个回车就执行了。
        for arrow in ["\u{1b}[A", "\u{1b}OA", "\u{1b}[B", "\u{1b}OB"] { XCTAssertFalse(sent.contains(arrow), arrow.debugDescription) }
    }

    /// 断开期间出的，tmux 都替我们记着。
    func testWhatCameOutWhileAwayIsStillThereInTmux() async throws {
        try await openTmux()
        try await produceLinesWhileAway()
        for line in [2_500, 1_500, 500, 1] { try await swipeUp { numbers(in: shown).contains(line) } }
    }

    /// 用系统的 screen 时，断开期间出的不在这边。缺在哪里、去哪里看，要说一声，不然会以为那边就出了这么多。
    func testTheGapIsPointedOutInScreen() async throws {
        try await openScreen()
        try await produceLinesWhileAway()
        try await wait { kept.contains { $0.contains("⌃A") } }
        let kept = kept, notes = kept.indices.filter { kept[$0].contains("⌃A") }
        XCTAssertEqual(notes.count, 1)
        let before = numbers(in: Array(kept[..<notes[0]])), after = numbers(in: Array(kept[notes[0]...]))
        XCTAssertEqual(before, Array(1...(before.last ?? 1)))
        XCTAssertLessThan(try XCTUnwrap(before.last), try XCTUnwrap(after.first))
        XCTAssertEqual(after.last, 3_000)
    }

    /// 换个大小，两边各自重画一遍。前面的输出不能多出来，也不能少。
    func testResizingTheWindowKeepsEarlierOutputInScreen() async throws {
        try await openScreen()
        try await run("seq 300")
        let window = try XCTUnwrap(terminal.window)
        for size in [NSSize(width: 500, height: 260), NSSize(width: 900, height: 700), NSSize(width: 820, height: 520)] {
            let before = terminal.screen.terminalDimensions
            window.setContentSize(size)
            window.layoutIfNeeded()
            try await wait { terminal.screen.terminalDimensions != before }
            try await run("true")
            try await wait { numbers(in: kept) == Array(1...300) }
        }
    }

    /// 断开以后又出 2000 行，再接回来。
    private func produceLinesWhileAway() async throws {
        try await run("seq 1000")
        type("while [ ! -e go ]; do sleep 0.1; done; seq 1001 3000; touch done\r")
        try await wait { shown.contains { $0.contains("touch done") } }
        try await dropAndReconnect {
            FileManager.default.createFile(atPath: folder.appending(path: "go").path, contents: nil)
            try await wait { FileManager.default.fileExists(atPath: folder.appending(path: "done").path) }
        }
        try await wait { numbers(in: shown).last == 3_000 }
    }

    // MARK: 在 less 和 vim 里

    func testSwipingScrollsLessAndVimInTmux() async throws {
        try await openTmux()
        try await checkSwipingScrollsTheProgram()
    }

    func testSwipingScrollsLessAndVimInScreen() async throws {
        try await openScreen()
        try await checkSwipingScrollsTheProgram()
        // 它们翻过的内容不能混进前面的输出里。
        XCTAssertEqual(numbers(in: kept), Array(1...300))
    }

    private func checkSwipingScrollsTheProgram() async throws {
        try Data((1...500).map { "\($0)\n" }.joined().utf8).write(to: folder.appending(path: "lines.txt"))
        try await run("seq 300")
        type("less lines.txt\r")
        try await wait { numbers(in: shown).first == 1 && shown.contains { $0.contains("lines.txt") } }
        try swipe(-3)
        try await wait { numbers(in: shown).first == 4 }
        try swipe(2)
        try await wait { numbers(in: shown).first == 2 }
        try await quit("q")
        type("vim -u NONE -i NONE lines.txt\r")
        try await wait { numbers(in: shown).first == 1 && shown.contains { $0.contains("lines.txt") } }
        try await wait {
            try swipe(-10)
            return numbers(in: shown).first ?? 0 > 100
        }
        try await wait {
            try swipe(10)
            return numbers(in: shown).first == 1
        }
        try await quit(":q\r")
    }

    // MARK: 选字和复制

    func testSelectingAndCopyingEarlierOutputInTmux() async throws {
        try await openTmux()
        try await checkSelectingAndCopying()
    }

    func testSelectingAndCopyingEarlierOutputInScreen() async throws {
        try await openScreen()
        try await checkSelectingAndCopying()
    }

    /// 翻到前面，拖着选两行，⌘C。这些都不用告诉那台 Mac。
    private func checkSelectingAndCopying() async throws {
        try await run("seq 1000")
        try await swipeUp { numbers(in: shown).contains(1) }
        try await wait { shown.contains("7") && shown.contains("8") }
        let before = sent, screen = terminal.screen, window = try XCTUnwrap(terminal.window), rowHeight = screen.getOptimalFrameSize().height / CGFloat(screen.terminalDimensions.rows)
        func mouse(_ type: NSEvent.EventType, line: String, x: CGFloat) throws {
            let row = try XCTUnwrap(shown.firstIndex(of: line)), point = NSPoint(x: x, y: screen.bounds.height - (CGFloat(row) + 0.5) * rowHeight)
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: screen.convert(point, to: nil), modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                         eventNumber: 0, clickCount: 1, pressure: 1))
            switch type {
            case .leftMouseDown: screen.mouseDown(with: event)
            case .leftMouseDragged: screen.mouseDragged(with: event)
            default: screen.mouseUp(with: event)
            }
        }
        try mouse(.leftMouseDown, line: "7", x: 1)
        for x in [100.0, 200] { try mouse(.leftMouseDragged, line: "8", x: x) }
        try mouse(.leftMouseUp, line: "8", x: 200)
        let copy = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                  characters: "c", charactersIgnoringModifiers: "c", isARepeat: false, keyCode: 8))
        XCTAssertTrue(window.performKeyEquivalent(with: copy))
        XCTAssertEqual(pasteboard.string(forType: .string)?.split(whereSeparator: \.isWhitespace), ["7", "8"])
        XCTAssertEqual(sent, before)
    }

    // MARK: 发出去的键

    /// 触控板一次只挪几个点，攒够一行才翻一行，不多也不少。
    func testATrackpadMovesOneLineAtATime() async throws {
        try await openTmux()
        for _ in 0..<25 { try swipe(4, .pixel) }
        XCTAssertEqual(presses(of: .back), Int(100 / (terminal.screen.getOptimalFrameSize().height / CGFloat(terminal.screen.terminalDimensions.rows))))
        XCTAssertEqual(presses(of: .forward), 0)
    }

    /// 翻着的时候打字才回到最下面。终端自己的应答不算：那边一问就被拽回去的话，什么也看不成。
    func testOnlyTypingGoesBackToTheBottom() async throws {
        try await openTmux()
        try await run("seq 100")
        try await swipeUp { numbers(in: shown).contains(1) }
        sent = ""
        terminal.screen.feed(text: "\u{1b}[c")
        try await wait { !sent.isEmpty }
        XCTAssertEqual(presses(of: .leave), 0)
        type("a")
        type("b")
        XCTAssertTrue(sent.hasSuffix("\(TerminalScrollback.TmuxKey.leave.bytes)ab"))
        XCTAssertEqual(presses(of: .leave), 1)
    }

    /// 翻着的时候粘贴也一样。tmux 翻着的时候，粘贴来的一个字也不收，也不说。
    func testPastingWhileLookingBackReachesTheShell() async throws {
        try await openTmux()
        try await run("seq 100")
        try await swipeUp { numbers(in: shown).contains(1) }
        pasteboard.setString("echo pasted", forType: .string)
        sent = ""
        terminal.screen.paste(self)
        try await wait { shown.contains { $0.hasSuffix("$ echo pasted") } }
        XCTAssertEqual(presses(of: .leave), 1)
    }

    /// 断着的时候打的字都丢了，「回到最下面」也在里面。自己连回去以后那边还翻着，接着打的一个字也不能少：只到了后半截，执行的就是另一条命令了。
    func testTypingDuringADropLosesNothingTypedAfterwards() async throws {
        try await openTmux()
        try await run("seq 1000")
        try await swipeUp { numbers(in: shown).contains(1) }
        try await dropAndReconnect { type("lost") }
        // 先说一声不在 tmux 里了，再说又在了，中间隔着一小会儿。
        try await wait { terminal.screen.isInTmux }
        try await run("echo again")
    }

    /// 断线以后，ssh 问的密码也是在这里打的，前面不能多出东西来。
    func testAPasswordAfterADropIsSentAsTyped() async throws {
        try await openTmux()
        try await run("seq 100")
        try await swipeUp { numbers(in: shown).contains(1) }
        try TerminalStandIn.write("printf 'Password: '; exec sleep 60", for: agent)
        try await dropAndReconnect()
        try await wait { shown.contains { $0.hasPrefix("Password:") } && !terminal.screen.isInTmux }
        let before = sent
        type("secret\r")
        XCTAssertEqual(sent, before + "secret\r")
    }

    /// 上一次断开时开着的都要关掉，不然打进去的字、粘贴和滑动全都变样。滚出去的行还在。
    func testNothingLingersFromTheLastConnection() async throws {
        let modes = "\\033[>1u\\033[?1049h\\033[?1h\\033=\\033[?5;6;1003;1004;1006;2004;2048h\\033[>1u\\033[4h\\033[2;5r\\033[31;7m\\033(0"
        try await open("""
            if [ -e "$dir/go" ]; then printf 'lqqk\\r\\nsecond'; exec sleep 60; fi
            printf first; while [ ! -e "$dir/go" ]; do sleep 0.05; done; seq 100; printf '\(modes)'; exit 255
            """)
        try await wait { shown.contains("first") }
        let fresh = terminal.screen.terminalInputStateSnapshot()
        FileManager.default.createFile(atPath: folder.appending(path: "go").path, contents: nil)
        try await wait { shown.contains("second") }
        XCTAssertEqual(terminal.screen.terminalInputStateSnapshot(), fresh)
        XCTAssertEqual(shown.prefix(2), ["lqqk", "second"], "画线用的字符集、边距和插入")
        let kept = numbers(in: kept)
        XCTAssertEqual(kept, Array(2...(kept.last ?? 2)), "1 接在 first 后面")
        XCTAssertGreaterThan(kept.count, 50)
    }

    // MARK: 不归我们管的

    /// 程序自己要鼠标的，滑动交给它。
    func testAProgramThatAskedForTheMouseGetsTheSwipes() async throws {
        try await openTmux()
        type("printf '\\033[?1000h\\033[?1006h'; cat\r")
        try await wait { terminal.screen.terminalInputStateSnapshot()?.mouseMode != .off }
        try swipe(1)
        try await wait { sent.contains("\u{1b}[<64;") }
        XCTAssertEqual(presses(of: .back), 0)
    }

    /// 更新以前就开着的 screen 会话还占着整个屏幕，往上翻不了。那也不能翻出旧命令来。
    func testSwipingInASessionThatFillsTheScreenSendsNothing() async throws {
        try await open("printf '\\033[?1049hfrom before'; exec sleep 60")
        try await wait { shown.contains { $0.contains("from before") } }
        try swipe(5)
        try swipe(-5)
        XCTAssertEqual(sent, "")
    }

    // MARK: 工具

    private func openTmux() async throws {
        guard let tmux = RemoteLogin.tmuxPaths.first(where: FileManager.default.isExecutableFile) else { throw XCTSkip("这台 Mac 没装 tmux") }
        try await openSession(tmux: tmux)
    }

    private func openScreen() async throws { try await openSession(tmux: nil) }

    /// ssh 由替身顶替，它在这台 Mac 上照样执行那一条远端命令。
    private func openSession(tmux: String?) async throws {
        let sockets = folder.appending(path: "s").path
        try FileManager.default.createDirectory(atPath: sockets, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        func wrap(_ name: String, _ command: String) -> String {
            let file = folder.appending(path: name).path
            FileManager.default.createFile(atPath: file, contents: Data("#!/bin/sh\n\(command) \"$@\"\n".utf8), attributes: [.posixPermissions: 0o700])
            return file
        }
        let screen = wrap("screen", "SCREENDIR=\(sockets) exec /usr/bin/screen"), tmuxPaths = tmux.map { [wrap("tmux", "TMUX_TMPDIR=\(sockets) exec \($0) -f /dev/null")] } ?? []
        (self.tmuxPaths, screenPath) = (tmuxPaths, screen)
        addTeardownBlock {
            for tmux in tmuxPaths { _ = try? await RemoteLogin.runCommand(tmux, ["-L", Self.group, "kill-server"]) }
            _ = try? await RemoteLogin.runCommand(screen, ["-S", "\(Self.group)-1.", "-X", "quit"])
            // 收到结束命令到真的结束，还要一小会儿。
            for _ in 0..<200 {
                guard (try? await RemoteLogin.runCommand(screen, ["-ls"]).output.contains(Self.group)) == true else { break }
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        try writeCommand(isAutomatic: false)
        // 系统的 screen 总是用真的主目录，所以历史一律不存，免得记进这台 Mac 的人自己的历史里。
        try await open("echo $$ > \"$dir/pid\"; HISTFILE=/dev/null LESSHISTFILE=- HOME=$dir SHELL=/bin/sh exec /bin/zsh -fc \"$(cat \"$dir/command\")\"")
        try await wait { shown.contains { $0.contains("$") } }
        try await run("cd \(folder.path)")
    }

    private func writeCommand(isAutomatic: Bool) throws {
        let command = RemoteShell.remoteCommand(group: Self.group, session: "1", isAutomatic: isAutomatic, tmuxPaths: tmuxPaths, screenPath: screenPath)
        try Data(command.utf8).write(to: folder.appending(path: "command"))
    }

    /// `ssh` 是替身要做的事。
    private func open(_ ssh: String) async throws {
        try TerminalStandIn.write(ssh, for: agent)
        terminal = TerminalWindowController(host: terminalDevice(0x0A), hostName: "书房的 Mac mini", agent: agent, sshPath: TerminalStandIn.path, pasteboard: pasteboard,
                                            allowsClipboardWrite: { false }, openLink: { _ in }, makeShell: { _ in try terminalShell() })
        terminal.window?.makeFirstResponder(terminal.screen)
        let send = terminal.screen.onInput
        terminal.screen.onInput = { [unowned self] in
            sent += String(decoding: $0, as: UTF8.self)
            send($0)
        }
        terminal.connection.connect()
        try await wait { terminal.connection.status == .connected }
    }

    private func dropAndReconnect(isAutomatic: Bool = true, meanwhile: () async throws -> Void = {}) async throws {
        try writeCommand(isAutomatic: isAutomatic)
        kill(try XCTUnwrap(pid_t(String(contentsOf: folder.appending(path: "pid"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines))), SIGKILL)
        try await wait { if case .waiting = terminal.connection.status { true } else { false } }
        try await meanwhile()
        terminal.connection.connect(isAutomatic: isAutomatic)
        try await wait { terminal.connection.status == .connected }
    }

    /// 现在看得见的各行。
    private var shown: [String] { terminal.screen.visibleRowsText(0..<terminal.screen.terminalDimensions.rows).map(Self.trimmed) }

    /// 留在这边的全部输出，滚出去的也在。
    private var kept: [String] { String(decoding: terminal.screen.getBufferAsData(kind: .normal), as: UTF8.self).replacing("\0", with: " ").components(separatedBy: "\n").map(Self.trimmed) }

    private static func trimmed(_ line: String) -> String { String(line.reversed().drop(while: \.isWhitespace).reversed()) }

    /// 行首的数字。tmux 往上翻时，会在第一行的右边写上翻到了哪里。
    private func numbers(in lines: [String]) -> [Int] { lines.compactMap { Int($0.prefix { !$0.isWhitespace }) } }

    private func type(_ text: String) { terminal.screen.send(txt: text) }

    private func presses(of key: TerminalScrollback.TmuxKey) -> Int { sent.components(separatedBy: key.bytes).count - 1 }

    /// 敲一条命令，等它跑完。
    private func run(_ command: String) async throws {
        commands += 1
        let mark = "finished-\(commands * 11)"
        type("\(command); echo finished-$((\(commands) * 11))\r")
        try await wait { shown.contains(mark) }
    }

    /// 退出 less、vim 这样的程序，等提示符回来。它们退出时会扔掉已经敲进去的字，接着敲的会丢。
    private func quit(_ keys: String) async throws {
        type(keys)
        // tmux 的状态栏占着最后一行。
        try await wait { shown.filter { !$0.isEmpty }.suffix(2).contains { $0.hasSuffix("$") } }
    }

    private func swipe(_ amount: Int32, _ units: CGScrollEventUnit = .line) throws { try terminal.swipe(amount, units) }

    /// 一直往上滑，到看见为止。
    private func swipeUp(until condition: () -> Bool, line: UInt = #line) async throws {
        try await wait({
            try swipe(20)
            return condition()
        }, line: line)
    }

    private func wait(_ condition: () throws -> Bool, line: UInt = #line) async throws {
        // 这台 Mac 忙的时候，或者没人用的时候，都会慢上好几倍。
        let deadline = ContinuousClock.now + .seconds(30)
        while try !condition() {
            guard .now < deadline else {
                XCTFail("等不到，看见的是：\(shown.filter { !$0.isEmpty }.suffix(6))，发出去的结尾是：\(sent.suffix(40).debugDescription)", line: line)
                // 后面的都建立在这一步上，再等下去也是白等。
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

extension TerminalWindowController {
    /// 滑过这么多行，正数是往上翻。和手指滑一下走的路一样：先到窗口，再到画面。没上屏的窗口收到了不会往下转，替它转一次。
    func swipe(_ amount: Int32, _ units: CGScrollEventUnit = .line) throws {
        let middle = screen.convert(NSPoint(x: screen.bounds.midX, y: screen.bounds.midY), to: nil)
        let wheel = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: units, wheelCount: 1, wheel1: amount, wheel2: 0, wheel3: 0))
        // 没有窗口的 CGEvent 转过来，位置是翻转后的屏幕坐标，所以先翻一次。
        wheel.location = CGPoint(x: middle.x, y: CGDisplayBounds(CGMainDisplayID()).height - middle.y)
        let event = try XCTUnwrap(NSEvent(cgEvent: wheel))
        window?.sendEvent(event)
        screen.scrollWheel(with: event)
    }
}

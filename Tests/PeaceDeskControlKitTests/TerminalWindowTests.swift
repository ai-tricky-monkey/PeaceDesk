import AppKit
import XCTest
@testable import PeaceDeskControlKit

/// 窗口全程不显示到屏幕上，也不激活应用。
@MainActor
final class TerminalWindowTests: XCTestCase {
    private var folder = URL(fileURLWithPath: "/")
    private var agent: SSHAgent!
    private var pasteboard: NSPasteboard!
    private var controllers: [TerminalWindowController] = []
    private var opened: [URL] = []
    private let fontMemory = TerminalFont.Memory()

    override func setUp() async throws {
        TerminalFont.shared = .inMemory(fontMemory)
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("peacedesk-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        agent = try SSHAgent(key: .temporary(), in: folder)
        pasteboard = NSPasteboard(name: .init("peacedesk-test-\(UUID().uuidString)"))
        pasteboard.clearContents()
    }

    override func tearDown() async throws {
        for controller in controllers { controller.close() }
        controllers = []
        TerminalFont.shared = TerminalFont()
        agent.stop()
        pasteboard.releaseGlobally()
        try FileManager.default.removeItem(at: folder)
    }

    /// `ssh` 是替身要做的事。
    private func makeWindow(ssh: String = "exec sleep 60", host: UInt8 = 0x0A) throws -> TerminalWindowController {
        try TerminalStandIn.write(ssh, for: agent)
        let controller = TerminalWindowController(host: terminalDevice(host), hostName: "家里的 Mac", agent: agent, sshPath: TerminalStandIn.path, pasteboard: pasteboard,
                                                  allowsClipboardWrite: { false }, openLink: { [unowned self] in opened.append($0) }, makeShell: { _ in try terminalShell() })
        controllers.append(controller)
        controller.window?.layoutIfNeeded()
        controller.window?.makeFirstResponder(controller.screen)
        return controller
    }

    private func press(_ key: String, _ modifiers: NSEvent.ModifierFlags = .command, in controller: TerminalWindowController) throws -> Bool {
        let window = try XCTUnwrap(controller.window)
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                   characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: 0))
        return window.performKeyEquivalent(with: event)
    }

    private func visibleText(_ controller: TerminalWindowController) -> String { controller.screen.visibleRowsText(0..<controller.screen.terminalDimensions.rows).joined(separator: "\n") }

    private func wait(_ condition: () throws -> Bool, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while try !condition() {
            guard .now < deadline else { return XCTFail("等不到", line: line) }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    // MARK: 输入和显示

    func testTypingPastingAndResizingReachTheRemoteEnd() async throws {
        let controller = try makeWindow(ssh: "stty size; read a; read b; echo \"[$a][$b]\"; stty size; exec sleep 60")
        controller.connection.connect()
        let size = controller.screen.terminalDimensions
        try await wait { visibleText(controller).contains("\(size.rows) \(size.cols)") }
        XCTAssertTrue(size.cols >= 80 && size.rows >= 24, "\(size)")
        // 变小窗口，对方要知道新的行列数。
        controller.window?.setContentSize(NSSize(width: 500, height: 300))
        controller.window?.layoutIfNeeded()
        let smaller = controller.screen.terminalDimensions
        XCTAssertLessThan(smaller.cols, size.cols)
        controller.screen.send(txt: "你好\n")
        pasteboard.setString("粘贴的\n", forType: .string)
        XCTAssertTrue(try press("v", in: controller))
        try await wait { visibleText(controller).contains("[你好][粘贴的]") && visibleText(controller).contains("\(smaller.rows) \(smaller.cols)") }
    }

    func testCopyShortcutsWorkWithoutAMainMenu() async throws {
        let controller = try makeWindow()
        controller.screen.feed(text: "要复制的内容")
        XCTAssertTrue(try press("a", in: controller))
        XCTAssertTrue(try press("c", in: controller))
        XCTAssertEqual(pasteboard.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines), "要复制的内容")
        // 开着大写锁定也一样。
        pasteboard.clearContents()
        XCTAssertTrue(try press("C", [.command, .capsLock], in: controller))
        XCTAssertNotNil(pasteboard.string(forType: .string))
    }

    /// 查找栏里正在打字时，复制粘贴是给它的，不能把剪贴板的内容发到远端去。
    func testCopyAndPasteAreLeftToOtherFocusedViews() throws {
        final class Field: NSView { override var acceptsFirstResponder: Bool { true } }
        let controller = try makeWindow(), field = Field()
        var sent = 0
        controller.screen.onInput = { sent += $0.count }
        controller.window?.contentView?.addSubview(field)
        controller.window?.makeFirstResponder(field)
        pasteboard.setString("密码", forType: .string)
        for key in ["a", "c", "v"] { XCTAssertFalse(try press(key, in: controller), key) }
        XCTAssertEqual(sent, 0)
        XCTAssertEqual(pasteboard.string(forType: .string), "密码")
        XCTAssertTrue(try press("+", in: controller), "字号和焦点无关")
    }

    func testFontSizeShortcuts() throws {
        let controller = try makeWindow(), normal = controller.screen.font.pointSize, columns = controller.screen.terminalDimensions.cols
        for key in ["=", "+"] { XCTAssertTrue(try press(key, key == "+" ? [.command, .shift] : .command, in: controller)) }
        XCTAssertEqual(controller.screen.font.pointSize, normal + 2)
        XCTAssertLessThan(controller.screen.terminalDimensions.cols, columns)
        XCTAssertTrue(try press("-", in: controller))
        XCTAssertEqual(controller.screen.font.pointSize, normal + 1)
        XCTAssertTrue(try press("0", in: controller))
        XCTAssertEqual(controller.screen.font.pointSize, normal)
        for _ in 0..<60 { _ = try press("-", in: controller) }
        XCTAssertGreaterThanOrEqual(controller.screen.font.pointSize, 8)
        for _ in 0..<60 { _ = try press("+", in: controller) }
        XCTAssertLessThanOrEqual(controller.screen.font.pointSize, 40)
        XCTAssertTrue(controller.screen.font.isFixedPitch)
        // 带别的修饰键的不是我们的快捷键。
        XCTAssertFalse(try press("c", [.command, .option], in: controller))
        XCTAssertFalse(try press("0", [.command, .control], in: controller))
    }

    // MARK: 字体

    /// 和真的在字体面板里点了一下一样，由字体管理器换算好再交过来。面板只建出来，从不显示。
    private func pick(_ name: String, _ size: CGFloat, in controller: TerminalWindowController) throws {
        _ = NSFontPanel.shared
        let manager = NSFontManager.shared
        manager.setSelectedFont(try XCTUnwrap(NSFont(name: name, size: size), "这台 Mac 上没有 \(name)"), isMultiple: false)
        manager.target = controller
        defer { manager.target = nil }
        manager.modifyFontViaPanel(nil)
    }

    private func fonts(_ controllers: [TerminalWindowController]) -> [String] { controllers.map { "\($0.screen.font.fontName) \($0.screen.font.pointSize)" } }

    /// 开着的、别的 Mac 的、后开的，都是同一种字。关掉应用再打开也还在。
    func testAllTerminalsShareOneFont() throws {
        let first = try makeWindow(), other = try makeWindow(host: 0x0B)
        try pick("Monaco", 15, in: first)
        XCTAssertEqual(fonts([first, other]), ["Monaco 15.0", "Monaco 15.0"])
        XCTAssertTrue(try press("+", in: other))
        let tab = first.makeTab()
        controllers.append(tab)
        TerminalFont.shared = .inMemory(fontMemory)
        XCTAssertEqual(fonts([first, other, tab, try makeWindow(host: 0x0C)]), Array(repeating: "Monaco 16.0", count: 4))
        // 回到默认大小，字体还是选的那种。
        XCTAssertTrue(try press("0", in: tab))
        XCTAssertEqual(fonts([first, other]), ["Monaco 13.0", "Monaco 13.0"])
        first.useSystemFont(nil)
        XCTAssertEqual(first.screen.font, .monospacedSystemFont(ofSize: 13, weight: .regular))
        XCTAssertEqual(other.screen.font, first.screen.font)
    }

    func testOtherFontsAreNotTaken() throws {
        let controller = try makeWindow()
        try pick("Monaco", 15, in: controller)
        for name in ["Helvetica", "PingFangSC-Regular"] { try pick(name, 20, in: controller) }
        XCTAssertEqual(fonts([controller]), ["Monaco 15.0"])
        // 按快捷键调过大小，再从面板里换字体时，大小不能跳回去。
        XCTAssertTrue(try press("+", in: controller))
        XCTAssertEqual(NSFontManager.shared.selectedFont?.pointSize, 16)
    }

    /// 一行放得下多少字变了，那边的程序要知道，否则换行会乱。
    func testThatMacLearnsTheNewSizeWhenTheFontChanges() async throws {
        let telling = "echo ready; while read a; do echo \"[$(stty size)]\"; done", first = try makeWindow(ssh: telling), other = try makeWindow(ssh: telling, host: 0x0B)
        for controller in [first, other] {
            controller.connection.connect()
            try await wait { visibleText(controller).contains("ready") }
        }
        for name in ["Courier New", "Menlo"] {
            try pick(name, name == "Menlo" ? 11 : 22, in: first)
            for controller in [first, other] {
                let size = controller.screen.terminalDimensions
                controller.screen.send(txt: "\n")
                try await wait { visibleText(controller).contains("[\(size.rows) \(size.cols)]") }
            }
        }
    }

    /// 换成哪种字，中文都占两格，光标都停在字的后面。
    func testChineseTakesTwoCellsInEveryFont() throws {
        let controller = try makeWindow(), window = try XCTUnwrap(controller.window), screen = controller.screen
        for name in ["Menlo-Regular", "Monaco", "CourierNewPSMT", "PTMono-Regular", "AndaleMono"] {
            try pick(name, 17, in: controller)
            for text in ["abcdef", "中文ab", "（你）", "│ab──┤"] {
                screen.feed(text: "\r" + text)
                // 没上屏的窗口不会自己重画，改一下大小，光标才跟上。
                window.setContentSize(NSSize(width: window.frame.width + 1, height: 400))
                window.layoutIfNeeded()
                XCTAssertGreaterThan(screen.caretFrame.width, 0)
                XCTAssertEqual(screen.caretFrame.minX, 6 * screen.caretFrame.width, accuracy: 0.1, "\(name)：\(text)")
            }
        }
    }

    /// 给人看的，平时跳过：线框、中文和字母在各种字体里都要对得齐。
    func testFontPictures() throws {
        try XCTSkipIf(Offscreen.shotsFolder == nil, "没设 PEACEDESK_SHOTS")
        for (index, name) in ["", "Menlo-Regular", "Monaco", "CourierNewPSMT", "PTMono-Regular", "AndaleMono"].enumerated() {
            fontMemory.values = ["terminalFontName": name, "terminalFontSize": 15.0]
            let controller = try makeWindow(), window = try XCTUnwrap(controller.window), dark = index % 2 == 1, screen = Offscreen(window, dark: dark)
            controller.screen.feed(text: ["demo@mini ~ % ls 文稿", "┌────────────┬────────┐", "│ 会议记录   │ 12 KB  │", "│ notes.txt  │ 340 KB │", "└────────────┴────────┘", "123456789012345678901234", "一二三四五六七八九十甲乙", "demo@mini ~ % "].joined(separator: "\r\n"))
            window.setContentSize(NSSize(width: 420, height: 230))
            screen.save("terminal-font-\(index)" + (dark ? "-dark" : ""))
        }
    }

    /// 字体面板和菜单都是从画面往上找，第一个会接的要是终端窗口。
    func testFontActionsReachTheTerminalInFront() throws {
        let controller = try makeWindow()
        for action in [#selector(NSFontChanging.changeFont), #selector(NSFontChanging.validModesForFontPanel), #selector(TerminalWindowController.chooseTerminalFont), #selector(TerminalWindowController.useSystemFont)] {
            var responder: NSResponder? = controller.screen
            while let next = responder, !next.responds(to: action) { responder = next.nextResponder }
            XCTAssertIdentical(responder, controller, NSStringFromSelector(action))
        }
        // 下划线、颜色、阴影对终端没有用，不列出来。
        XCTAssertEqual(controller.validModesForFontPanel(NSFontPanel.shared), [.collection, .face, .size])
    }

    func testTheFontPanelOpensOnTheFontInUse() throws {
        let controller = try makeWindow()
        try pick("Monaco", 15, in: controller)
        NSFontManager.shared.setSelectedFont(.systemFont(ofSize: 30), isMultiple: false)
        controller.chooseTerminalFont(nil)
        XCTAssertEqual(NSFontManager.shared.selectedFont, controller.screen.font)
        XCTAssertEqual(fontMemory.panelsOpened, 1)
        XCTAssertFalse(NSFontPanel.shared.isVisible)
    }

    /// 已经是系统字体时，「用回系统字体」点不了。别的菜单项不受影响。
    func testGoingBackToTheSystemFontIsOfferedOnlyWhenItMatters() throws {
        let controller = try makeWindow(), back = NSMenuItem(title: "", action: #selector(TerminalWindowController.useSystemFont), keyEquivalent: ""),
            tab = NSMenuItem(title: "", action: #selector(NSResponder.newWindowForTab), keyEquivalent: "")
        XCTAssertFalse(controller.validateMenuItem(back))
        try pick("Monaco", 15, in: controller)
        XCTAssertTrue(controller.validateMenuItem(back))
        XCTAssertTrue(controller.validateMenuItem(tab))
    }

    // MARK: 状态

    /// 给人看的，平时跳过：最长的几句话，窗口最窄的时候。
    func testStatusBarPictures() throws {
        try XCTSkipIf(Offscreen.shotsFolder == nil, "没设 PEACEDESK_SHOTS")
        for (name, log, width) in [("terminal-refused", "ssh: connect to host 100.64.0.12 port 22: Connection refused", 820.0), ("terminal-another-mac", "Host key verification failed.", 820),
                                   ("terminal-narrow", "ssh: connect to host 100.64.0.12 port 22: Connection refused", 320)] {
            for dark in [false, true] {
                // 没上屏的窗口不会自己重画，每张都用新的，改了大小再存。
                let controller = try makeWindow(), window = try XCTUnwrap(controller.window), screen = Offscreen(window, dark: dark), outcome = TerminalConnection.outcome(exitCode: 255, log: log)
                controller.screen.feed(text: "demo@mini ~ % uptime\r\n 9:41  up 3 days, 2 users, load averages: 1.20 1.08 0.97\r\ndemo@mini ~ % ")
                controller.connection.onStatus(outcome.retries ? .waiting(reason: outcome.text, seconds: 8) : .stopped(reason: outcome.text))
                window.setContentSize(NSSize(width: width, height: 240))
                screen.save(name + (dark ? "-dark" : ""))
            }
        }
    }

    func testStatusBarTellsWhyAndOffersToReconnect() async throws {
        let controller = try makeWindow(ssh: "echo 'Timeout, server 127.0.0.1 not responding.' > \"$log\"; exit 255")
        XCTAssertEqual(controller.statusText, "正在连接…")
        XCTAssertNil(controller.statusButtonTitle)
        controller.connection.connect()
        try await wait { controller.statusText == "那台 Mac 没有回音（Timeout, server 127.0.0.1 not responding.），1 秒后重连" }
        XCTAssertEqual(controller.statusButtonTitle, "立即重连")

        // 提示条要铺满底边：短一截，后面终端的字会和提示叠在一起。
        controller.window?.layoutIfNeeded()
        let content = try XCTUnwrap(controller.window?.contentView)
        for x in [1, content.bounds.midX, content.bounds.maxX - 1] {
            let hit = try XCTUnwrap(content.hitTest(NSPoint(x: x, y: 12)))
            XCTAssertFalse(hit.isDescendant(of: controller.screen), "\(x) \(hit)")
        }
        let button = try XCTUnwrap(content.hitTest(NSPoint(x: content.bounds.maxX - 30, y: 14)))
        XCTAssertTrue(button is NSButton || button.superview is NSButton, "\(button)")
    }

    func testStatusBarDisappearsWhileConnectedAndReturnsAtTheEnd() async throws {
        let controller = try makeWindow(ssh: "echo ready; read line; exit 0")
        controller.connection.connect()
        try await wait { visibleText(controller).contains("ready") && controller.statusText == nil }
        controller.screen.send(txt: "\n")
        try await wait { controller.statusText == "终端已结束" }
        XCTAssertEqual(controller.statusButtonTitle, "重新连接")
        // 最后的画面要留着看。
        XCTAssertTrue(visibleText(controller).contains("ready"))
    }

    /// 远端能改标题，但改不掉是哪台 Mac。
    func testTitleAlwaysNamesTheHost() async throws {
        let controller = try makeWindow()
        XCTAssertEqual(controller.window?.title, "家里的 Mac — 终端 1")
        controller.screen.feed(text: "\u{1b}]2;vim 笔记\u{7}")
        try await wait { controller.window?.title == "家里的 Mac — vim 笔记" }
        controller.screen.feed(text: "\u{1b}]2;\u{7}")
        try await wait { controller.window?.title == "家里的 Mac — 终端 1" }
    }

    // MARK: 链接

    func testLinksOpenOnlyAfterTheUserAgrees() throws {
        let controller = try makeWindow(), address = try XCTUnwrap(URL(string: "https://example.com/a"))
        var asked: [URL] = [], agrees = false
        controller.confirmLink = { asked.append($0); $1(agrees) }
        controller.screen.onLink(address)
        XCTAssertEqual(opened, [])
        agrees = true
        controller.screen.onLink(address)
        XCTAssertEqual(opened, [address])
        XCTAssertEqual(asked, [address, address])
    }

    func testConfirmationShowsTheWholeAddress() throws {
        let address = try XCTUnwrap(URL(string: "https://example.com/" + String(repeating: "a", count: 3_000) + "?end"))
        let alert = TerminalWindowController.alert(for: address, from: "家里的 Mac")
        XCTAssertEqual((alert.accessoryView as? NSScrollView).flatMap { $0.documentView as? NSTextView }?.string, address.absoluteString)
        XCTAssertLessThan(try XCTUnwrap(alert.accessoryView).frame.height, 200)
        XCTAssertEqual(alert.buttons.map(\.title), ["打开", "取消"])
    }

    // MARK: 标签页

    /// 会话名固定从 1 数起，下次打开才能接回上次的会话。关掉的号码马上可以再用。
    func testTabsTakeTheSmallestFreeSession() throws {
        let first = try makeWindow(), second = first.makeTab(), third = second.makeTab()
        controllers += [second, third]
        XCTAssertEqual([first, second, third].map(\.session), ["1", "2", "3"])
        XCTAssertEqual(first.window?.tabbingMode, .preferred)
        XCTAssertEqual(first.window?.tabbingIdentifier, third.window?.tabbingIdentifier)
        second.close()
        let reopened = first.makeTab(), other = try makeWindow(host: 0x0B)
        controllers.append(reopened)
        XCTAssertEqual(reopened.session, "2")
        // 另一台 Mac 的会话另外数，标签页也不混在一起。
        XCTAssertEqual(other.session, "1")
        XCTAssertNotEqual(other.window?.tabbingIdentifier, first.window?.tabbingIdentifier)
        // 调用方留着关掉的窗口再去打开，会换成一个新的，接回同一个会话。
        first.close()
        let again = first.makeTab()
        controllers.append(again)
        XCTAssertEqual(again.session, "1")
    }

    /// 「打开终端」把已经开着的带到前面，不再开一个。要新的有 ⌘T。
    func testAnOpenWindowIsFoundByItsHost() throws {
        let host = terminalDevice(0x0A)
        XCTAssertNil(TerminalWindowController.openWindow(to: host))
        _ = try makeWindow(host: 0x0B)
        XCTAssertNil(TerminalWindowController.openWindow(to: host), "那是另一台的")
        let window = try makeWindow()
        XCTAssertIdentical(TerminalWindowController.openWindow(to: host), window)
        window.close()
        XCTAssertNil(TerminalWindowController.openWindow(to: host))
    }

    func testClosingEndsSSHAndReleasesTheWindow() async throws {
        weak var released: TerminalWindowController?
        weak var releasedScreen: RemoteTerminalView?
        var pid: pid_t = 0
        do {
            let controller = try makeWindow(ssh: "echo pid $$; exec sleep 60")
            released = controller
            releasedScreen = controller.screen
            controller.connection.connect()
            try await wait {
                pid = visibleText(controller).firstMatch(of: /pid (\d+)/).flatMap { pid_t($0.1) } ?? 0
                return pid > 0
            }
            controllers = []
            controller.close()
        }
        try await wait { kill(pid, 0) != 0 }
        try await wait { released == nil && releasedScreen == nil }
    }
}

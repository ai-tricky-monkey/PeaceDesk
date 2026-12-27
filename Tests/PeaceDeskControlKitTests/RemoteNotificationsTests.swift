import AppKit
@testable import PeaceDeskControlKit
import PeaceDeskLink
import XCTest

/// 那台 Mac 上的活干完了：什么时候叫人，说什么，点了去哪。
///
/// 系统的通知都是替身：没有应用包的进程一碰真的通知中心就崩，这台 Mac 上也不能弹授权。
@MainActor final class RemoteNotificationsTests: XCTestCase {
    private let desk = StandInNotifications()
    private lazy var notifications = RemoteNotifications(system: desk.system)
    private var folder = URL(fileURLWithPath: "/")
    private var agent: SSHAgent!
    private var pasteboard: NSPasteboard!
    private var terminals: [TerminalWindowController] = []

    override func setUp() async throws {
        Offscreen.prepare()
        folder = FileManager.default.temporaryDirectory.appending(path: "peacedesk-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        agent = try SSHAgent(key: .temporary(), in: folder)
        pasteboard = NSPasteboard(name: .init("peacedesk-test-\(UUID().uuidString)"))
    }

    override func tearDown() async throws {
        for terminal in terminals { terminal.close() }
        terminals = []
        agent.stop()
        pasteboard.releaseGlobally()
        try FileManager.default.removeItem(at: folder)
    }

    private func makeTerminal(on host: UInt8 = 0x0A) -> TerminalWindowController {
        let terminal = TerminalWindowController(host: terminalDevice(host), hostName: "书房的 Mac mini", agent: agent, sshPath: TerminalStandIn.path, pasteboard: pasteboard,
                                                allowsClipboardWrite: { false }, makeShell: { _ in try terminalShell() })
        terminal.onBell = { [notifications] terminal, words in notifications.terminalRang(terminal, saying: words()) }
        terminals.append(terminal)
        return terminal
    }

    /// 响一次，等它走完。
    private func ring(_ terminal: TerminalWindowController, saying words: String = "") async {
        notifications.terminalRang(terminal, saying: words)
        await notifications.sending?.value
    }

    /// 里面的活停下来了，等它走完。
    private func stop(_ terminal: TerminalWindowController) async {
        notifications.terminalStopped(terminal)
        await notifications.sending?.value
    }

    // MARK: 说什么

    /// 从远端送来的字节一路走到通知。
    func testABellNamesTheMacAndTheProgram() async {
        let terminal = makeTerminal()
        terminal.screen.feed(text: "\u{7}")
        await expect("弹一条") { desk.posted.count == 1 }
        XCTAssertEqual(desk.posted, [.init(id: RemoteNotifications.id(of: terminal), title: "书房的 Mac mini", body: "终端响铃了")])
        // 程序给窗口起过标题，就带上，才知道是哪件事。
        desk.now += .seconds(10)
        terminal.screen.feed(text: "\u{1b}]2;make test\u{7}")
        await expect("又一条") {
            // 挨得太近的两声，SwiftTerm 只当一声，所以一直响到它认为止。
            terminal.screen.feed(text: "\u{7}")
            return desk.posted.count == 2
        }
        XCTAssertEqual(desk.posted.last?.body, "终端响铃了 · make test")
        XCTAssertEqual(desk.center.count, 1, "同一个终端，新的顶掉旧的")
    }

    func testAProgramSaysWhatHappened() async {
        let terminal = makeTerminal()
        for (output, words) in [("9;编译好了", "编译好了"), ("777;notify;make;全部通过;0 个失败", "make：全部通过;0 个失败"), ("777;notify;;只有内容", "只有内容"), ("777;notify;只有标题;", "只有标题")] {
            let before = desk.posted.count
            desk.now += .seconds(10)
            terminal.screen.feed(text: "\u{1b}]\(output)\u{7}")
            await expect(output) { desk.posted.count == before + 1 }
            XCTAssertEqual(desk.posted.last?.body, words)
            XCTAssertEqual(desk.posted.last?.title, "书房的 Mac mini", "程序起的标题不能当通知的标题，不然能冒充系统")
        }
        // 报进度也用 9 号，不是在叫人。
        desk.now += .seconds(10)
        terminal.screen.feed(text: "\u{1b}]9;4;1;50\u{7}\u{1b}]9;9;/tmp\u{7}\u{1b}]9;真的\u{7}")
        await expect("只有真的那条") { desk.posted.last?.body == "真的" }
        XCTAssertEqual(desk.posted.count, 5)
    }

    /// 忙了一阵停下来的，可能做完了，也可能在等人回话，所以只说停下来了。
    func testATerminalThatStoppedIsAnnounced() async {
        let terminal = makeTerminal()
        await stop(terminal)
        XCTAssertEqual(desk.posted, [.init(id: RemoteNotifications.id(of: terminal), title: "书房的 Mac mini", body: "停下来了")])
        terminal.screen.feed(text: "\u{1b}]2;make test\u{7}")
        await expect("有标题了") { terminal.programTitle == "make test" }
        desk.now += .seconds(10)
        await stop(terminal)
        XCTAssertEqual(desk.posted.last?.body, "停下来了 · make test")
        XCTAssertEqual(desk.center.count, 1, "和响铃的一样，新的顶掉旧的")
    }

    /// 文字来自另一台机器：不能换行、不能倒着显示、不能长得没边，全是看不见的字就当没说。
    func testWordsFromThatMacAreMadeHarmless() {
        let screen = makeTerminal().screen
        var heard: [String] = []
        screen.onBell = { heard.append($0()) }
        for (title, body, words) in [
            ("", "第一行\n第二行\r\n第三行\u{2028}第四行\t第五行", "第一行 第二行 第三行 第四行 第五行"),
            ("", "a\u{1b}[31mb\u{7f}\u{0}c\u{9b}d", "a[31mbcd"),
            ("", "发票\u{202e}fdp.exe\u{2066}\u{200f}", "发票fdp.exe"),
            ("", "   \u{200b}  很多   空格 \u{feff} ", "很多 空格"),
            ("系统\n设置", "请输入密码", "系统 设置：请输入密码"),
            ("\u{200b}", "\n \u{202e}\n", ""),
            ("", String(repeating: "长", count: 1 << 20), String(repeating: "长", count: 200) + "…")
        ] {
            screen.notification(source: screen, title: title, body: body)
            XCTAssertEqual(heard.last, words)
        }
        // 一个字后面跟一百万个音调符号，数字数是一个字。
        screen.notification(source: screen, title: "", body: "e" + String(repeating: "\u{301}", count: 1 << 20))
        XCTAssertLessThanOrEqual(heard.last?.unicodeScalars.count ?? .max, 201)
    }

    /// 那边一秒能发几万句。话要到说的时候才清理，不然全在主线程上清理，界面就动不了了。
    func testOnlyTheWordsThatAreSaidGetCleaned() async {
        let terminal = makeTerminal()
        var cleaned = 0
        terminal.onBell = { [notifications] terminal, words in
            func clean() -> String {
                cleaned += 1
                return words()
            }
            notifications.terminalRang(terminal, saying: clean())
        }
        for index in 1...3_000 { terminal.screen.notification(source: terminal.screen, title: "", body: "第 \(index) 句") }
        await notifications.sending?.value
        XCTAssertEqual(desk.posted.map(\.body), ["第 1 句"])
        XCTAssertEqual(cleaned, 1)
        desk.now += .seconds(10)
        await expect("补上最后一句") { desk.posted.last?.body == "第 3000 句" }
        XCTAssertEqual(cleaned, 2)
    }

    // MARK: 什么时候叫

    /// 那边可以一直响。十秒里只叫一次，别的终端各算各的。
    func testRingingOnAndOnIsAnnouncedOncePerTenSeconds() async {
        let terminal = makeTerminal(), another = makeTerminal(), elsewhere = makeTerminal(on: 0x0B)
        await ring(terminal)
        desk.now += .seconds(9.9)
        for _ in 0..<50 { await ring(terminal, saying: "又响了") }
        XCTAssertEqual(desk.posted.map(\.body), ["终端响铃了"])
        await ring(another)
        await ring(elsewhere)
        XCTAssertEqual(desk.center.count, 3)
        desk.now += .seconds(0.1)
        await ring(terminal, saying: "十秒到了")
        XCTAssertEqual(desk.posted.count, 4)
        XCTAssertEqual(desk.center.count, 3)
        XCTAssertEqual(desk.center[RemoteNotifications.id(of: terminal)]?.body, "十秒到了")
    }

    /// 十秒里又来的，时候到了补上最后一句，不能一直停在过时的那句上：「编译开始了」后面跟着「编译失败」。
    func testTheLastWordsWithinTenSecondsAreAnnouncedInTheEnd() async {
        let terminal = makeTerminal()
        notifications.windows = { [terminal] in terminal.window.map { [RemoteNotifications.id(of: terminal): $0] } ?? [:] }
        await ring(terminal, saying: "编译开始了")
        desk.now += .seconds(4)
        await ring(terminal, saying: "编译到一半")
        await ring(terminal, saying: "编译失败")
        await pause(20)
        XCTAssertEqual(desk.posted.map(\.body), ["编译开始了"])
        desk.now += .seconds(6)
        await expect("补上最后一句") { desk.posted.count == 2 }
        XCTAssertEqual(desk.posted.last?.body, "编译失败")
        XCTAssertEqual(desk.center.count, 1)

        // 补的那句也算叫过一次。看过了，就没有什么要补的。
        await ring(terminal, saying: "又来一句")
        XCTAssertEqual(desk.posted.count, 2)
        terminal.window?.becomeMain()
        desk.now += .seconds(20)
        await pause(50)
        XCTAssertEqual(desk.posted.count, 2)
        XCTAssertEqual(desk.center, [:])
    }

    /// 等着的时候又响了一次、正好满十秒的，直接说新的，不能一前一后说两遍。
    func testWordsThatComeRightOnTimeAreNotSaidTwice() async {
        let terminal = makeTerminal()
        await ring(terminal, saying: "一")
        await ring(terminal, saying: "二")
        desk.now += .seconds(10)
        await ring(terminal, saying: "三")
        await pause(50)
        XCTAssertEqual(desk.posted.map(\.body), ["一", "三"])
    }

    /// 等着的时候把开关关掉了。
    func testNothingIsAnnouncedAfterTheSwitchIsTurnedOff() async {
        let terminal = makeTerminal()
        await ring(terminal, saying: "一")
        await ring(terminal, saying: "二")
        await pause(20)
        notifications.choices = notifications.choices.toggling(\.whenTerminalRings)
        desk.now += .seconds(10)
        await pause(50)
        XCTAssertEqual(desk.posted.map(\.body), ["一"])
    }

    func testSomeoneWatchingTheTerminalIsNotDisturbed() async {
        let terminal = makeTerminal(), another = makeTerminal()
        (desk.isAppInFront, desk.currentWindow) = (true, terminal.window)
        await ring(terminal)
        await stop(terminal)
        XCTAssertEqual(desk.posted, [], "正看着它")
        await ring(another)
        XCTAssertEqual(desk.posted.map(\.id), [RemoteNotifications.id(of: another)], "正看着的是别的终端")
        // 切到别的应用去了，它还是 PeaceDesk 里的当前窗口。
        desk.isAppInFront = false
        await ring(terminal)
        XCTAssertEqual(desk.posted.last?.id, RemoteNotifications.id(of: terminal))
    }

    /// 看过了，通知中心里的就不用留着。看过以后再响，是新的事，不用等满十秒：答完一句又在等回话的，正是这样。
    func testSeeingTheTerminalTakesTheNotificationAway() async throws {
        let terminal = makeTerminal(), another = makeTerminal()
        notifications.windows = { [terminals] in Dictionary(uniqueKeysWithValues: terminals.compactMap { terminal in terminal.window.map { (RemoteNotifications.id(of: terminal), $0) } }) }
        await ring(terminal)
        await ring(another)
        try XCTUnwrap(terminal.window).becomeMain()
        XCTAssertEqual(Array(desk.center.keys), [RemoteNotifications.id(of: another)])
        desk.now += .seconds(1)
        await ring(terminal, saying: "又在等你")
        await ring(another, saying: "这个没看过")
        XCTAssertEqual(Set(desk.center.values.map(\.body)), ["又在等你", "终端响铃了"])
    }

    func testTheSwitchTurnsItOff() async {
        let terminal = makeTerminal()
        notifications.choices = notifications.choices.toggling(\.whenTerminalRings)
        XCTAssertEqual(desk.saved.map(\.whenTerminalRings), [false])
        await ring(terminal)
        XCTAssertEqual(desk.posted, [])
        notifications.choices = notifications.choices.toggling(\.whenTerminalRings)
        await ring(terminal)
        XCTAssertEqual(desk.posted.count, 1)
        XCTAssertEqual(desk.timesAsked + desk.bounces, 0)
    }

    /// 响铃和停下来各有各的开关。
    func testTheTwoTerminalSwitchesAreSeparate() async {
        let terminal = makeTerminal(), another = makeTerminal()
        notifications.choices = notifications.choices.toggling(\.whenTerminalRings)
        await ring(terminal)
        await stop(terminal)
        XCTAssertEqual(desk.posted.map(\.body), ["停下来了"])
        notifications.choices = notifications.choices.toggling(\.whenTerminalRings).toggling(\.whenTerminalStops)
        XCTAssertEqual(desk.saved.last, .init(whenTerminalStops: false))
        await stop(another)
        await ring(another)
        XCTAssertEqual(desk.posted.map(\.body), ["停下来了", "终端响铃了"])
    }

    /// 十秒里刚叫过，停下来的那句要等一等。等着的时候，关掉的是哪个开关，就作废哪一种。
    func testWhatIsWaitingFollowsItsOwnSwitch() async {
        for (choice, isSaid) in [(\NotificationChoices.whenTerminalRings, true), (\.whenTerminalStops, false)] {
            let terminal = makeTerminal(), before = desk.posted.count
            await ring(terminal)
            desk.now += .seconds(4)
            await stop(terminal)
            await pause(20)
            XCTAssertEqual(desk.posted.count, before + 1, "十秒里只叫一次")
            notifications.choices = notifications.choices.toggling(choice)
            desk.now += .seconds(6)
            if isSaid { await expect("补上停下来的那句") { desk.posted.last?.body == "停下来了" } } else { await pause(50) }
            XCTAssertEqual(desk.posted.count, before + (isSaid ? 2 : 1))
            notifications.choices = NotificationChoices()
        }
    }

    /// 上次关掉的是哪个，这次打开还是哪个。放在只有本进程看得到的那一层，不写进偏好设置，测完还原。
    func testEachSwitchIsRememberedUnderItsOwnName() {
        let settings = UserDefaults.standard, before = settings.volatileDomain(forName: UserDefaults.registrationDomain)
        defer { settings.setVolatileDomain(before, forName: UserDefaults.registrationDomain) }
        XCTAssertEqual(SystemNotifications.live.choices, .init())
        for (name, choices) in [("notifiesWhenTerminalRings", NotificationChoices(whenTerminalRings: false)), ("notifiesWhenTerminalStops", .init(whenTerminalStops: false)),
                                ("notifiesWhenFilesFinish", .init(whenFilesFinish: false))] {
            settings.setVolatileDomain(before.merging([name: false]) { $1 }, forName: UserDefaults.registrationDomain)
            XCTAssertEqual(SystemNotifications.live.choices, choices)
        }
    }

    /// ⌘T 开出来的标签页也一样。
    func testNewTabsRingToo() async {
        let tab = makeTerminal().makeTab()
        terminals.append(tab)
        tab.screen.feed(text: "\u{7}")
        await expect("弹一条") { desk.posted.map(\.id) == [RemoteNotifications.id(of: tab)] }
        XCTAssertNotEqual(RemoteNotifications.id(of: tab), RemoteNotifications.id(of: terminals[0]))
    }

    // MARK: 要权限

    /// 第一次真有话要说才问，只问一次。人答之前又响了，答应以后只弹最新的；这时已经看过的不再弹。
    func testPermissionIsAskedWhenThereIsSomethingToSay() async throws {
        let terminal = makeTerminal(), another = makeTerminal()
        notifications.windows = { [another] in another.window.map { [RemoteNotifications.id(of: another): $0] } ?? [:] }
        desk.permission = .notAsked
        XCTAssertEqual(desk.timesAsked, 0)
        notifications.terminalRang(terminal, saying: "第一句")
        await expect("问") { desk.timesAsked == 1 }
        XCTAssertEqual(desk.bounces, 0, "系统正问着，已经有人在叫他了")
        desk.now += .seconds(10)
        notifications.terminalRang(terminal, saying: "第二句")
        notifications.terminalRang(another, saying: "这个看过了")
        XCTAssertEqual(desk.bounces, 2, "一直没答的话，后来的也不能悄悄丢掉")
        try XCTUnwrap(another.window).becomeMain()
        let sending = notifications.sending
        desk.answer(true)
        await sending?.value
        XCTAssertEqual(desk.posted.map(\.body), ["第二句"])
        desk.now += .seconds(10)
        await ring(terminal, saying: "第三句")
        XCTAssertEqual(desk.posted.map(\.body), ["第二句", "第三句"])
        XCTAssertEqual(desk.timesAsked, 1)
        XCTAssertEqual(desk.bounces, 2)
    }

    /// 人不让弹，就只让程序坞的图标跳一下，再也不问。
    func testADeniedPermissionIsNotAskedAgain() async {
        let terminal = makeTerminal()
        desk.permission = .notAsked
        notifications.terminalRang(terminal, saying: "")
        await expect("问") { desk.timesAsked == 1 }
        let sending = notifications.sending
        desk.answer(false)
        await sending?.value
        XCTAssertEqual(desk.bounces, 1)
        for times in 2...4 {
            desk.now += .seconds(10)
            await ring(terminal)
            XCTAssertEqual(desk.bounces, times)
        }
        XCTAssertEqual(desk.timesAsked, 1)
        XCTAssertEqual(desk.posted, [])
        // 后来在系统设置里打开了，马上就算数。
        desk.permission = .granted
        desk.now += .seconds(10)
        await ring(terminal)
        XCTAssertEqual(desk.posted.count, 1)
        XCTAssertEqual(desk.bounces, 4)
    }

    // MARK: 点了去哪

    func testClickingBringsTheRightWindowBack() {
        let docked = DockedWindow(), plain = PlainWindow()
        notifications.windows = { ["terminal a": docked, "terminal b": plain] }
        desk.click("terminal a")
        XCTAssertEqual(docked.asked, ["从程序坞出来", "到最前面"])
        XCTAssertEqual(plain.asked, [])
        desk.click("terminal b")
        XCTAssertEqual(plain.asked, ["到最前面"])
        XCTAssertEqual(desk.activations, 2)
    }

    /// 窗口已经关了，或者点的是昨天的通知、应用刚因此打开：只把应用带到前面。
    func testClickingAnOldNotificationOnlyBringsTheApplication() {
        let window = DockedWindow()
        notifications.windows = { ["terminal a": window] }
        for id in ["terminal b", "", "files a", "\u{0}"] { desk.click(id) }
        XCTAssertEqual(desk.activations, 4)
        XCTAssertEqual(window.asked, [])
        // 一个窗口都没有的话，点了什么都没发生，像是坏了。
        var devicesShown = 0
        notifications.showDevicesIfNothingIsOpen = { devicesShown += 1 }
        desk.click("terminal b")
        XCTAssertEqual(devicesShown, 1)
        desk.click("terminal a")
        XCTAssertEqual(devicesShown, 1, "找得到窗口的，就回到那个窗口")
        // 一打开就有人点，什么都还没接上。
        let early = StandInNotifications(), justLaunched = RemoteNotifications(system: early.system)
        withExtendedLifetime(justLaunched) { early.click("terminal a") }
        XCTAssertEqual(early.activations, 1)
    }

    /// 缩在程序坞里的是整组标签页，显示着的那一页先出来，再换到响铃的那一页。
    func testClickingFindsATabInsideADockedGroup() throws {
        let front = DockedWindow(), behind = PlainWindow()
        front.tabbingMode = .preferred
        behind.tabbingMode = .preferred
        front.addTabbedWindow(behind, ordered: .above)
        front.tabGroup?.selectedWindow = front
        try XCTSkipUnless(behind.tabGroup?.selectedWindow === front, "没显示过的窗口，系统没有把它们编成一组")
        notifications.windows = { ["terminal b": behind] }
        desk.click("terminal b")
        XCTAssertEqual(front.asked, ["从程序坞出来"])
        XCTAssertEqual(behind.asked, ["到最前面"])
    }

    /// 应用是因为点了昨天的通知才打开的，就不自动去连。
    func testTheApplicationKnowsANotificationOpenedIt() {
        func isOpenedFromNotification(_ info: [AnyHashable: Any]?) -> Bool {
            ControllerApplication.isOpenedFromNotification(Notification(name: NSApplication.didFinishLaunchingNotification, userInfo: info))
        }
        XCTAssertFalse(isOpenedFromNotification(nil))
        XCTAssertFalse(isOpenedFromNotification([NSApplication.launchIsDefaultUserInfoKey: true]))
        XCTAssertTrue(isOpenedFromNotification([NSApplication.launchIsDefaultUserInfoKey: false, NSApplication.launchUserNotificationUserInfoKey: NSObject()]))
    }

    /// 没有应用包的进程一碰通知中心就崩。走完这些还没崩，就是没碰。
    func testOutsideAnApplicationTheSystemIsLeftAlone() async {
        let live = SystemNotifications.live
        live.listen { _ in }
        live.post(.init(id: "a", title: "b", body: "c"))
        live.withdraw("a")
        let permission = await live.permission(), isAllowed = await live.askPermission()
        XCTAssertEqual(permission, .denied)
        XCTAssertFalse(isAllowed)
    }

    // MARK: 文件传完了

    private func transfer(_ state: FilePanelModel.Transfer.State = .finished, skipped: Int = 0) -> FilePanelModel.Transfer {
        .init(name: "录屏.mov", direction: .toHost, state: state, skipped: Array(repeating: "~/录屏.mov：没有权限", count: skipped))
    }

    private func end(_ transfer: FilePanelModel.Transfer, sent: Int = 3, after seconds: Double = 10) async {
        notifications.filesEnded(transfer, sent: sent, since: desk.now - .seconds(seconds), with: terminalDevice(0x0A), named: "书房的 Mac mini")
        await notifications.sending?.value
    }

    func testFinishedFilesAreAnnouncedOnlyToSomeoneElsewhere() async {
        await end(transfer(), after: 9.9)
        desk.isAppInFront = true
        await end(transfer())
        desk.isAppInFront = false
        notifications.choices = notifications.choices.toggling(\.whenFilesFinish)
        await end(transfer())
        XCTAssertEqual(desk.posted, [], "很快就传完、人就在跟前、关掉了开关")
        notifications.choices = notifications.choices.toggling(\.whenFilesFinish)
        await end(transfer())
        XCTAssertEqual(desk.posted, [.init(id: RemoteNotifications.filesID(of: terminalDevice(0x0A)), title: "书房的 Mac mini", body: "传完了 3 个文件")])
    }

    func testTheFileNotificationTellsTheTruth() async {
        for (transfer, sent, words) in [
            (transfer(), 1, "传完了 1 个文件"), (transfer(), 0, "传完了"),
            (transfer(skipped: 1), 2, "传完了 2 个文件，有 1 个没传成"),
            (transfer(.failed(reason: "没有权限"), skipped: 1), 0, "有 1 个文件没传成"),
            (transfer(.failed(reason: "一项都没有传成"), skipped: 4), 0, "有 4 个文件没传成"),
            // 半路停下的，传了几个说不准。
            (transfer(.failed(reason: "那台 Mac 的磁盘\n满了\u{202e}")), 0, "有文件没传成：那台 Mac 的磁盘满了")
        ] {
            await end(transfer, sent: sent)
            XCTAssertEqual(desk.posted.last?.body, words)
        }
    }
}

/// 开着的窗口。只记下要它做什么，不会真的显示出来。
private final class PlainWindow: NSWindow {
    private(set) var asked: [String] = []

    init() { super.init(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: true) }

    override func deminiaturize(_ sender: Any?) { asked.append("从程序坞出来") }
    override func makeKeyAndOrderFront(_ sender: Any?) { asked.append("到最前面") }
}

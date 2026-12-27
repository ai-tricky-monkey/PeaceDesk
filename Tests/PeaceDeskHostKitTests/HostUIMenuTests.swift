import AppKit
import PeaceDeskCore
import XCTest
@testable import PeaceDeskHostKit

@MainActor final class HostUIMenuTests: XCTestCase {
    private let log = ActionLog()
    private var opened: [HostPage] = []
    private var clock = Sample.now

    // 有了应用对象，菜单开着时用的运行循环模式才算进「通用模式」。
    override class func setUp() { _ = MainActor.assumeIsolated { NSApplication.shared } }

    private func menu(_ change: (HostModel) -> Void = { _ in }) -> (HostMenu, HostModel) {
        let model = log.model(change)
        let menu = HostMenu(model: model, now: { [unowned self] in clock }) { [unowned self] in opened.append($0) }
        menu.menuNeedsUpdate(menu.menu)
        return (menu, model)
    }

    // MARK: 顶部的一句话

    func testHeaderNamesTheControllerAndForHowLong() {
        let (menu, _) = menu { $0.controller = Sample.controller(now: clock) }
        XCTAssertEqual(menu.header.title, "「随身的 MacBook Pro」正在控制")
        XCTAssertEqual(menu.header.subtitle, "已 12 分钟")
    }

    /// 时钟往回调过时，开始时间可能在将来。
    func testDurationReadsNaturallyAtEveryLength() {
        let start = Sample.now, controller = ActiveController(name: "x", address: "y", since: start)
        for (seconds, text) in [(-90.0, "不到 1 分钟"), (59, "不到 1 分钟"), (60, "已 1 分钟"), (3_599, "已 59 分钟"), (3_600, "已 1 小时"), (3_900, "已 1 小时 5 分钟"),
                                (86_400, "已 1 天"), (100_000, "已 1 天 3 小时")] {
            XCTAssertEqual(controller.duration(at: start.addingTimeInterval(seconds)), text)
        }
    }

    func testVeryLongDeviceNameDoesNotStretchTheMenu() {
        let name = String(repeating: "很长的设备名", count: 10)
        let (menu, _) = menu { $0.controller = ActiveController(name: name, address: "192.0.2.24", since: .now) }
        XCTAssertLessThan(menu.header.title.count, 40)
        XCTAssertTrue(menu.header.toolTip?.contains(name) == true, "悬停要能看到全名")
    }

    /// 名字是对方自己报的，换行和改变文字方向的字符能在菜单和确认框里伪造别的内容。
    func testNameFromTheOtherSideCannotForgeOrFlood() {
        XCTAssertEqual("随身的\nMac\u{202E}\u{7}".asName(), "随身的Mac")
        let flood = "e" + String(repeating: "\u{301}", count: 100_000)
        XCTAssertLessThanOrEqual(flood.asName().unicodeScalars.count, 200, "看着是一个字，其实有十万个音调符号")
        XCTAssertEqual(String(repeating: "长", count: 100).asName(upTo: 5), "长长长长…")
        let device = PairedDevice(id: Sample.id(3), name: "x\n已取消配对", pairedAt: Sample.now)
        XCTAssertFalse(Confirmation.removing(device).title.contains("\n"))
        XCTAssertFalse(HostStanding.controlled(ActiveController(name: device.name, address: "", since: Sample.now)).title.contains("\n"))
    }

    func testHeaderSaysWhatIsWrong() {
        XCTAssertEqual(menu().0.header.title, "可以连接")
        XCTAssertNil(menu().0.header.subtitle, "一切正常时不多说")
        XCTAssertEqual(menu { $0.isAccepting = false }.0.header.title, "没人能连进来：已停止接受连接")
        XCTAssertEqual(menu { $0.devices = [] }.0.header.title, "还没有配对的 Mac")
        let (troubled, _) = menu { $0.problems = [.soundFailed, .screenRecordingDenied] }
        XCTAssertEqual(troubled.header.title, "能连上，但看不到画面：还没给录屏授权", "先说最要紧的")
        XCTAssertEqual(troubled.header.subtitle, "有 2 件事要处理")
        XCTAssertEqual(menu { $0.checks = Sample.checks(Sample.openLaptop) }.0.header.title, "现在能连，但合上盖子就断")
        XCTAssertNil(menu { $0.checks = Sample.checks { $0.isScreenSharingListening = false } }.0.header.subtitle, "不急的不在这里说")
    }

    /// 没给录屏授权时，配对过的照样连得进来，能传文件、开终端。说「没人能连进来」，人会以为门关着。
    func testOnlyAClosedDoorIsCalledClosed() {
        let standings: [HostStanding] = HostProblem.allCases.map(HostStanding.troubled) + [.controlled(Sample.controller()), .unpaired, .limited(caveat: "重启以后就断"), .ready]
        for standing in standings { XCTAssertFalse(standing.title.contains("没人能连进来"), standing.title) }
        for standing in [HostStanding.stopped, .notListening(reason: ""), .offline] { XCTAssertTrue(standing.title.contains("没人能连进来"), standing.title) }
    }

    /// 被控制时出了问题，也要在菜单里看得到。
    func testHeaderKeepsShowingTheControllerWhenSomethingIsWrong() {
        let (menu, _) = menu { model in
            model.controller = Sample.controller(now: clock)
            model.problems = [.accessibilityDenied]
        }
        XCTAssertTrue(menu.header.title.hasSuffix("正在控制"))
        XCTAssertEqual(menu.header.subtitle, "已 12 分钟 · 有 1 件事要处理")
    }

    // MARK: 动作

    func testTheMenuHoldsOnlyWhatIsNeeded() {
        func titles(_ menu: HostMenu) -> [String] { menu.menu.items.filter { !$0.isHidden && !$0.isSeparatorItem }.map(\.title) }
        XCTAssertEqual(titles(menu().0), ["可以连接", "停止接受连接", "配对新的 Mac…", "在这里接着用远程终端", "打开 PeaceDeskHost", "卸载 PeaceDeskHost…", "退出 PeaceDeskHost"])
        XCTAssertEqual(titles(menu { $0.controller = Sample.controller() }.0),
                       ["「随身的 MacBook Pro」正在控制", "断开", "停止接受连接", "配对新的 Mac…", "在这里接着用远程终端", "打开 PeaceDeskHost", "卸载 PeaceDeskHost…", "退出 PeaceDeskHost"])
    }

    func testEveryItemTriggersItsOwnAction() {
        let (menu, _) = menu { $0.controller = Sample.controller() }
        for title in ["断开", "停止接受连接", "退出 PeaceDeskHost"] { menu.click(title) }
        XCTAssertEqual(log.actions, [.disconnectController, .stopAccepting, .quit])
        XCTAssertEqual(opened, [])
        menu.click("打开 PeaceDeskHost")
        menu.click(menu.header.title)
        XCTAssertEqual(opened, [.home, .home])
    }

    /// 从外面控制着的时候点了卸载，人就把自己关在门外了：那台上再没有东西可连。
    func testUninstallingWaitsUntilNobodyIsConnected() throws {
        let (menu, model) = menu { $0.controller = Sample.controller() }, uninstall = try XCTUnwrap(menu.menu.item(withTitle: "卸载 PeaceDeskHost…"))
        XCTAssertFalse(uninstall.isEnabled)
        XCTAssertEqual(uninstall.toolTip, "断开以后，到这台 Mac 前面再卸载")
        model.controller = nil
        menu.refresh()
        XCTAssertTrue(uninstall.isEnabled, "菜单开着的时候断开了，马上就能点")
        XCTAssertNil(uninstall.toolTip)
        menu.click("卸载 PeaceDeskHost…")
        XCTAssertEqual(log.actions, [.uninstall])
    }

    /// 想点「退出」时手一滑，不能点到「卸载」。
    func testUninstallingIsNotRightNextToQuitting() throws {
        let (menu, _) = menu(), titles = menu.menu.items.map { $0.isSeparatorItem ? "" : $0.title }, quit = try XCTUnwrap(titles.firstIndex(of: "退出 PeaceDeskHost"))
        XCTAssertEqual(titles[quit - 1], "")
        XCTAssertEqual(titles[quit - 2], "卸载 PeaceDeskHost…")
        menu.click("卸载 PeaceDeskHost…")
        XCTAssertEqual(log.actions, [.uninstall])
    }

    func testStoppedMenuOffersToResume() {
        let (menu, model) = menu()
        model.isAccepting = false
        menu.menuNeedsUpdate(menu.menu)
        XCTAssertNil(menu.menu.item(withTitle: "停止接受连接"))
        menu.click("恢复接受连接")
        XCTAssertEqual(log.actions, [.resumeAccepting])
    }

    /// 点菜单就开始配对，不用到窗口里再点一次；已经在配对时只把窗口带出来，不能把另一台上刚看到的数字作废。
    func testPairingStartsOnlyWhenNoneIsRunning() {
        for state in [HostPairing.closed, .nobodyCame, .failed(reason: "超时"), .paired(deviceName: "x")] {
            log.actions = []
            menu { $0.pairing = state }.0.click("配对新的 Mac…")
            XCTAssertEqual(log.actions, [.openPairing])
        }
        for state in [HostPairing.waiting(until: .now), .comparing(code: "123456", deviceName: "x"), .waitingForOther(deviceName: "x")] {
            log.actions = []
            menu { $0.pairing = state }.0.click("配对新的 Mac…")
            XCTAssertEqual(log.actions, [])
        }
        XCTAssertEqual(opened, Array(repeating: .pairing, count: 7))
    }

    // MARK: 在这里接着用远程终端

    private func terminal(_ number: Int, of mac: PairedDevice = Sample.laptop, idleFor seconds: TimeInterval? = 720) -> RunningTerminal {
        RunningTerminal(device: mac.id, number: number, lastUsedAt: seconds.map { clock.addingTimeInterval(-$0) }, session: .screen(name: "\(number)"))
    }

    func testThereMustBeATerminalToContinue() throws {
        // 刚取消配对的那台，它的终端正在结束。
        for terminals in [[], [terminal(1, of: Sample.air)]] {
            let item = try XCTUnwrap(menu { $0.terminals = terminals }.0.menu.item(withTitle: "在这里接着用远程终端"))
            XCTAssertFalse(item.isEnabled)
            XCTAssertNil(item.subtitle)
            XCTAssertNil(item.submenu)
        }
    }

    /// 只有一个就不用再挑，点一下就接。
    func testTheOnlyTerminalIsOneClickAway() {
        let only = terminal(1), (menu, _) = menu { $0.terminals = [only] }
        XCTAssertEqual(menu.menu.item(withTitle: "在这里接着用远程终端")?.subtitle, "「随身的 MacBook Pro」的终端 1 · 12 分钟没动")
        menu.click("在这里接着用远程终端")
        XCTAssertEqual(log.actions, [.continueTerminal(only)])
    }

    /// 有好几个就列出来，说清是哪台 Mac 开的、多久没动。开着的时候不增不减，正要点的那一项不会换成别的。
    func testSeveralTerminalsAreListedAndStayPutWhileOpen() throws {
        let terminals = [terminal(1), terminal(2, idleFor: nil), terminal(1, of: Sample.long, idleFor: 3)]
        let (menu, model) = menu {
            $0.devices = [Sample.laptop, Sample.long]
            $0.terminals = terminals
        }
        let item = try XCTUnwrap(menu.menu.item(withTitle: "在这里接着用远程终端")), list = try XCTUnwrap(item.submenu)
        XCTAssertTrue(item.isEnabled)
        XCTAssertNil(item.subtitle)
        XCTAssertEqual(list.items.map(\.title), ["「随身的 MacBook Pro」的终端 1", "「随身的 MacBook Pro」的终端 2", "「\(Sample.long.name.asName(upTo: 20))」的终端 1"])
        XCTAssertEqual(list.items.map(\.subtitle), ["12 分钟没动", nil, "刚刚用过"], "查不出来就不说")
        XCTAssertEqual(list.items.last?.toolTip, Sample.long.name, "悬停要能看到全名")

        menu.menuWillOpen(menu.menu)
        (model.terminals, model.isAccepting) = ([], false)
        track(for: 3) { menu.menu.item(withTitle: "恢复接受连接") != nil }
        XCTAssertNotNil(menu.menu.item(withTitle: "恢复接受连接"), "别的照常更新")
        XCTAssertIdentical(item.submenu, list)
        XCTAssertTrue(item.isEnabled)
        for item in list.items { _ = try XCTUnwrap(item.target).perform(XCTUnwrap(item.action), with: item) }
        XCTAssertEqual(log.actions, [.lookForTerminals] + terminals.map(HostAction.continueTerminal))
        menu.menuDidClose(menu.menu)

        // 下次打开才变。
        model.terminals = [terminals[1]]
        menu.menuNeedsUpdate(menu.menu)
        XCTAssertNil(item.submenu)
        menu.click("在这里接着用远程终端")
        XCTAssertEqual(log.actions.last, .continueTerminal(terminals[1]))
    }

    /// 时钟往回调过时，最后一次用它的时间可能在将来。
    func testIdleTimeReadsNaturallyAtEveryLength() {
        for (seconds, text) in [(-90.0, "刚刚用过"), (59, "刚刚用过"), (60, "1 分钟没动"), (3_599, "59 分钟没动"), (3_600, "1 小时没动"), (86_399, "23 小时没动"), (86_400, "1 天没动"), (34_560_000, "400 天没动")] {
            XCTAssertEqual(terminal(1, idleFor: seconds).idle(at: clock), text)
        }
    }

    // MARK: 开着的时候

    /// 菜单开着时运行循环在另一种模式里，普通的定时器不走。
    func testOpenMenuKeepsUpdating() {
        let (menu, model) = menu { $0.controller = Sample.controller(now: clock) }
        let disconnect = menu.menu.item(withTitle: "断开"), count = menu.menu.numberOfItems
        menu.menuWillOpen(menu.menu)
        clock += 60
        track(for: 3) { menu.header.subtitle == "已 13 分钟" }
        XCTAssertEqual(menu.header.subtitle, "已 13 分钟")

        // 那台 Mac 自己断开了：每一项都留在原位，否则正要点「断开」的人会点到「停止接受连接」，把自己关在外面。
        model.controller = nil
        menu.refresh()
        XCTAssertEqual(menu.header.title, "可以连接")
        XCTAssertEqual(disconnect?.isEnabled, false)
        XCTAssertFalse(disconnect?.isHidden ?? true)
        XCTAssertEqual(menu.menu.numberOfItems, count)

        menu.menuDidClose(menu.menu)
        model.isAccepting = false
        track(for: 1.2) { menu.header.title != "可以连接" }
        XCTAssertEqual(menu.header.title, "可以连接", "关上以后不再空转")
    }

    /// 像菜单开着时那样转运行循环。
    private func track(for seconds: Double, until isDone: () -> Bool) {
        let end = Date.now.addingTimeInterval(seconds)
        while Date.now < end, !isDone() { RunLoop.main.run(mode: .eventTracking, before: .now.addingTimeInterval(0.05)) }
    }

    // MARK: 图标

    func testIconTellsTheThreeStatesApart() {
        let button = NSButton()
        func icon(_ change: (HostModel) -> Void = { _ in }) -> NSImage {
            HostStatusIcon.show(log.model(change), on: button)
            return button.image!
        }
        let idle = icon(), controlled = icon { $0.controller = Sample.controller() }, stopped = icon { $0.isAccepting = false }, troubled = icon { $0.problems = [.noDisplay] }
        XCTAssertEqual(button.accessibilityLabel(), "PeaceDeskHost：能连上，但看不到画面 · 有 1 件事要处理")
        XCTAssertTrue(idle.isTemplate && stopped.isTemplate && troubled.isTemplate, "跟着菜单栏变黑白")
        XCTAssertFalse(controlled.isTemplate, "红点不能被菜单栏染成黑白")
        XCTAssertEqual(Set([idle, controlled, stopped, troubled].map { $0.tiffRepresentation! }).count, 4)
        XCTAssertEqual(icon { ($0.problems, $0.controlsOnlyChosenApps) = ([.accessibilityDenied], true) }.tiffRepresentation, troubled.tiffRepresentation, "从外面几乎动不了，不能是平时的样子")
        _ = icon { $0.controller = Sample.controller() }
        XCTAssertEqual(button.toolTip, "PeaceDeskHost：「随身的 MacBook Pro」正在控制")
        XCTAssertEqual(button.accessibilityLabel(), button.toolTip)
    }

    /// 首页的圆点是橙的，图标就带叹号，悬停和菜单第二行就说有几件。以前没接电源时圆点是橙的，图标却还是平时的样子。
    func testTheDotTheIconAndTheMenuAgree() {
        let unplugged = HostSurroundings(power: .init(isOnAC: false, batteryPercent: 40)), button = NSButton()
        let states: [(name: String, needsAttention: Bool, issues: Int, change: (HostModel) -> Void)] = [
            ("什么问题都没有", false, 0, { _ in }),
            ("开着盖子的笔记本", false, 0, { $0.checks = Sample.checks(Sample.openLaptop) }),
            ("没试过锁屏", false, 0, { $0.isBlankWhenLocked = nil }),
            ("只有不急的", false, 0, { $0.checks = Sample.checks { ($0.isScreenSharingListening, $0.isFileVaultOn) = (false, false) } }),
            ("没有接电源", true, 1, { $0.checks = Sample.checks(unplugged) }),
            ("锁屏后看不到画面", true, 1, { $0.checks = [.blankWhenLocked()] + Sample.checks() }),
            ("硬盘就要写满", true, 1, { $0.checks = Sample.checks { $0.freeDiskBytes = 1 } }),
            ("没有录屏授权", true, 1, { $0.problems = [.screenRecordingDenied] }),
            ("还没有配对", true, 0, { $0.devices = [] }),
            ("没有网络", true, 0, { $0.addresses = [] }),
        ]
        HostStatusIcon.show(log.model(), on: button)
        let idle = button.image?.tiffRepresentation
        for (name, needsAttention, issues, change) in states {
            let model = log.model(change)
            HostStatusIcon.show(model, on: button)
            XCTAssertEqual(model.needsAttention, needsAttention, name)
            XCTAssertEqual(button.image?.tiffRepresentation != idle, needsAttention, name)
            XCTAssertEqual(model.issues.count, issues, name)
            XCTAssertEqual(button.toolTip?.hasSuffix(" · 有 \(issues) 件事要处理"), issues > 0, name)
            XCTAssertEqual(menu(change).0.header.subtitle, issues > 0 ? "有 \(issues) 件事要处理" : nil, name)
        }
    }

    /// 有人连进来，不点开菜单也要看得出来；走了也要马上变回来。
    func testIconFollowsTheModelByItself() {
        let model = log.model(), button = NSButton()
        HostStatusIcon.follow(model, on: button)
        XCTAssertEqual(button.toolTip, "PeaceDeskHost：可以连接")
        for (controller, tip) in [(Sample.controller(), "PeaceDeskHost：「随身的 MacBook Pro」正在控制"), (nil, "PeaceDeskHost：可以连接")] {
            model.controller = controller
            track(for: 1) { button.toolTip == tip }
            XCTAssertEqual(button.toolTip, tip)
        }
    }

    func testStandingPutsWhatMattersMostFirst() {
        func standing(_ change: (HostModel) -> Void) -> HostStanding { HostStanding(log.model(change)) }
        let controller = Sample.controller()
        XCTAssertEqual(standing { _ in }, .ready)
        XCTAssertEqual(standing { $0.devices = [] }, .unpaired)
        XCTAssertEqual(standing { $0.devices = []; $0.problems = [.noDisplay] }, .troubled(.noDisplay))
        XCTAssertEqual(standing { $0.problems = [.noDisplay]; $0.isAccepting = false }, .stopped)
        XCTAssertEqual(standing { $0.problems = [.noDisplay]; $0.controller = controller }, .controlled(controller))
        XCTAssertEqual(standing { $0.problems = [.soundFailed, .lockFailed] }, .troubled(.lockFailed))
        XCTAssertEqual(standing { $0.listeningFailure = "端口被占用"; $0.addresses = [] }, .notListening(reason: "端口被占用"))
        XCTAssertEqual(standing { $0.listeningFailure = "端口被占用"; $0.isAccepting = false }, .stopped)
        XCTAssertEqual(standing { $0.listeningFailure = "端口被占用"; $0.problems = [.lockFailed] }, .troubled(.lockFailed))
        XCTAssertEqual(standing { $0.problems = [.noDisplay]; $0.addresses = [] }, .offline, "没有网络时谁也连不上，画面好不好都不重要")
        XCTAssertEqual(standing { $0.problems = [.lockFailed]; $0.addresses = [] }, .troubled(.lockFailed), "断网时正好没锁上，桌面敞着更要紧")
        XCTAssertEqual(standing { ($0.problems, $0.controlsOnlyChosenApps) = ([.soundFailed, .accessibilityDenied], true) }, .controlsOnlyChosenApps)
        XCTAssertEqual(standing { ($0.problems, $0.controlsOnlyChosenApps) = ([.noDisplay, .accessibilityDenied], true) }, .troubled(.noDisplay), "看不到画面更要紧")
        let limited = Sample.checks(Sample.openLaptop)
        XCTAssertEqual(standing { $0.checks = limited }, .limited(caveat: "合上盖子就断"))
        XCTAssertEqual(standing { $0.checks = limited; $0.problems = [.soundFailed] }, .troubled(.soundFailed))
        XCTAssertEqual(standing { $0.checks = limited; $0.devices = [] }, .unpaired, "还没有谁能连，说不上断")
        var both = Sample.openLaptop
        both.power = .init(isOnAC: false, batteryPercent: 40)
        XCTAssertEqual(standing { $0.checks = Sample.checks(both, launchAgent: .notLoaded) }, .limited(caveat: "电池用完就断"), "先说最快发生的")
    }

    func testEveryProblemIsExplained() {
        XCTAssertEqual(Set(HostProblem.byImportance), Set(HostProblem.allCases))
        for (version, isLimited) in Sample.systems.map({ ($0, false) }) + [(Sample.macOS(27, 3), true)] {
            for problem in HostProblem.allCases {
                let model = log.model { ($0.problems, $0.systemVersion, $0.controlsOnlyChosenApps) = ([problem], version, isLimited) }, check = problem.check(in: model)
                for text in [HostStanding(model).title, check.title, check.detail] {
                    XCTAssertFalse(text.isEmpty)
                    XCTAssertNil(Sample.ourOwnWords(text).range(of: Sample.unwantedWords, options: .regularExpression), text)
                }
            }
        }
    }
}

private extension HostMenu {
    /// 直接调用菜单项的动作，不弹出菜单。
    func click(_ title: String, file: StaticString = #filePath, line: UInt = #line) {
        guard let item = menu.item(withTitle: title), item.isEnabled, !item.isHidden, let target = item.target, let action = item.action else {
            return XCTFail("「\(title)」点不了", file: file, line: line)
        }
        _ = target.perform(action, with: item)
    }
}

import AppKit
import PeaceDeskCore
import PeaceDeskLink
import SwiftUI
import XCTest
@testable import PeaceDeskControlKit

/// 「我的 Mac」窗口：每台的状态和按钮、配对、几张小窗口、窗口自己。
@MainActor final class ControllerUIMainWindowTests: XCTestCase {
    private let did = Recorder<ControllerAction>()
    private let study = SavedHost.sample(1, "书房的 Mac mini", addresses: ["100.64.0.12"], lastAddress: "192.0.2.10", minutesAgo: 90)
    private let livingRoom = SavedHost.sample(2, "客厅的 MacBook Air")
    private let bedroom = NearbyHost(id: .sample(9), name: "卧室的 iMac"), kitchen = NearbyHost(id: .sample(8), name: "厨房的 iMac")

    private var controllers: [ControllerWindowController] = []

    override func setUp() async throws { Offscreen.prepare() }
    override func tearDown() async throws { controllers = [] }

    private func makeModel(hosts: [SavedHost] = [], nearby: [NearbyHost] = []) -> ControllerModel {
        let model = ControllerModel { [did] in did.record($0) }
        model.hosts = hosts
        model.nearby = nearby
        return model
    }

    private func show(_ state: DevicesWindowState) -> Offscreen { Offscreen(ControllerView(state: state), width: 520, height: 600) }
    private func show(_ model: ControllerModel) -> Offscreen { show(DevicesWindowState(model: model)) }
    private func pressReturn(_ screen: Offscreen) { _ = screen.window.performKeyEquivalent(with: .pressing("\r", code: 36, in: screen.window)) }

    private func session(_ phase: ConnectionPhase) -> RemoteSessionModel {
        let session = RemoteSessionModel(id: study.id, hostName: study.name)
        session.phase = phase
        return session
    }

    // MARK: 每台的状态

    /// 只有这几种说法。绿点只给试过或者看得到的，不知道就是灰点。
    func testEachStateHasItsOwnWordsAndDot() {
        func standing(isNearby: Bool = false, reach: HostReach? = nil, phase: ConnectionPhase? = nil, host: SavedHost? = nil) -> HostStanding {
            HostStanding(host ?? study, session: phase.map(session), isNearby: isNearby, reach: reach)
        }
        func expect(_ standing: HostStanding, _ dot: HostStanding.Dot, _ text: String, _ step: HostStanding.Step = .connect, line: UInt = #line) {
            XCTAssertEqual(standing.dot, dot, line: line)
            XCTAssertEqual(standing.text, text, line: line)
            XCTAssertEqual(standing.step, step, line: line)
        }
        expect(standing(isNearby: true), .good, "可以连接")
        expect(standing(isNearby: true, reach: .silent), .good, "可以连接")
        expect(standing(reach: .reachable), .good, "可以连接，走私有网络")
        expect(standing(reach: .silent), .unknown, "现在连不上 · 上次连接 \(Wording.moment(study.lastConnectedAt!))")
        expect(standing(reach: .silent, host: livingRoom), .unknown, "现在连不上")
        expect(standing(reach: .hostNotRunning), .attention, "它开着，但 PeaceDeskHost 没接受连接")
        // 还没试出结果，也没什么可试的，只说知道的。
        expect(standing(reach: .trying), .unknown, "上次连接 \(Wording.moment(study.lastConnectedAt!))")
        expect(standing(), .unknown, "上次连接 \(Wording.moment(study.lastConnectedAt!))")
        expect(standing(host: livingRoom), .unknown, "还没连过")
        // 窗口开着。没连上之前不给绿点。
        expect(standing(phase: .connected), .good, "正在使用", .returnToWindow)
        expect(standing(phase: .connecting), .unknown, "正在连接", .returnToWindow)
        expect(standing(isNearby: true, phase: .reconnecting(since: .now)), .unknown, "断线了，正在重连", .returnToWindow)
        // 断了以后窗口可能还开着说明原因，这里要能重新连。
        expect(standing(isNearby: true, phase: .ended(.unreachable)), .good, "可以连接")
        // 那台 Mac 不认这边了，再点「连接」永远是被拒绝。
        expect(standing(isNearby: true, phase: .ended(.refused)), .attention, "要重新配对", .pairAgain)
        expect(standing(phase: .ended(.byHost(.unpaired))), .attention, "要重新配对", .pairAgain)
        // 说明原因的窗口关了也记得，不能又变回绿点。
        var forgotten = study
        forgotten.needsPairing = true
        expect(standing(isNearby: true, host: forgotten), .attention, "要重新配对", .pairAgain)
        expect(standing(reach: .reachable, phase: .ended(.unreachable), host: forgotten), .attention, "要重新配对", .pairAgain)
        expect(standing(phase: .connecting, host: forgotten), .unknown, "正在连接", .returnToWindow)
    }

    func testTheButtonConnectsOrGoesBackToTheOpenWindow() {
        let model = makeModel(hosts: [study], nearby: [NearbyHost(id: study.id, name: study.name)]), screen = show(model)
        XCTAssertTrue(screen.says("书房的 Mac mini"))
        XCTAssertTrue(screen.says("可以连接"))
        screen.press("连接")
        XCTAssertEqual(did.take(), [.connect(study.id)])
        model.sessions = [study.id: session(.connected)]
        screen.settle()
        XCTAssertTrue(screen.says("正在使用"))
        XCTAssertFalse(screen.buttonNames.contains("连接"))
        screen.press("回到窗口")
        XCTAssertEqual(did.take(), [.showWindow(study.id)])
    }

    /// 那台 Mac 把这次配对删了。它已经在名单里，不会出现在「附近的 Mac」，这里不给「配对」人就卡住了。
    func testAMacThatForgotUsCanBePairedAgain() {
        let model = makeModel(hosts: [study], nearby: [NearbyHost(id: study.id, name: study.name)])
        model.sessions = [study.id: session(.ended(.refused))]
        let near = show(model)
        near.press("配对")
        XCTAssertEqual(did.take(), [.startPairingNearby(study.id)])
        // 不在附近，就用知道的地址。
        model.nearby = []
        let state = DevicesWindowState(model: model), far = show(state)
        far.press("配对")
        XCTAssertEqual(did.take(), [])
        XCTAssertEqual(state.page, .pairing)
        XCTAssertFalse(state.typedAddress.isEmpty)
    }

    /// 回车对着最近连过的那台。手快按两下，也不会连上别的。
    func testReturnGoesToTheMacUsedLast() {
        let model = makeModel(hosts: [livingRoom, study], nearby: [bedroom]), screen = show(model)
        pressReturn(screen)
        XCTAssertEqual(did.take(), [.connect(study.id)])
        model.sessions = [study.id: session(.connecting)]
        screen.settle()
        pressReturn(screen)
        XCTAssertEqual(did.take(), [.showWindow(study.id)])
    }

    /// 地址是给机器用的。平时看不到，鼠标停在那台上才有。
    func testAddressesStayOutOfSight() {
        var host = study
        host.learnedAddresses = ["100.64.0.12", "100.64.0.77"]
        let screen = show(makeModel(hosts: [host]))
        XCTAssertFalse(screen.texts.contains { $0.contains("192.0.2.10") || $0.contains("100.64") }, "\(screen.texts)")
        XCTAssertTrue(screen.elements.contains { $0.help == "192.0.2.10\n100.64.0.12\n100.64.0.77" }, "\(screen.elements.map(\.help))")
    }

    /// 对方报来的名字不可信：换行、改变文字方向的字符和超长内容都不能弄乱窗口。
    func testStrangeNamesAreTamed() {
        XCTAssertEqual("一\n二\u{202E}三\u{0}".asLabel, "一二三")
        XCTAssertEqual("👨‍👩‍👧 的 Mac".asLabel, "👨‍👩‍👧 的 Mac")
        XCTAssertLessThan(("a" + String(repeating: "\u{0301}", count: 1_000_000)).asLabel.unicodeScalars.count, 300)
        var host = SavedHost.sample(1, String(repeating: "很长的名字", count: 20_000))
        (host.macModel, host.learnedAddresses) = (String(repeating: "Mac", count: 50_000), Array(repeating: String(repeating: "1", count: 10_000), count: 1_000))
        let model = makeModel(hosts: [host]), controller = ControllerWindowController(model: model), screen = Offscreen(controller.window!)
        XCTAssertTrue(screen.buttonNames.contains("连接"))
        XCTAssertEqual(controller.window!.frame.size, NSSize(width: 420, height: 420))
    }

    /// 不知道确切机型时画个灰的轮廓，照名字来：「书房的 Mac mini」画成一体机，人会以为找错了。
    func testTheOutlineFollowsTheName() {
        for (name, symbol) in [("书房的 Mac mini", "macmini"), ("客厅的 MacBook Pro", "laptopcomputer"), ("工作室的 mac studio", "macstudio"), ("Mac Pro", "macpro.gen3"),
                               ("卧室的 iMac", "desktopcomputer"), ("iMac Pro", "desktopcomputer"), ("study-mac-mini.local", "macmini"), ("192.0.2.10", "desktopcomputer")] {
            XCTAssertEqual(MacPicture(name: name, size: 56).outline, symbol, name)
            XCTAssertNotNil(NSImage(systemSymbolName: symbol, accessibilityDescription: nil), "系统里没有 \(symbol)，画出来是空白")
        }
        XCTAssertEqual(MacPicture(macModel: "Macmini9,1", name: "demo", size: 56).outline, "macmini", "名字里看不出来，就看型号")
    }

    // MARK: 「⋯」

    private func menu(_ state: DevicesWindowState, _ host: SavedHost) -> Offscreen { Offscreen(VStack { HostMenu(host: host, state: state) }, width: 260) }
    private func menuItems(_ menu: Offscreen) -> [String] { menu.elements.filter { ["AXButton", "AXCheckBox"].contains($0.role) }.map(\.label) }

    /// 重新配对要两台 Mac 前都有人。被拒可能只是一时的，人在外面时得能直接再试，不能只剩「配对」。
    func testAMacThatForgotUsCanStillBeTried() {
        var forgotten = study
        forgotten.needsPairing = true
        let menu = menu(DevicesWindowState(model: makeModel(hosts: [forgotten])), forgotten)
        menu.press("再连一次")
        XCTAssertEqual(did.take(), [.connect(study.id)])
    }

    func testMoreMenuHasEverythingInOrder() {
        var known = study
        known.terminal = TerminalAccess(userName: "demo", hostKeys: [], isRemoteLoginOn: true, isKeyAuthorized: true)
        let model = makeModel(hosts: [known]), state = DevicesWindowState(model: model), menu = menu(state, known)
        // 「拷贝快捷网址」后面跟着一行说明。
        XCTAssertEqual(menuItems(menu).map { $0.hasPrefix("拷贝快捷网址") ? "拷贝快捷网址" : $0 }, ["打开终端", "打开屏幕共享", "改名…", "地址…", "打开应用就连接", "拷贝快捷网址", "连不上时的办法…", "删除…"])
        menu.press("打开终端")
        _ = menu.elements.first { $0.label == "打开应用就连接" }?.press()
        XCTAssertEqual(did.take(), [.openTerminal(known.id), .setConnectsOnLaunch(false)])
        for (name, sheet) in [("改名…", HostSheet.rename(known.id)), ("地址…", .addresses(known.id)), ("连不上时的办法…", .emergency(known.id)), ("删除…", .remove(known.id))] {
            menu.press(name)
            XCTAssertEqual(state.sheet, sheet)
        }
    }

    /// 没连上过就不知道用哪个用户名登录，点了也打不开。有好几台时，打开应用不会替人挑。
    func testMenuItemsThatCannotWorkAreNotOffered() throws {
        let model = makeModel(hosts: [study, livingRoom]), menu = menu(DevicesWindowState(model: model), study)
        XCTAssertFalse(menuItems(menu).contains("打开应用就连接"))
        let terminal = try XCTUnwrap(menu.buttons.first { $0.label.contains("打开终端") })
        XCTAssertFalse(terminal.isEnabled)
        XCTAssertTrue(terminal.label.contains("先连接一次"))
    }

    // MARK: 附近的 Mac

    /// 已经配对的不再出现在「附近」里，否则会让人以为要重新配对。
    func testOnlyUnpairedNeighboursCanBePaired() {
        let screen = show(makeModel(hosts: [study], nearby: [NearbyHost(id: study.id, name: study.name), bedroom]))
        XCTAssertTrue(screen.says("附近的 Mac"))
        XCTAssertEqual(screen.buttonNames.filter { $0 == "配对" }.count, 1)
        screen.press("配对")
        XCTAssertEqual(did.take(), [.startPairingNearby(bedroom.id)])
    }

    /// 同一台 Mac 可能从两块网卡上各报来一次，只能算一台。
    func testTheSameNeighbourTwiceIsShownOnce() {
        let model = makeModel(nearby: Array(repeating: bedroom, count: 3)), state = DevicesWindowState(model: model), screen = show(state)
        XCTAssertEqual(state.page, .card)
        XCTAssertEqual(screen.buttonNames.filter { $0 == "配对" }.count, 1)
        model.nearby.append(kitchen)
        screen.settle()
        XCTAssertEqual(state.page, .list)
        XCTAssertTrue(screen.says("厨房的 iMac"))
    }

    /// 只找到一台，回车就是和它配对。找到好几台不替人挑。
    func testTheOnlyNeighbourIsTheObviousChoice() {
        let model = makeModel(nearby: [bedroom]), screen = show(model)
        XCTAssertFalse(screen.says("开始配对"), "先点哪边都行。要在那台上做什么，点了以后再说")
        pressReturn(screen)
        XCTAssertEqual(did.take(), [.startPairingNearby(bedroom.id)])
        model.nearby.append(kitchen)
        screen.settle()
        XCTAssertFalse(screen.says("开始配对"))
        pressReturn(screen)
        XCTAssertEqual(did.take(), [])
    }

    /// 一台都没有时，要人做的只有一件事：去另一台上装 PeaceDeskHost。那边点不到这里的链接，所以网址能拷、能送过去。填地址是绕路，不能是默认按钮。
    func testTheEmptyPageSaysHowToGetTheOtherMacReady() throws {
        let model = makeModel(), state = DevicesWindowState(model: model), screen = show(state)
        for text in ["先在另一台 Mac 上装 PeaceDeskHost", "装在要被控制的那台上。在它上面打开：", "装好打开以后，它会自己出现在这里"] {
            XCTAssertTrue(screen.texts.contains(text), "没有「\(text)」：\(screen.texts)")
        }
        let address = try XCTUnwrap(screen.find(NSTextField.self), "能选中的字，底下是系统的文字栏")
        XCTAssertEqual(address.stringValue, WebPage.guide.addressToType)
        XCTAssertTrue(address.isSelectable)
        screen.press("拷贝")
        screen.press("隔空投送…")
        XCTAssertEqual(did.take(), [.copyAddress(.guide), .sendAddressByAirDrop(.guide)])
        pressReturn(screen)
        XCTAssertEqual(state.page, .searching)
        screen.press("用地址配对…")
        XCTAssertEqual(state.page, .pairing)
        XCTAssertTrue(screen.texts.contains("用地址配对"), "点的和打开的是同一个名字：\(screen.texts)")
    }

    // MARK: 窗口顶上的一条

    func testMissingLocalNetworkPermissionIsExplained() {
        let model = makeModel(hosts: [study]), screen = show(model)
        XCTAssertFalse(screen.says("本地网络"))
        model.isLocalNetworkDenied = true
        screen.settle()
        XCTAssertTrue(screen.says("没给「本地网络」授权"))
        // 不写「打开设置」：PeaceDesk 自己也有一个「设置」。
        screen.press("去打开")
        XCTAssertEqual(did.take(), [.openLocalNetworkSettings])
        // 没有授权，那边装好了也不会出现在这里。
        model.hosts = []
        screen.settle()
        XCTAssertTrue(screen.buttonNames.contains("去打开"))
        XCTAssertTrue(screen.says("现在找不到附近的 Mac"))
        XCTAssertFalse(screen.says("PeaceDeskHost"))
    }

    /// 人在外面，这台 Mac 忘了连私有网络。只有真的只剩这条路时才说，一次也只说一件事。
    func testNotBeingOnThePrivateNetworkIsSaidOnlyWhenItMatters() {
        let model = makeModel(hosts: [study]), state = DevicesWindowState(model: model), screen = show(state)
        let notice = "不在家的话，先打开 Tailscale 一类的应用。", failed = session(.ended(.unreachable))
        failed.mayNeedPrivateNetwork = true
        XCTAssertEqual(RemoteStatusWording(model: failed, window: RemoteWindowState()).card?.detail?.components(separatedBy: "\n").last, notice, "和连不上时说的一字不差")
        func says() -> Bool {
            screen.settle()
            return screen.texts.contains(notice)
        }
        XCTAssertFalse(says())
        state.isOnPrivateNetwork = false
        XCTAssertTrue(says())
        model.isLocalNetworkDenied = true
        XCTAssertFalse(says(), "先处理更要紧的那件")
        model.isLocalNetworkDenied = false
        model.reach = [study.id: .silent]
        XCTAssertTrue(says())
        model.reach = [study.id: .reachable]
        XCTAssertFalse(says())
        model.reach = [:]
        model.nearby = [NearbyHost(id: study.id, name: study.name)]
        XCTAssertFalse(says(), "就在身边，用不着")
        model.nearby = []
        model.sessions = [study.id: session(.connected)]
        XCTAssertFalse(says())
        // 从没有过私有网络的地址，说了人也不知道该怎么办。
        model.sessions = [:]
        model.hosts = [livingRoom]
        XCTAssertFalse(says())
    }

    /// 这项权限在 27.0 和 27.3 各改过一次名，说错了人在系统设置里找不到。
    func testAccessibilityPermissionIsCalledWhatSystemSettingsCallsIt() {
        for (minor, name) in [(0, "设备控制和数据访问"), (2, "设备控制和数据访问"), (3, "系统与 App 保护覆盖")] { XCTAssertEqual(Wording.accessibilityPermission(on: .macOS(27, minor)), name) }
        XCTAssertEqual(Wording.accessibilityPermission(on: .macOS(26, 7)), "辅助功能")
        func onHost(_ system: String) -> String { Wording.accessibilityPermission(on: Wording.systemVersion(ofHost: system)) }
        XCTAssertEqual(onHost("Mac mini · macOS 27.1"), "设备控制和数据访问")
        XCTAssertEqual(onHost("MacBook Pro · macOS 28.0.1"), "系统与 App 保护覆盖")
        XCTAssertEqual(onHost("macOS 27"), "设备控制和数据访问")
        XCTAssertEqual(onHost("macOS 99999999999999999999.1"), "辅助功能")
        XCTAssertEqual(onHost(""), "辅助功能")
    }

    /// 那台 Mac 上和这台 Mac 上都要说到点哪个按钮。老系统上没有那个按钮，提了反而找不到。
    func testNewSystemsSayWhichButtonToPress() {
        let old = Wording.howToAllowControl(onHost: "Mac mini · macOS 27.2", controlsOnlyChosenApps: false)
        XCTAssertEqual(old, "在它的「系统设置 → 隐私与安全性 → 设备控制和数据访问」里打开 PeaceDeskHost")
        XCTAssertEqual(Wording.howToAllowShortcuts(on: .macOS(26, 7), onlyChosenAppsAllowed: false), "给 PeaceDesk「辅助功能」授权，就能送到那边。")
        let new = "Mac mini · macOS 27.3"
        for text in [Wording.howToAllowControl(onHost: new, controlsOnlyChosenApps: false), Wording.howToAllowShortcuts(on: .macOS(27, 3), onlyChosenAppsAllowed: false)] {
            XCTAssertTrue(text.contains("「系统与 App 保护覆盖」") || text.contains("→ 系统与 App 保护覆盖」"), text)
            XCTAssertTrue(text.contains("点左下角的「覆盖系统保护」，别点「选取 App」"), text)
        }
        for text in [Wording.howToAllowControl(onHost: new, controlsOnlyChosenApps: true), Wording.howToAllowShortcuts(on: .macOS(27, 3), onlyChosenAppsAllowed: true)] {
            XCTAssertTrue(text.contains("（−），再加一次，这回点左下角的「覆盖系统保护」。已经点的是它，就"), "给全了也会这样说，光叫人再加一次就是原地打转：\(text)")
        }
    }

    // MARK: 配对

    func testPairingByAddress() {
        let model = makeModel(), state = DevicesWindowState(model: model), screen = show(state)
        state.pairByAddress()
        screen.settle()
        XCTAssertTrue(screen.window.firstResponder is NSTextView, "不用先点一下输入框")
        func pair() -> Offscreen.Element? { screen.buttons.first { $0.label == "配对" } }
        XCTAssertEqual(pair()?.isEnabled, false, "没填地址不能配")
        state.typedAddress = "两台 Mac"
        screen.settle()
        XCTAssertEqual(pair()?.isEnabled, false)
        state.typedAddress = "  192.0.2.10 "
        screen.settle()
        pressReturn(screen)
        XCTAssertEqual(did.take(), [.startPairing(address: "192.0.2.10")])
        screen.press("取消")
        XCTAssertEqual(did.take(), [], "还没开始连，没有东西要停")
        XCTAssertEqual(state.page, .searching)
    }

    /// 从附近挑的，从头到尾不出现输入框和地址。
    func testPairingANeighbourNeverAsksForAnAddress() {
        let model = makeModel(nearby: [bedroom]), state = DevicesWindowState(model: model), screen = show(state)
        screen.press("配对")
        XCTAssertEqual(did.take(), [.startPairingNearby(bedroom.id)])
        model.pairing = .connecting(address: "192.0.2.20")
        screen.settle()
        XCTAssertTrue(screen.says("卧室的 iMac"))
        XCTAssertTrue(screen.says("正在连接"))
        XCTAssertFalse(screen.says("192.0.2.20"))
        XCTAssertNil(screen.find(NSTextField.self))
        screen.press("取消")
        XCTAssertEqual(did.take(), [.closePairing])
    }

    /// 那台一打开就出现在附近，配对却要有人在它上面点了才行。多半马上就连上了，过两秒还没有，才说要去做什么。
    func testWaitingSaysWhatToDoOnTheOtherMac() {
        let model = makeModel(nearby: [bedroom]), state = DevicesWindowState(model: model), screen = show(state)
        state.pair(with: bedroom)
        model.pairing = .confirmingOwner
        screen.wait(upTo: 2.3)
        XCTAssertTrue(screen.says("正在连接…"))
        XCTAssertFalse(screen.says("开始配对"), "还没按指纹，那边开始了这里也接不上")
        model.pairing = .connecting(address: "192.0.2.20")
        screen.settle()
        XCTAssertTrue(screen.says("正在连接…"))
        XCTAssertFalse(screen.says("开始配对"), "多半马上就连上")
        XCTAssertTrue(screen.wait(upTo: 30) { screen.texts.contains("在「卧室的 iMac」的 PeaceDeskHost 里开始配对") }, "\(screen.texts)")
        XCTAssertTrue(screen.says("那边开始以后，这里会自己接上。"))
        XCTAssertFalse(screen.says("正在连接"))
        _ = did.take()
        // 它报的地址可能连不通，等也没有用，要有别的路。
        screen.press("用地址配对…")
        XCTAssertEqual(did.take(), [.closePairing])
        XCTAssertTrue(state.isAskingAddress)
        XCTAssertEqual(state.typedAddress, "")
    }

    /// 用地址配对时还不知道那台叫什么。填的地址要看得到：填错一个字，也是一直等。
    func testWaitingAtATypedAddressShowsIt() {
        let model = makeModel(), state = DevicesWindowState(model: model), screen = show(state)
        state.pairByAddress("192.0.2.10")
        model.pairing = .connecting(address: "192.0.2.10")
        XCTAssertTrue(screen.wait(upTo: 30) { screen.texts.contains("在那台 Mac 的 PeaceDeskHost 里开始配对") }, "\(screen.texts)")
        XCTAssertTrue(screen.says("192.0.2.10"))
        screen.press("用地址配对…")
        XCTAssertEqual(state.typedAddress, "192.0.2.10", "多半只要改一个字")
        XCTAssertTrue(state.isAskingAddress)
    }

    /// 等了十分钟。人回来看到的，是接着等还是算了，不是「失败」。
    func testGivingUpOffersToKeepWaiting() {
        let model = makeModel(nearby: [bedroom]), state = DevicesWindowState(model: model), screen = show(state)
        state.pair(with: bedroom)
        model.pairing = .gaveUpWaiting
        screen.settle()
        _ = did.take()
        XCTAssertTrue(screen.says("还没等到那台 Mac"))
        XCTAssertFalse(screen.says("没有配对成功"))
        XCTAssertEqual(Set(screen.buttonNames), ["用地址配对…", "取消", "再等一会儿"])
        pressReturn(screen)
        XCTAssertEqual(did.take(), [.startPairingNearby(bedroom.id)])
        // 用地址配的，不用再填一遍。
        state.pairByAddress("192.0.2.10")
        screen.settle()
        _ = did.take()
        screen.press("再等一会儿")
        XCTAssertEqual(did.take(), [.startPairing(address: "192.0.2.10")])
        screen.press("取消")
        XCTAssertEqual(did.take(), [.closePairing])
    }

    func testTheCodeIsAllThereIsToLookAt() {
        let model = makeModel()
        model.pairing = .comparing(code: "482913", hostName: "书房的 Mac mini")
        let screen = show(model)
        XCTAssertTrue(screen.says("4 8 2 9 1 3"), "\(screen.texts)")
        XCTAssertTrue(screen.says("书房的 Mac mini"))
        XCTAssertTrue(screen.says("两台上的数字一样吗？"))
        XCTAssertEqual(Set(screen.buttonNames), ["不一致", "一致"])
        screen.press("不一致")
        XCTAssertEqual(did.take(), [.answerPairing(matches: false)])
    }

    /// 输完地址按回车，数字可能马上就出来：手快多按一下，等于没看就点了「一致」。
    func testAgreeingIsNotPossibleTheMomentTheCodeAppears() {
        let model = makeModel()
        model.pairing = .comparing(code: "482913", hostName: "书房的 Mac mini")
        let screen = show(model)
        func agree() -> Offscreen.Element? { screen.buttons.first { $0.label == "一致" } }
        XCTAssertEqual(agree()?.isEnabled, false)
        XCTAssertTrue(screen.wait { agree()?.isEnabled == true })
        pressReturn(screen)
        XCTAssertEqual(did.take(), [.answerPairing(matches: true)])
        // 换了一个数字，要重新看。
        model.pairing = .comparing(code: "305177", hostName: "书房的 Mac mini")
        screen.settle()
        XCTAssertEqual(agree()?.isEnabled, false)
    }

    /// 两边都点过「一致」，人还在这台前面：他要的就是连上，不用再点一次。
    func testPairingInFrontGoesStraightToConnecting() {
        let model = makeModel(nearby: [bedroom]), (controller, _, screen) = makeWindow(model, isAppInFront: true)
        controller.state.pair(with: bedroom)
        model.pairing = .waitingForOther(hostName: bedroom.name)
        screen.settle()
        XCTAssertTrue(screen.says("在那台 Mac 上也点「一致」"), "免得点完这边就走开")
        _ = did.take()
        model.pairing = .paired(bedroom.id, hostName: bedroom.name)
        screen.settle()
        XCTAssertEqual(did.take(), [.closePairing, .connect(bedroom.id)])
        XCTAssertNil(controller.state.chosen)
    }

    /// 人正站在另一台前面点最后一下，这台没人看着：弹出来的窗口和指纹框都没人管。留一页等他回来点。
    func testPairingInTheBackgroundWaitsForAPress() {
        let model = makeModel(), (_, _, screen) = makeWindow(model, isAppInFront: false)
        model.hosts = [study]
        model.pairing = .paired(study.id, hostName: study.name)
        screen.settle()
        XCTAssertEqual(did.take(), [.watchReach(true)])
        XCTAssertTrue(screen.says("配对好了"))
        XCTAssertFalse(screen.says("私有网络"))
        XCTAssertEqual(Set(screen.buttonNames), ["关闭", "连接"])
        screen.press("关闭")
        XCTAssertEqual(did.take(), [.closePairing])
        pressReturn(screen)
        XCTAssertEqual(did.take(), [.closePairing, .connect(study.id)])
    }

    func testAFailedPairingSaysWhatToDoNext() {
        let model = makeModel(nearby: [bedroom]), state = DevicesWindowState(model: model)
        state.pair(with: bedroom)
        model.pairing = .failed(reason: "那台 Mac 没有回应")
        let screen = show(state)
        _ = did.take()
        XCTAssertTrue(screen.says("那台 Mac 没有回应"))
        screen.press("重试")
        XCTAssertEqual(did.take(), [.startPairingNearby(bedroom.id)])
        // 它报的地址可能连不通，要有别的路。
        screen.press("用地址配对…")
        XCTAssertEqual(did.take(), [.closePairing])
        model.pairing = .notStarted
        screen.settle()
        XCTAssertNotNil(screen.find(NSTextField.self))

        // 用地址配的，回到填地址那一步，填过的还在。
        state.typedAddress = "192.0.2.10"
        model.pairing = .failed(reason: "连不上")
        screen.settle()
        XCTAssertFalse(screen.buttonNames.contains("用地址配对…"))
        screen.press("重试")
        XCTAssertEqual(did.take(), [.closePairing])
        XCTAssertEqual(state.typedAddress, "192.0.2.10")
        XCTAssertTrue(state.isAskingAddress)
    }

    // MARK: 地址、改名、删除、连不上时的办法

    func testAddressesAreCheckedLineByLine() {
        let good = AddressLines(" 192.0.2.10 \n\n100.64.0.12:7790\nmac-mini.local\n[fd7a:115c::1]:7790\nfd7a:115c::1\nmac.example.net:22\n192.0.2.10")
        XCTAssertNil(good.problem)
        XCTAssertEqual(good.addresses, ["192.0.2.10", "100.64.0.12:7790", "mac-mini.local", "[fd7a:115c::1]:7790", "fd7a:115c::1", "mac.example.net:22"])
        for bad in ["书房", "http://192.0.2.10", "192.0.2.10:0", "192.0.2.10:70000", "a b", "[fd7a::1", "-oProxyCommand=x", "192.0.2.10:", "a..b", "256.0.2.1", String(repeating: "a", count: 300)] {
            XCTAssertNotNil(AddressLines("192.0.2.1\n" + bad).problem, bad)
        }
        XCTAssertEqual(AddressLines("192.0.2.1\n书房").problem, "第 2 行不是地址：书房")
        XCTAssertNil(AddressLines("").problem, "全部删掉就是只靠自动找到")
    }

    /// 它自己说的只给看，不能混进人填的里面一起存下。
    func testAddressSheetKeepsWhatItSaidApartFromWhatWasTyped() {
        var host = study
        host.learnedAddresses = ["100.64.0.77", "一\n二\u{202E}三"]
        let screen = Offscreen(AddressSheet(host: host, save: { [did] in did.record(.setAddresses(host.id, $0)) }, close: {}), width: 360)
        for text in ["它自己说的", "100.64.0.77", "一二三", "自己填的", "一般不用填"] { XCTAssertTrue(screen.says(text), text) }
        screen.press("保存")
        XCTAssertEqual(did.take(), [.setAddresses(study.id, ["100.64.0.12"])])
        XCTAssertTrue(Offscreen(AddressSheet(host: study, save: { _ in }, close: {}), width: 360).says("还没有"))
    }

    func testRenameSheetTrimsAndRefusesAnEmptyName() {
        var closed = 0
        let sheet = RenameSheet(host: study, save: { [did, study] in did.record(.rename(study.id, to: $0)) }, close: { closed += 1 }), screen = Offscreen(sheet, width: 340)
        screen.press("保存")
        XCTAssertEqual(did.take(), [.rename(study.id, to: "书房的 Mac mini")])
        screen.press("取消")
        XCTAssertEqual(closed, 2)
        XCTAssertNil(RenameSheet.cleaned("  \n "))
        XCTAssertEqual(RenameSheet.cleaned(" 家里 "), "家里")
    }

    /// 重新配对要两台 Mac 前都有人，人在外面时删了就回不去，所以回车是「取消」。
    func testRemovingIsNotTheDefault() {
        var removed = 0
        let screen = Offscreen(VStack { RemovalChoices { removed += 1 } }, width: 200)
        pressReturn(screen)
        XCTAssertEqual(removed, 0)
        screen.press("删除")
        XCTAssertEqual(removed, 1)
        XCTAssertTrue(RemovalChoices.consequence.contains("重新配对"))
    }

    func testEmergencyStepsComeInOrder() throws {
        let screen = Offscreen(EmergencySheet(host: study, perform: { [did] in did.record($0) }, close: {}), width: 400)
        let unlock = try XCTUnwrap(screen.buttonNames.firstIndex(of: "拷贝解锁命令")), login = try XCTUnwrap(screen.buttonNames.firstIndex(of: "打开屏幕共享"))
        XCTAssertLessThan(unlock, login, "磁盘没解锁时屏幕共享还没运行，顺序反了就走不通")
        XCTAssertTrue(screen.says("10 次"), "输错太多次会彻底连不上，要提醒")
        XCTAssertTrue(screen.says("等它自己回来"))
        screen.press("拷贝解锁命令")
        XCTAssertEqual(screen.buttonNames.filter { $0 == "已拷贝" }.count, 1, "另一条命令还没拷贝")
        screen.press("打开屏幕共享")
        screen.press("拷贝启动命令")
        XCTAssertEqual(did.take(), [.copyUnlockCommand(study.id), .openScreenSharing(study.id), .copyHostStartCommand])
        XCTAssertEqual(screen.buttonNames.filter { $0 == "已拷贝" }.count, 1, "剪贴板里只有后拷的那一条")
        XCTAssertTrue(screen.buttonNames.contains("拷贝解锁命令"))
    }

    /// 一个地址都不知道时拷不成，不能说「已拷贝」。
    func testNothingIsClaimedToBeCopiedWithoutAnAddress() {
        let screen = Offscreen(EmergencySheet(host: livingRoom, perform: { [did] in did.record($0) }, close: {}), width: 400)
        screen.press("拷贝解锁命令")
        XCTAssertFalse(screen.buttonNames.contains("已拷贝"))
    }

    // MARK: 窗口

    private func makeWindow(_ model: ControllerModel, privateNetworkAddresses: [String] = ["100.64.0.5"], isAppInFront: Bool = false) -> (controller: ControllerWindowController, window: NSWindow, screen: Offscreen) {
        let controller = ControllerWindowController(model: model, privateNetworkAddresses: { privateNetworkAddresses }, isAppInFront: { isAppInFront }), window = controller.window!
        controllers.append(controller)
        return (controller, window, Offscreen(window))
    }

    /// 只有一台时像「关于本机」那么大；多了往下长，顶边不动；再多就滚动。
    func testTheWindowIsAsBigAsItsContent() {
        let model = makeModel(), (_, window, screen) = makeWindow(model), single = NSSize(width: 420, height: 420)
        XCTAssertEqual(window.frame.size, single)
        window.setFrameTopLeftPoint(NSPoint(x: 100, y: 900))
        func size(hosts: [SavedHost] = [], nearby: [NearbyHost] = []) -> NSSize {
            (model.hosts, model.nearby) = (hosts, nearby)
            screen.settle()
            XCTAssertEqual(window.frame.maxY, 900)
            return window.frame.size
        }
        XCTAssertEqual(size(nearby: [bedroom]), single)
        XCTAssertEqual(size(hosts: [study]), single)
        let withNeighbours = size(hosts: [study], nearby: [bedroom, kitchen])
        XCTAssertEqual(withNeighbours.width, 420)
        XCTAssertGreaterThan(withNeighbours.height, 420)
        let two = size(hosts: [study, livingRoom]), three = size(hosts: [study, livingRoom, .sample(3, "工作室的 Mac Studio")])
        XCTAssertGreaterThan(two.width, 420)
        XCTAssertLessThan(two.height, 300, "两台不该撑出一个空荡荡的大窗口")
        XCTAssertGreaterThan(three.height, two.height)
        XCTAssertEqual(size(hosts: (1...40).map { .sample($0, "第 \($0) 台") }).height, 640)
        model.isLocalNetworkDenied = true
        XCTAssertEqual(size(hosts: [study]), single, "多一条提示也放得下")
    }

    /// 顶上那一条和下面每一行一样，离上面 8 点，不贴着标题栏。
    func testTheNoticeAboveTheListDoesNotTouchTheTitleBar() throws {
        let model = makeModel(hosts: [study, livingRoom]), (_, window, screen) = makeWindow(model), height = window.frame.height
        model.isLocalNetworkDenied = true
        screen.settle()
        let notice = try XCTUnwrap(screen.elements.first { ($0.label + $0.value).contains("没给「本地网络」授权") }).frame
        XCTAssertEqual(window.contentLayoutRect.maxY - notice.maxY, 12 + 8, accuracy: 1, "\(notice)")
        XCTAssertEqual(window.frame.height - height, notice.height + 24 + 8, accuracy: 1, "没有这一条时，不多留地方")
    }

    /// 窗口做出来就是对的大小，不能先显示成别的样子再跳一下。
    func testTheWindowHasItsSizeBeforeItIsShown() {
        let window = ControllerWindowController(model: makeModel(hosts: [study, livingRoom]), privateNetworkAddresses: { ["100.64.0.5"] }).window!, size = window.frame.size
        Offscreen(window).settle()
        XCTAssertEqual(window.frame.size, size)
        XCTAssertEqual(size.width, 520)
    }

    /// 内容的高度带小数时，系统会在两个大小之间来回改窗口，然后抛异常，应用就没了。说明文字换几行，高度就可能带上小数。
    func testContentOfAnyHeightFitsAWholeNumberOfPoints() {
        let model = makeModel(nearby: [bedroom]), (controller, window, screen) = makeWindow(model)
        controller.state.pair(with: bedroom)
        for length in stride(from: 0, through: 200, by: 25) {
            model.pairing = .failed(reason: String(repeating: "没", count: length))
            screen.settle()
            XCTAssertEqual(window.frame.height, window.frame.height.rounded(), "\(length) 个字")
        }
        XCTAssertGreaterThan(window.frame.height, 420)
        for sheet in [AnyView(AddressSheet(host: study, save: { _ in }, close: {})), AnyView(EmergencySheet(host: study, perform: { _ in }, close: {})), AnyView(RenameSheet(host: study, save: { _ in }, close: {}))] {
            let height = NSHostingView(rootView: sheet).fittingSize.height
            XCTAssertEqual(height, height.rounded())
        }
    }

    func testWindowOpensWhereItWasLeft() {
        let last = makeWindow(makeModel(hosts: [study])).window, corner = placeOnMainScreen(width: 420, height: 420)
        last.setFrameTopLeftPoint(NSPoint(x: corner.minX, y: corner.maxY))
        rememberPlace(of: last)
        last.setFrameAutosaveName("")
        let window = ControllerWindowController(model: makeModel(hosts: [study])).window!
        XCTAssertEqual(window.frame, last.frame)
        XCTAssertNotEqual(window.frameAutosaveName, "")
    }

    func testTheWindowIsCalledMyMac() {
        let model = makeModel(hosts: [study]), (_, window, screen) = makeWindow(model)
        XCTAssertEqual(window.title, "我的 Mac")
        XCTAssertFalse(window.isVisible)
        XCTAssertFalse(window.styleMask.contains(.resizable))
        XCTAssertTrue(window.isExcludedFromWindowsMenu, "菜单里已经有一项专门打开它，不能出现两次")
        XCTAssertEqual(window.titleVisibility, .hidden)
        model.hosts.append(livingRoom)
        screen.settle()
        XCTAssertEqual(window.titleVisibility, .visible)
    }

    /// 已经有一台以后，再配一台不在附近的，入口在标题栏右边。
    func testAnotherMacCanBePairedFromTheTitleBar() throws {
        let model = makeModel(), (controller, window, screen) = makeWindow(model), add = try XCTUnwrap(window.titlebarAccessoryViewControllers.first)
        XCTAssertTrue(add.view.isHidden, "空白页上已经有「用地址配对…」")
        model.hosts = [study]
        screen.settle()
        XCTAssertFalse(add.view.isHidden)
        controller.state.pairByAddress()
        screen.settle()
        XCTAssertTrue(add.view.isHidden)
        XCTAssertNotNil(screen.find(NSTextField.self))
    }

    /// 看不见这个窗口的时候，不去试那些 Mac 连不连得上。
    func testReachIsWatchedOnlyWhileTheWindowIsInFront() {
        let (controller, window, _) = makeWindow(makeModel(hosts: [study]), privateNetworkAddresses: [])
        XCTAssertEqual(did.take(), [.watchReach(true)])
        XCTAssertFalse(controller.state.isOnPrivateNetwork)
        window.becomeKey()
        XCTAssertEqual(did.take(), [])
        window.resignKey()
        XCTAssertEqual(did.take(), [.watchReach(false)])
        window.becomeKey()
        controller.close()
        XCTAssertEqual(did.take(), [.watchReach(true), .watchReach(false)])
    }

    func testClosingTheWindowGivesUpThePairing() {
        let model = makeModel(nearby: [bedroom]), (controller, _, _) = makeWindow(model)
        controller.state.pair(with: bedroom)
        model.pairing = .comparing(code: "482913", hostName: bedroom.name)
        _ = did.take()
        controller.close()
        XCTAssertEqual(did.take(), [.watchReach(false), .closePairing])
        XCTAssertNil(controller.state.chosen)
    }

    /// 菜单里的「我的 Mac」和程序坞的图标都走这里。
    func testShowingBringsTheWindowBackFromTheDock() {
        let controller = ControllerWindowController(model: makeModel()), docked = DockedWindow()
        controller.window = docked
        controller.showWindow(nil)
        XCTAssertEqual(docked.asked, ["从程序坞出来", "到最前面"])
    }
}

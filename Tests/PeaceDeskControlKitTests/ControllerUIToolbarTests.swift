import AppKit
import PeaceDeskCore
import PeaceDeskLink
import SwiftUI
import XCTest
@testable import PeaceDeskControlKit

/// 远程窗口的标题栏、工具栏、「显示」和「更多」两个菜单，还有点「终端」弹出来的一块。
@MainActor final class ControllerUIToolbarTests: XCTestCase {
    private let did = Recorder<SessionAction>()
    private let state = RemoteWindowState()
    private lazy var model = makeModel()
    private lazy var toolbar = RemoteToolbar(model: model, window: state)
    private lazy var screen = {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 500), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.toolbar = toolbar.toolbar
        return Offscreen(window)
    }()

    private var asked: [RemoteQuestion] = []
    private var closed = 0

    override func setUp() async throws {
        Offscreen.prepare()
        state.ask = { [weak self] in self?.asked.append($0) }
        state.close = { [weak self] in self?.closed += 1 }
        state.localScreenShape = { VirtualDisplayShape(width: 1512, height: 945, scale: 2) }
        state.windowShape = { .window(1120, 704) }
    }

    private func makeModel() -> RemoteSessionModel {
        let model = RemoteSessionModel(id: .sample(1), hostName: "书房的 Mac mini") { [did] in did.record($0) }
        (model.phase, model.hasPicture) = (.connected, true)
        model.features = [.sound, .clipboard, .files, .virtualDisplay]
        model.abilities = [.lockDelay, .power]
        model.displays = [.sample(1, "内建显示器", isMain: true), .sample(2, "外接显示器", supportsHDR: true)]
        model.showing = 1
        model.terminal = TerminalAccess(userName: "demo", hostKeys: [], isRemoteLoginOn: true, isKeyAuthorized: true)
        return model
    }

    // MARK: 标题栏

    func testTheTitleIsTheNameOfThatMacAndNothingElse() {
        let controller = RemoteWindowController(model: model, screenView: NSView()), screen = Offscreen(controller.window!)
        XCTAssertEqual(screen.window.title, "书房的 Mac mini")
        model.isControlling = true
        screen.settle()
        XCTAssertEqual(screen.window.subtitle, "", "走哪条路、多少毫秒，平时没人要看")
        XCTAssertEqual(screen.window.toolbarStyle, .unified)
        model.receivesClipboard = true
        screen.settle()
        XCTAssertEqual(screen.window.subtitle, "剪贴板共用中")
        model.isControlling = false
        model.hostName = "改过的\n名字"
        screen.settle()
        XCTAssertEqual(screen.window.subtitle, "点一下画面继续")
        XCTAssertEqual(screen.window.title, "改过的名字")
        controller.close()
    }

    /// 没东西要说时整层拿掉，不是变透明：多盖一层，系统就不能把画面直接送上屏幕，会多出延迟。
    func testTheLayerOverThePictureIsGoneWhenThereIsNothingToSay() throws {
        let before = RemoteTips.rules
        RemoteTips.rules.reading = { _ in .seconds(1) }
        defer { RemoteTips.rules = before }
        let picture = NSView(), controller = RemoteWindowController(model: model, screenView: picture), screen = Offscreen(controller.window!)
        let overlay = try XCTUnwrap(picture.superview?.subviews.first { $0 is RemoteOverlayView })
        func assertIsThere(_ isThere: Bool, _ why: String, line: UInt = #line) {
            screen.settle()
            XCTAssertEqual(overlay.isHidden, !isThere, why, line: line)
        }
        assertIsThere(false, "连着，没话说")
        model.notice = "剪贴板内容太大，没有同步"
        assertIsThere(true, "提示")
        XCTAssertTrue(screen.wait(upTo: 30) { overlay.isHidden }, "读完就走")
        model.showsStatistics = true
        assertIsThere(true, "统计")
        model.isMini = true
        assertIsThere(false, "小窗里不显示统计")
        (model.isMini, model.showsStatistics) = (false, false)
        assertIsThere(false, "都收起来了")
        model.hasPicture = false
        assertIsThere(true, "等第一帧画面")
        model.hasPicture = true
        assertIsThere(false, "画面来了")
        model.phase = .reconnecting(since: .now)
        assertIsThere(true, "断了")
        model.phase = .ended(.disconnected)
        assertIsThere(false, "人自己断开的，窗口这就要关了")
        controller.close()
    }

    /// 平时要淡出，淡完了一样要拿掉。
    func testTheLayerIsGoneAfterFadingOut() throws {
        let before = RemoteTips.rules
        RemoteTips.rules.fades = true
        defer { RemoteTips.rules = before }
        let picture = NSView(), controller = RemoteWindowController(model: model, screenView: picture), screen = Offscreen(controller.window!)
        let overlay = try XCTUnwrap(picture.superview?.subviews.first { $0 is RemoteOverlayView })
        XCTAssertTrue(screen.wait(upTo: 10) { overlay.isHidden })
        model.phase = .reconnecting(since: .now)
        screen.settle()
        XCTAssertFalse(overlay.isHidden)
        model.phase = .connected
        XCTAssertTrue(screen.wait(upTo: 10) { overlay.isHidden })
        // 淡到一半又有话要说，不能被刚才那一下藏掉。
        for phase in [ConnectionPhase.reconnecting(since: .now), .connected, .reconnecting(since: .now)] {
            model.phase = phase
            screen.settle()
        }
        screen.wait(upTo: 1)
        XCTAssertFalse(overlay.isHidden)
        controller.close()
    }

    // MARK: 工具栏

    private var items: [NSToolbarItem] {
        _ = screen
        return toolbar.toolbarDefaultItemIdentifiers(toolbar.toolbar).compactMap { toolbar.toolbar(toolbar.toolbar, itemForItemIdentifier: $0, willBeInsertedIntoToolbar: true) }.filter { !$0.isHidden }
    }

    private var names: [String] { items.map(\.label) }

    private func item(_ name: String, file: StaticString = #filePath, line: UInt = #line) throws -> NSToolbarItem {
        try XCTUnwrap(items.first { $0.label == name }, "工具栏上没有「\(name)」", file: file, line: line)
    }

    private func click(_ name: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let item = try item(name, file: file, line: line)
        XCTAssertTrue(item.isEnabled, "「\(name)」点不了", file: file, line: line)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item), file: file, line: line)
        screen.settle()
    }

    func testToolbarShowsOnlyWhatThatMacCanDo() {
        XCTAssertEqual(names, ["屏幕", "显示", "文件", "终端", "更多"])
        model.displays.removeLast()
        screen.settle()
        XCTAssertEqual(names, ["显示", "文件", "终端", "更多"], "只有一块屏，没什么好换的")
        model.features = []
        screen.settle()
        XCTAssertEqual(names, ["显示", "终端", "更多"])
    }

    /// 只有图标，所以每个都要有悬停说明，旁白也要读得出来。
    func testEveryIconSaysWhatItDoes() {
        XCTAssertEqual(toolbar.toolbar.displayMode, .iconOnly)
        for item in items {
            XCTAssertNotNil(item.image, item.label)
            XCTAssertFalse((item.toolTip ?? "").isEmpty, item.label)
        }
    }

    /// 同时开着两台时，一台没有的功能不能把另一台的按钮也藏掉。
    func testEachWindowHasItsOwnToolbar() {
        let other = makeModel()
        other.features = []
        let second = RemoteWindowController(model: other, screenView: NSView())
        screen.settle()
        func names(_ window: NSWindow?) -> [String] { window?.toolbar?.items.filter { !$0.isHidden }.map(\.itemIdentifier.rawValue) ?? [] }
        XCTAssertEqual(names(screen.window), ["屏幕", "显示", "文件", "终端", "更多"])
        XCTAssertEqual(names(second.window), ["屏幕", "显示", "终端", "更多"])
    }

    /// 图标上看得见的每个点。
    private func dots(_ name: String, in appearance: NSAppearance.Name = .aqua) throws -> [NSColor] {
        let image = try XCTUnwrap(item(name).image)
        var drawn: CGImage?
        NSAppearance(named: appearance)?.performAsCurrentDrawingAppearance { drawn = image.cgImage(forProposedRect: nil, context: nil, hints: nil) }
        let picture = try NSBitmapImageRep(cgImage: XCTUnwrap(drawn))
        return (0..<picture.pixelsWide).flatMap { x in (0..<picture.pixelsHigh).compactMap { picture.colorAt(x: x, y: $0)?.usingColorSpace(.sRGB) } }.filter { $0.alphaComponent > 0.5 }
    }

    private func isOrange(_ dot: NSColor) -> Bool { dot.redComponent - dot.blueComponent > 0.4 }
    private func hasOrangeDot(_ name: String) throws -> Bool { try dots(name).contains(where: isOrange) }

    /// 自己画的图标系统不管上色，要自己跟着外观变，不然深色外观下黑得看不见。
    private func assertFollowsTheAppearance(_ name: String, file: StaticString = #filePath, line: UInt = #line) throws {
        for (appearance, isLight) in [(NSAppearance.Name.darkAqua, true), (.aqua, false), (.darkAqua, true)] {
            let symbol = try dots(name, in: appearance).filter { !isOrange($0) }
            XCTAssertFalse(symbol.isEmpty, file: file, line: line)
            XCTAssertTrue(symbol.allSatisfy { ($0.redComponent > 0.5) == isLight }, appearance.rawValue, file: file, line: line)
        }
    }

    /// 文件面板收着的时候，也看得出传了多少、有没有没传成的。
    func testTheFilesIconShowsHowItIsGoing() throws {
        XCTAssertFalse(try hasOrangeDot("文件"))
        let folder = try item("文件").image
        model.files.transfers = [.init(name: "录屏.mov", direction: .toHost, doneBytes: 40, totalBytes: 100, state: .running(bytesPerSecond: 10))]
        screen.settle()
        XCTAssertTrue(try XCTUnwrap(item("文件").toolTip).contains("40%"))
        XCTAssertNotEqual(try item("文件").image, folder)
        XCTAssertFalse(try hasOrangeDot("文件"))
        try assertFollowsTheAppearance("文件")
        model.files.transfers.append(.init(name: "备份.dmg", direction: .toHost, state: .failed(reason: "那台 Mac 的磁盘满了。")))
        screen.settle()
        XCTAssertTrue(try hasOrangeDot("文件"), "还有别的在传，没传成的也要看得出来")
        model.files.transfers.removeLast()
        model.files.transfers[0].state = .failed(reason: "那台 Mac 的磁盘满了。")
        screen.settle()
        XCTAssertTrue(try hasOrangeDot("文件"))
        try assertFollowsTheAppearance("文件")
        XCTAssertEqual(try item("文件").toolTip, "有文件没传成")
        // 大小是那台 Mac 报来的，加起来可能装不下。
        model.files.transfers = ["甲", "乙"].map { .init(name: $0, direction: .fromHost, doneBytes: 1, totalBytes: .max) }
        screen.settle()
        XCTAssertTrue(try XCTUnwrap(item("文件").toolTip).contains("0%"))
        model.files.transfers = [.init(name: "怪", direction: .fromHost, doneBytes: .min, totalBytes: 1)]
        screen.settle()
        XCTAssertEqual(model.files.progress, 0)
        model.files.transfers = []
        screen.settle()
        XCTAssertFalse(try hasOrangeDot("文件"))
        try click("文件")
        XCTAssertTrue(model.files.isShown)
        XCTAssertEqual(try item("文件").toolTip, "收起文件面板")
    }

    /// 连不上时这些按钮点了也没用。文件面板还能收起来，终端不靠 PeaceDeskHost，知道怎么连就能开。
    func testToolbarRestsWhileThereIsNoConnection() throws {
        model.phase = .reconnecting(since: .now)
        screen.settle()
        for name in ["屏幕", "显示", "更多"] { XCTAssertFalse(try item(name).isEnabled, name) }
        for name in ["文件", "终端"] { XCTAssertTrue(try item(name).isEnabled, name) }
        try click("终端")
        XCTAssertEqual(did.take(), [.openTerminal])
        model.terminal = nil
        screen.settle()
        XCTAssertFalse(try item("终端").isEnabled)
    }

    // MARK: 菜单

    private func menu(_ path: [String], file: StaticString = #filePath, line: UInt = #line) throws -> NSMenu {
        var menu = try XCTUnwrap(item(path[0], file: file, line: line) as? NSMenuToolbarItem, file: file, line: line).menu
        menu.update()
        for name in path.dropFirst() {
            menu = try XCTUnwrap(menu.item(withTitle: name)?.submenu, "没有「\(name)」，只有 \(menu.items.map(\.title))", file: file, line: line)
            menu.update()
        }
        return menu
    }

    private func titles(_ path: String...) throws -> [String] { try menu(path).items.filter { !$0.isSeparatorItem }.map(\.title) }
    private func checked(_ path: String...) throws -> [String] { try menu(path).items.filter { $0.state == .on }.map(\.title) }

    private func everything(in menu: NSMenu) -> [String] {
        menu.update()
        return menu.items.flatMap { [$0.title] + ($0.submenu.map(everything) ?? []) }
    }

    private func choose(_ path: String..., file: StaticString = #filePath, line: UInt = #line) throws {
        let menu = try menu(path.dropLast(), file: file, line: line), title = path[path.count - 1], index = menu.indexOfItem(withTitle: title)
        guard index >= 0 else { return XCTFail("没有「\(title)」，只有 \(menu.items.map(\.title))", file: file, line: line) }
        XCTAssertTrue(menu.items[index].isEnabled, "「\(title)」点不了", file: file, line: line)
        menu.performActionForItem(at: index)
        screen.settle()
    }

    private let whichScreen = "看哪块屏幕", builtIn = "内建显示器 · 3024 × 1964", external = "外接显示器 · 3024 × 1964"
    private let sameSize = "另建一块，和我的屏幕一样大", likeWindow = "另建一块，大小跟着窗口变", rarely = "不常改的"

    /// 四样只能看一样，点了就换过去，也只让那台 Mac 换一次。
    func testExactlyOneScreenIsWatched() throws {
        XCTAssertEqual(try titles("屏幕"), [whichScreen, builtIn, external, sameSize, likeWindow])
        XCTAssertEqual(try checked("屏幕"), [builtIn], "没说看哪块就是主屏")
        let mine = VirtualDisplayShape(width: 1512, height: 945, scale: 2)
        for (choice, display, new) in [(external, 2, nil), (sameSize, nil, mine), (likeWindow, nil, .window(1120, 704)), (sameSize, nil, mine), (builtIn, 1, nil)] as [(String, UInt32?, VirtualDisplayShape?)] {
            // 打着勾的再点一次，不用让那边重来一遍。
            for _ in 0..<2 {
                try choose("屏幕", choice)
                XCTAssertEqual(try checked("屏幕"), [choice])
            }
            XCTAssertEqual(model.request.display, display, choice)
            XCTAssertEqual(model.request.virtualDisplay, new, choice)
            XCTAssertEqual(did.take(), [.show(model.request)], "\(choice)：只发一条")
        }
    }

    /// 另建的过一会儿才建好。建好了也不单独列，它就是打着勾的那一项。
    func testTheNewScreenIsNotListedTwice() throws {
        try choose("屏幕", sameSize)
        model.displays.append(.sample(3, "PeaceDesk", isVirtual: true))
        model.showing = 3
        screen.settle()
        XCTAssertEqual(try titles("屏幕"), [whichScreen, builtIn, external, sameSize, likeWindow])
        XCTAssertEqual(try checked("屏幕"), [sameSize])
    }

    /// 换回来以后，另建的那块要过一两秒才撤走。这时还列着它，工具栏上会冒出一个「屏幕」，马上又没了。
    func testTheNewScreenIsGoneAtOnceAfterGoingBack() throws {
        model.displays = [.sample(1, "内建显示器", isMain: true)]
        try choose("显示", sameSize)
        model.displays.append(.sample(3, "PeaceDesk", isVirtual: true))
        model.showing = 3
        screen.settle()
        try choose("显示", builtIn)
        XCTAssertFalse(names.contains("屏幕"))
        XCTAssertEqual(try titles("显示").prefix(4), [whichScreen, builtIn, sameSize, likeWindow])
        XCTAssertEqual(try checked("显示"), [builtIn])
    }

    /// 没接显示器的 Mac，它自己建的那块就是它的屏。
    func testAMacWithoutADisplayListsTheScreenItMade() throws {
        model.displays = [.sample(5, "PeaceDesk", isMain: true, isVirtual: true)]
        model.showing = 5
        screen.settle()
        XCTAssertEqual(try titles("显示").prefix(4), [whichScreen, "PeaceDesk · 3024 × 1964", sameSize, likeWindow])
        XCTAssertEqual(try checked("显示"), ["PeaceDesk · 3024 × 1964"])
    }

    /// 开在别的窗口里的那一块照列。不然刚在「屏幕」里选了另建一块，「屏幕」就从工具栏上没了。
    func testScreensMadeForOtherWindowsStayListed() throws {
        model.displays = [.sample(1, "内建显示器", isMain: true), .sample(9, "PeaceDesk 2", isVirtual: true)]
        model.addedScreens = [AddedScreenState(slot: 1, display: 9)]
        screen.settle()
        try choose("屏幕", sameSize)
        model.displays.append(.sample(3, "PeaceDesk", isVirtual: true))
        model.showing = 3
        screen.settle()
        XCTAssertTrue(names.contains("屏幕"))
        XCTAssertEqual(try titles("屏幕"), [whichScreen, builtIn, "PeaceDesk 2 · 3024 × 1964", sameSize, likeWindow])
        XCTAssertEqual(try checked("屏幕"), [sameSize])
    }

    /// 两处都列，人会以为是两回事。
    func testTheScreensAreListedInOnePlace() throws {
        func places() throws -> [String] { try names.filter { try (item($0) as? NSMenuToolbarItem).map { everything(in: $0.menu).contains(whichScreen) } ?? false } }
        XCTAssertEqual(try places(), ["屏幕"])
        XCTAssertEqual(try titles("显示"), ["全屏", "小窗", "省流量", "帧率"])
        model.displays.removeLast()
        screen.settle()
        XCTAssertEqual(try places(), ["显示"], "只有一块屏时，工具栏上没有「屏幕」")
        XCTAssertEqual(try titles("显示"), [whichScreen, builtIn, sameSize, likeWindow, "全屏", "小窗", "省流量", "帧率"])
        try choose("显示", likeWindow)
        XCTAssertEqual(try checked("显示"), [likeWindow])
        XCTAssertEqual(did.take(), [.show(StreamRequest(virtualDisplay: .window(1120, 704)))])
    }

    /// 只剩一块又没有别的可选时，整段都不用出现。
    func testAMacThatCannotMakeScreensOffersOnlyItsOwn() throws {
        // 以前会、现在不会了，选过的还存着。
        model.request.virtualDisplay = .window(1120, 704)
        model.features = []
        screen.settle()
        XCTAssertEqual(try titles("屏幕"), [whichScreen, builtIn, external])
        XCTAssertEqual(try checked("屏幕"), [builtIn], "看到的是哪块，勾就在哪块")
        model.request.virtualDisplay = nil
        model.displays.removeLast()
        screen.settle()
        XCTAssertEqual(try titles("显示"), ["全屏", "小窗", "省流量", "帧率"])
    }

    /// 还没在两台真机上试过的，写明白。
    func testWhatIsStillExperimentalSaysSo() throws {
        XCTAssertEqual(try menu(["屏幕"]).items.filter { $0.badge != nil }.map { [$0.title, $0.badge?.stringValue] }, [[likeWindow, "试验"]])
    }

    /// 照小窗的大小建出来的桌面什么都放不下。断着的时候哪块都换不了。
    func testScreensThatCannotBeChosenNowAreGrey() throws {
        func grey() throws -> [String] {
            screen.settle()
            return try menu(["屏幕"]).items.filter { !$0.isSeparatorItem && !$0.isEnabled }.map(\.title)
        }
        XCTAssertEqual(try grey(), [])
        model.isMini = true
        XCTAssertEqual(try grey(), [likeWindow])
        (model.isMini, model.phase) = (false, .reconnecting(since: .now))
        XCTAssertEqual(try grey(), [builtIn, external, sameSize, likeWindow])
    }

    func testFullScreenAndMini() throws {
        try choose("显示", "全屏")
        try choose("显示", "小窗")
        XCTAssertEqual(did.take(), [.toggleFullScreen, .toggleMini])
        (model.isFullScreen, model.isMini) = (true, true)
        screen.settle()
        XCTAssertTrue(try titles("显示").contains("退出全屏"))
        XCTAssertTrue(try titles("显示").contains("退出小窗"))
    }

    /// 存着旧版的「清晰」，和自动没有分别，不单独说。
    func testSavingData() throws {
        model.request.quality = .sharp
        XCTAssertEqual(try checked("显示"), [])
        try choose("显示", "省流量")
        XCTAssertEqual(model.request.quality, .economical)
        XCTAssertEqual(try checked("显示"), ["省流量"])
        try choose("显示", "省流量")
        XCTAssertEqual(model.request.quality, .automatic)
    }

    func testFrameRateIsAutomaticUntilSomeoneChooses() throws {
        XCTAssertEqual(try titles("显示", "帧率"), ["自动", "30 帧", "60 帧", "120 帧"])
        // 旧版存下来的设置里没有「自动」这一项。
        model.request.isFrameRateAutomatic = nil
        XCTAssertEqual(try checked("显示", "帧率"), ["自动"])
        try choose("显示", "帧率", "120 帧")
        XCTAssertEqual(model.request.framesPerSecond, 120)
        XCTAssertEqual(model.request.isFrameRateAutomatic, false)
        XCTAssertEqual(try checked("显示", "帧率"), ["120 帧"])
        try choose("显示", "帧率", "自动")
        XCTAssertEqual(model.request.framesPerSecond, 60, "真正的数由窗口照着两边的屏幕算")
        XCTAssertEqual(model.request.isFrameRateAutomatic, true)
        try choose("显示", "帧率", "60 帧")
        XCTAssertEqual(try checked("显示", "帧率"), ["60 帧"], "自己选的 60 帧，不会再跟着屏幕变")
    }

    /// 建出来的那块先是普通的。这时要是没有这个开关，就再也没办法要一块 HDR 的。
    func testHDRIsOfferedOnlyWhereItWorks() throws {
        XCTAssertFalse(try titles("显示").contains("HDR"))
        model.showing = 2
        screen.settle()
        try choose("显示", "HDR")
        XCTAssertTrue(model.request.wantsHDR)
        model.displays = [.sample(3, "PeaceDesk", isMain: true, isVirtual: true)]
        model.showing = nil
        screen.settle()
        XCTAssertTrue(try titles("显示").contains("HDR"))
    }

    /// 快捷键写在菜单项里，不用去翻说明。
    func testShortcutsAreWrittenInTheMenu() throws {
        func check(_ written: [(String, String, String)], line: UInt = #line) throws {
            for (name, title, key) in written {
                let item = try XCTUnwrap(menu([name]).item(withTitle: title), title, line: line)
                XCTAssertEqual(item.keyEquivalent, key, title, line: line)
                XCTAssertEqual(item.keyEquivalentModifierMask.intersection(.deviceIndependentFlagsMask), [.control, .option, .command], title, line: line)
            }
        }
        let glass = try Glass(isControlling: false)
        defer { withExtendedLifetime(glass) {} }
        state.magnifier = glass.magnifier
        glass.magnify(to: 2, at: .zero)
        let always = [("显示", "全屏", "\r"), ("显示", "小窗", "m")]
        try check([("屏幕", builtIn, "1"), ("屏幕", external, "2")] + always)
        model.displays.removeLast()
        screen.settle()
        try check([("显示", builtIn, "1")] + always)

        // 这一项不从工具栏上看：别的测试留下的远程窗口还活着时，系统会把后建的工具栏里它的快捷键拿掉，整包一起跑就会碰上。
        let alone = NSHostingMenu(rootView: DisplayMenu(model: model, window: state))
        alone.update()
        let goBack = try XCTUnwrap(alone.item(withTitle: "画面回到原来大小"))
        XCTAssertEqual(goBack.keyEquivalent, "0")
        XCTAssertEqual(goBack.keyEquivalentModifierMask.intersection(.deviceIndependentFlagsMask), [.control, .option, .command])
        glass.magnify(to: 1, at: .zero)
        screen.settle()
        alone.update()
        XCTAssertEqual(alone.item(withTitle: "画面回到原来大小")?.keyEquivalent, "", "没放大的窗口占着它，同时开着的另一台就写不出来")
    }

    /// 名字、数量、编号都是那台 Mac 说的。
    func testStrangeScreensFromThatMac() throws {
        model.displays = (0..<500).map { .sample($0, String(repeating: "长", count: 10_000)) } + [.sample(7, "编号重复")]
        model.showing = 4_000_000_000
        screen.settle()
        let long = try titles("屏幕").filter { $0.hasPrefix("长") }
        XCTAssertEqual(long.count, 16)
        XCTAssertLessThan(try XCTUnwrap(long.first).count, 60, "一个名字不能把菜单撑得很宽")
        XCTAssertEqual(try checked("屏幕"), [])
        model.displays = [.sample(5, "编号重复"), .sample(5, "编号重复")]
        screen.settle()
        XCTAssertTrue(try titles("屏幕").contains(sameSize))
    }

    /// 天天用的一眼看完，不常改的收在一层里。
    func testMoreMenu() throws {
        model.abilities = [.lockDelay, .power, .coversScreen, .unlock, .forwardsPorts]
        (model.screen, model.unlock.hasPassword) = (.locked, true)
        screen.settle()
        let everyday = ["共用剪贴板", "听那台 Mac 的声音", "切换那台的输入法", "锁屏", "按指纹解锁", "遮住那台 Mac 的屏幕", "电源", "端口映射…", rarely, "断开"]
        XCTAssertEqual(try titles("更多"), everyday, "全屏时前面还多一项「显示」，加起来不能超过 11 项")
        XCTAssertEqual(try titles("更多", rarely), ["剪贴板", "从这台 Mac 到那台", "从那台 Mac 到这台", "那台 Mac 也出声", "断开后", "忘掉那台 Mac 的密码…", "收回终端授权…", "统计", "刷新画面"])
        for title in ["锁屏", "切换那台的输入法"] { try choose("更多", title) }
        try choose("更多", rarely, "刷新画面")
        XCTAssertEqual(did.take(), [.lockScreen, .switchInputSource, .rebuildPicture])
        try choose("更多", rarely, "统计")
        XCTAssertTrue(model.showsStatistics)
        XCTAssertEqual(try checked("更多", rarely), ["统计"])
        try choose("更多", "断开")
        XCTAssertEqual(closed, 1, "断开就是关掉窗口")
        // 旧版的那台 Mac 说不出会这些，就不列出来。
        (model.abilities, model.features, model.terminal) = ([], [], nil)
        screen.settle()
        XCTAssertEqual(try titles("更多"), ["切换那台的输入法", "锁屏", rarely, "断开"])
        XCTAssertEqual(try titles("更多", rarely), ["统计", "刷新画面"])
    }

    /// 一个开关管两个方向，只要一个方向的到「不常改的」里去掉另一个。
    func testSharingTheClipboard() throws {
        let toThatMac = "从这台 Mac 到那台", toThisMac = "从那台 Mac 到这台"
        try choose("更多", "共用剪贴板")
        XCTAssertEqual(did.take().last, .shareClipboard(sends: true, receives: true))
        XCTAssertEqual(try checked("更多"), ["共用剪贴板", "听那台 Mac 的声音"])
        XCTAssertEqual(try checked("更多", rarely), [toThatMac, toThisMac], "两个方向都开着，就都打着勾")
        try choose("更多", rarely, toThatMac)
        XCTAssertEqual(did.take(), [.shareClipboard(sends: false, receives: true)])
        XCTAssertEqual(try menu(["更多"]).item(withTitle: "共用剪贴板")?.state, .mixed)
        XCTAssertEqual(try checked("更多", rarely), [toThisMac])
        try choose("更多", "共用剪贴板")
        XCTAssertEqual(try checked("更多", rarely), [toThatMac, toThisMac])
        try choose("更多", "共用剪贴板")
        XCTAssertEqual(did.take().last, .shareClipboard(sends: false, receives: false))
        XCTAssertEqual(try checked("更多", rarely), [])
        try choose("更多", rarely, toThisMac)
        XCTAssertEqual(did.take(), [.shareClipboard(sends: false, receives: true)], "只要一个方向的，点一下就行")
    }

    func testSound() throws {
        XCTAssertTrue(model.request.mutesHost, "默认那台 Mac 不出声")
        XCTAssertEqual(try checked("更多"), ["听那台 Mac 的声音"])
        try choose("更多", rarely, "那台 Mac 也出声")
        XCTAssertFalse(model.request.mutesHost)
        try choose("更多", "听那台 Mac 的声音")
        XCTAssertFalse(model.request.playsSound)
        XCTAssertEqual(try checked("更多"), [])
        XCTAssertEqual(try checked("更多", rarely), ["那台 Mac 也出声"])
    }

    /// 切了输入法要看得出切成了哪个，不然只能盲按。
    func testTheInputSourceOfThatMacIsVisible() throws {
        model.inputSource = "简体拼音"
        screen.settle()
        try choose("更多", "切换那台的输入法（现在是「简体拼音」）")
        XCTAssertEqual(did.take(), [.switchInputSource])
        model.inputSource = String(repeating: "长", count: 100_000)
        screen.settle()
        XCTAssertLessThan(try XCTUnwrap(titles("更多").first { $0.contains("输入法") }).count, 40)
    }

    func testLockingAfterDisconnecting() throws {
        XCTAssertEqual(try titles("更多", rarely, "断开后"), ["马上锁屏", "1 分钟后锁屏", "5 分钟后锁屏"])
        XCTAssertEqual(try checked("更多", rarely, "断开后"), [], "那台 Mac 还没说")
        model.lockDelay = 60
        screen.settle()
        XCTAssertEqual(try checked("更多", rarely, "断开后"), ["1 分钟后锁屏"])
        try choose("更多", rarely, "断开后", "马上锁屏")
        XCTAssertEqual(did.take(), [.setLockDelay(seconds: 0)])
        XCTAssertEqual(try checked("更多", rarely, "断开后"), ["1 分钟后锁屏"], "那台 Mac 答应了才算")
    }

    // MARK: 回不了头的事

    /// 人在远处时，点一下就会把自己关在门外的，都要先问。
    func testPowerAsksBeforeLockingTheOwnerOut() throws {
        try choose("更多", "电源", "锁屏并关掉那台的屏幕")
        XCTAssertEqual(did.take(), [.power(.sleepDisplay)])
        XCTAssertTrue(asked.isEmpty, "碰一下就亮，不用问")
        for (title, command, warning) in [("睡眠…", PowerCommand.sleep, "多半叫不醒"), ("重启…", .restart, "人在外面多半进不去"), ("关机…", .shutDown, "关机后没法从这里再打开")] {
            try choose("更多", "电源", title)
            XCTAssertEqual(did.take(), [], title)
            let question = try XCTUnwrap(asked.popLast(), title)
            XCTAssertTrue(question.detail.contains(warning), question.detail)
            XCTAssertTrue(question.title.contains("「书房的 Mac mini」"), question.title)
            question.proceed()
            XCTAssertEqual(did.take(), [.power(command)])
        }
        try choose("更多", rarely, "收回终端授权…")
        XCTAssertEqual(did.take(), [])
        try XCTUnwrap(asked.popLast()).proceed()
        XCTAssertEqual(did.take(), [.revokeTerminal])
    }

    /// 人可能还在给那台 Mac 打字，那一下回车不能算作答应。
    func testReturnDoesNotAgreeToAnything() throws {
        let alert = try XCTUnwrap(RemoteQuestion(about: .shutDown, model: model)).makeAlert()
        XCTAssertEqual(alert.buttons.map(\.title), ["关机", "取消"])
        XCTAssertEqual(alert.buttons.map(\.keyEquivalent), ["", "\u{1B}"])
        XCTAssertTrue(alert.buttons[0].hasDestructiveAction)
        XCTAssertEqual(alert.messageText, "把「书房的 Mac mini」关机？")
    }

    // MARK: 终端

    private var closedTerminal = 0

    private func terminal(patience: Duration = .seconds(30), isRemoteLoginOn: Bool = true) -> Offscreen {
        model.terminal = TerminalAccess(userName: "demo", hostKeys: [], isRemoteLoginOn: isRemoteLoginOn, isKeyAuthorized: false)
        return Offscreen(TerminalPanel(model: model, close: { [weak self] in self?.closedTerminal += 1 }, patience: patience), width: 300)
    }

    /// 授权过的点一下就开，不用再答一次。
    func testAnAuthorizedTerminalOpensAtOnce() throws {
        try click("终端")
        XCTAssertEqual(did.take(), [.openTerminal])
        XCTAssertTrue(TerminalPanel.canOpenAtOnce(model))
        model.terminal?.isKeyAuthorized = false
        XCTAssertFalse(TerminalPanel.canOpenAtOnce(model))
        // 授权要那台 Mac 来做，没连着时只能输密码，没什么好问的。
        model.phase = .ended(.unreachable)
        XCTAssertTrue(TerminalPanel.canOpenAtOnce(model))
        model.terminal?.isRemoteLoginOn = false
        XCTAssertFalse(TerminalPanel.canOpenAtOnce(model))
    }

    func testTheFirstTerminalAsksAboutThePassword() {
        let screen = terminal()
        XCTAssertTrue(screen.says("以后开终端不用输密码？"))
        XCTAssertEqual(screen.buttonNames, ["这次输密码", "不用输密码"])
        screen.press("这次输密码")
        XCTAssertEqual(did.take(), [.openTerminal])
        XCTAssertEqual(closedTerminal, 1)
    }

    func testTheTerminalOpensOnceThatMacAgrees() {
        let screen = terminal()
        screen.press("不用输密码")
        XCTAssertEqual(did.take(), [.authorizeTerminal])
        XCTAssertEqual(screen.buttons.map(\.isEnabled), [false, false], "再点一次会开出两个来")
        screen.wait(upTo: 0.3)
        XCTAssertEqual(did.take(), [])
        model.terminal?.isKeyAuthorized = true
        XCTAssertTrue(screen.wait(upTo: 10) { closedTerminal == 1 })
        XCTAssertEqual(did.take(), [.openTerminal])
        XCTAssertNil(model.notice)
    }

    func testTheTerminalOpensEvenIfThatMacDoesNotAnswer() {
        let screen = terminal(patience: .milliseconds(200))
        screen.press("不用输密码")
        XCTAssertTrue(screen.wait(upTo: 10) { closedTerminal == 1 })
        XCTAssertEqual(did.take(), [.authorizeTerminal, .openTerminal])
        XCTAssertEqual(model.notice, "没授权成，这次先输密码")
    }

    /// 等的时候人把远程窗口关了，不能过一会儿自己冒出一个终端来。
    func testNoTerminalAppearsAfterTheWindowWasClosed() {
        let screen = terminal(patience: .milliseconds(200))
        screen.press("不用输密码")
        model.phase = .ended(.disconnected)
        screen.wait(upTo: 1)
        XCTAssertEqual(did.take(), [.authorizeTerminal])
    }

    func testTerminalSaysHowToTurnOnRemoteLogin() {
        let off = terminal(isRemoteLoginOn: false)
        XCTAssertTrue(off.says("「远程登录」"))
        XCTAssertTrue(off.says("系统设置 → 通用 → 共享"))
        XCTAssertEqual(off.buttonNames, [])
        model.terminal = nil
        off.settle()
        XCTAssertFalse(off.says("「远程登录」"), "还不知道，不能说人家没开")
        XCTAssertTrue(off.says("还没连上过"))
    }

    // MARK: 用词

    func testMenusAndPanelsSpeakPlainly() throws {
        (model.inputSource, model.showing) = ("ABC", 2)
        screen.settle()
        var texts = items.flatMap { [$0.label, $0.toolTip ?? ""] }
        for item in items { if let menu = (item as? NSMenuToolbarItem)?.menu { texts += everything(in: menu) } }
        for command in [PowerCommand.sleep, .restart, .shutDown] { if let question = RemoteQuestion(about: command, model: model) { texts += [question.title, question.detail, question.action] } }
        texts += terminal().texts + terminal(isRemoteLoginOn: false).texts
        texts += Offscreen(StatisticsPanel(statistics: SessionStatistics(), chosenFrames: 60, isDetailed: .constant(true), areas: ClickableAreas()), width: 236).texts
        XCTAssertGreaterThan(texts.count, 60)
        for text in Set(texts) { for word in ControllerUIStatusTests.jargon { XCTAssertFalse(text.contains(word), "「\(text)」里有「\(word)」") } }
    }
}

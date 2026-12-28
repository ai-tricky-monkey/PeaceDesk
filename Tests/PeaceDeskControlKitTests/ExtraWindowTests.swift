import AppKit
import PeaceDeskCore
import PeaceDeskLink
import SwiftUI
import XCTest
@testable import PeaceDeskControlKit

@MainActor private extension ExtraWindowController {
    /// 不连网的一个，画面有没有由测试说了算。
    static func standIn(_ model: RemoteSessionModel, _ picture: ExtraScreen.Picture = .live, name: String = "外接显示器") throws -> ExtraWindowController {
        let screen = ExtraScreen(display: 2, name: name, request: model.request, view: try PictureView(), system: .standIn, patience: .init(), dial: { _ in throw LinkError.closed },
                                 realtime: { $0 }, onFailure: { _, _ in })
        screen.picture = picture
        return ExtraWindowController(screen: screen, model: model)
    }
}

@MainActor private func makeSession(_ name: String = "书房的 Mac mini", perform: @escaping (SessionAction) -> Void = { _ in }) -> RemoteSessionModel {
    let model = RemoteSessionModel(id: .sample(1), hostName: name, perform: perform)
    (model.phase, model.showing, model.abilities) = (.connected, 1, [.extraScreens])
    model.displays = [.sample(1, "内建显示器", isMain: true), .sample(2, "外接显示器"), .sample(3, "竖着的那块")]
    return model
}

/// 装作正在全屏的窗口。只记下进出了几次，不会真的显示出来。
private final class FullScreenWindow: NSWindow {
    private(set) var toggled = 0

    init() { super.init(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled, .resizable], backing: .buffered, defer: true) }

    override var styleMask: NSWindow.StyleMask {
        get { super.styleMask.union(.fullScreen) }
        set { super.styleMask = newValue }
    }
    override func toggleFullScreen(_ sender: Any?) { toggled += 1 }
}

/// 不在最前面的窗口。平时测试里的窗口都当成在最前面。
private final class BackgroundWindow: NSWindow {
    override var isKeyWindow: Bool { false }
}

/// 多开的窗口自己：标题、压暗、位置，和两处菜单。
@MainActor final class ExtraWindowTests: XCTestCase {
    private let did = Recorder<SessionAction>()
    private lazy var model = makeSession { [did] in did.record($0) }

    override func setUp() async throws { Offscreen.prepare() }

    // MARK: 窗口

    func testTheTitleSaysWhichScreenOfWhichMac() throws {
        let controller = try ExtraWindowController.standIn(model, .waiting), window = controller.window!, screen = Offscreen(window)
        XCTAssertEqual(window.title, "外接显示器 — 书房的 Mac mini")
        XCTAssertEqual(window.subtitle, "", "在等哪块屏，写在正中")
        controller.screen.picture = .live
        screen.settle()
        XCTAssertEqual(window.subtitle, "点一下画面继续")
        controller.screen.screen.isControlling = true
        screen.settle()
        XCTAssertEqual(window.subtitle, "", "一切正常时不说话")
        controller.screen.name = "改过的\n名字"
        controller.screen.picture = .stale
        screen.settle()
        XCTAssertEqual(window.subtitle, "正在等画面", "停在旧的一张上，正中没有地方写")
        model.phase = .reconnecting(since: .now)
        screen.settle()
        XCTAssertEqual(window.title, "改过的名字 — 书房的 Mac mini")
        XCTAssertEqual(window.subtitle, "正在重连")
        model.waitsForOwner = true
        screen.settle()
        XCTAssertEqual(window.subtitle, "要再按一次指纹，按钮在主窗口里", "说正在重连的话，他会一直等下去")
    }

    /// 断线时锁了屏，连回来主窗口还缩着：密码框只在主屏上，单独打开的应用这里只剩一张壁纸。以前什么都不说，人以为应用没了。
    func testTheTitleSaysThatTheOtherMacIsLocked() throws {
        let controller = try ExtraWindowController.standIn(model, .waiting), window = controller.window!, screen = Offscreen(window)
        (controller.screen.picture, model.screen) = (.live, .locked)
        screen.settle()
        XCTAssertEqual(window.subtitle, "点一下画面继续", "没在控制，打的字送不过去")
        controller.screen.screen.isControlling = true
        screen.settle()
        XCTAssertEqual(window.subtitle, "已锁屏，直接输密码")
        for change in [{ $0.isScreenOff = true }, { ($0.isScreenOff, $0.problems) = (false, [.accessibilityDenied]) }, { ($0.problems, $0.screen) = ([], .unlocked) }] as [@MainActor (RemoteSessionModel) -> Void] {
            change(model)
            screen.settle()
            XCTAssertEqual(window.subtitle, "")
        }
    }

    /// 键盘在别的应用里。照着「直接输密码」做，密码就打到那里去了。
    func testAWindowInTheBackgroundDoesNotAskForThePassword() throws {
        let controller = try ExtraWindowController.standIn(model), window = BackgroundWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: true)
        controller.window = window
        model.screen = .locked
        controller.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification))
        XCTAssertEqual(window.subtitle, "已锁屏")
    }

    func testOnlyAnOldPictureIsDimmed() throws {
        let controller = try ExtraWindowController.standIn(model, .waiting), window = controller.window!, screen = Offscreen(window)
        let stage = try XCTUnwrap(window.contentView), shade = try XCTUnwrap(stage.subviews.last)
        XCTAssertTrue(shade.isHidden, "还没有画面，就是一块关着的屏幕")
        controller.screen.picture = .live
        screen.settle()
        XCTAssertTrue(shade.isHidden, "盖着一层会多出延迟")
        controller.screen.picture = .stale
        XCTAssertTrue(screen.wait { !shade.isHidden && shade.alphaValue == 1 })
        XCTAssertTrue(stage.hitTest(NSPoint(x: stage.bounds.midX, y: stage.bounds.midY)) === controller.screen.screen, "点击照样归画面")
        controller.screen.picture = .live
        XCTAssertTrue(screen.wait { shade.isHidden })
    }

    /// 等得久了才说，画面一到就整个拿掉。
    func testWaitingForTheFirstPictureIsSaidAfterAMoment() throws {
        let controller = try ExtraWindowController.standIn(model, .waiting, name: "外接\n显示器"), window = controller.window!, screen = Offscreen(window)
        let stage = try XCTUnwrap(window.contentView), picture = controller.screen.screen, layers = picture.subviews.count
        XCTAssertFalse(screen.says("正在等"), "多半马上就到，闪一下反而乱")
        XCTAssertTrue(screen.wait(upTo: 30) { screen.says("正在等「外接显示器」的画面…") })
        XCTAssertTrue(stage.hitTest(NSPoint(x: stage.bounds.midX, y: stage.bounds.midY)) === picture, "点击照样归画面")
        controller.screen.picture = .live
        XCTAssertTrue(screen.wait { picture.subviews.count == layers }, "盖着一层会多出延迟")
        XCTAssertFalse(screen.says("正在等"))

        let quick = try ExtraWindowController.standIn(model, .waiting), quickScreen = Offscreen(quick.window!)
        quick.screen.picture = .live
        XCTAssertFalse(quickScreen.wait(upTo: 1) { quickScreen.says("正在等") }, "已经到了的不说")
    }

    /// 还在等画面就关了窗口：写着字的那一层不能拽着它们不放，画面视图占着显存。
    func testNothingOutlivesAWindowClosedWhileWaiting() throws {
        for picture in [ExtraScreen.Picture.live, .waiting] {
            weak var screen: ExtraScreen?
            try autoreleasepool {
                let controller = try ExtraWindowController.standIn(model, picture), shown = Offscreen(controller.window!)
                if picture == .waiting { XCTAssertTrue(shown.wait(upTo: 30) { shown.says("正在等") }) }
                screen = controller.screen
                controller.close()
            }
            XCTAssertTrue(eventually { screen == nil }, "\(picture)")
        }
    }

    func testClosingIsReportedOnce() throws {
        let controller = try ExtraWindowController.standIn(model)
        var closed = 0
        // 应用在这里面会再关一次。
        controller.onClose = { [unowned controller] in
            closed += 1
            controller.close()
        }
        controller.close()
        XCTAssertEqual(closed, 1)
    }

    /// 按屏幕的名字记：编号重新插一次线就会变。
    func testAScreenReopensWhereItWasLeft() throws {
        let first = try ExtraWindowController.standIn(model), place = placeOnMainScreen(width: 700, height: 460), size = CGSize(width: 3024, height: 1964)
        first.place(for: size, beside: [])
        first.window!.setFrame(place, display: false)
        rememberPlace(of: first.window!)
        first.close()
        let again = try ExtraWindowController.standIn(model), other = try ExtraWindowController.standIn(model, name: "另一块")
        again.place(for: size, beside: [])
        other.place(for: size, beside: [])
        XCTAssertEqual(again.window!.frame, place)
        XCTAssertNotEqual(again.window!.frameAutosaveName, "", "这一个的位置也要接着记")
        XCTAssertNotEqual(other.window!.frame, place)
    }

    func testTheFirstPlaceDoesNotCoverTheMainWindow() throws {
        let area = try XCTUnwrap(NSScreen.main?.visibleFrame), main = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        main.setFrame(NSRect(x: area.minX, y: area.minY, width: area.width / 3, height: area.height), display: false)
        let controller = try ExtraWindowController.standIn(model), window = controller.window!
        controller.place(for: CGSize(width: 3024, height: 1964), beside: [main])
        XCTAssertFalse(window.frame.intersects(main.frame), "\(window.frame) 盖住了 \(main.frame)")
        XCTAssertEqual(window.contentLayoutRect.width / window.contentLayoutRect.height, 3024 / 1964, accuracy: 0.02, "没有黑边")
    }

    /// 全屏的窗口藏不起来，以前在这里按 ⌃⌥⌘H 没反应。先出来再藏，和主窗口一样。
    func testHidingLeavesFullScreenFirst() throws {
        let controller = try ExtraWindowController.standIn(model), full = FullScreenWindow(), left = Notification(name: NSWindow.didExitFullScreenNotification)
        var asked: [PeaceDeskShortcut] = []
        controller.onShortcut = { asked.append($0) }
        controller.perform(.hideApplication)
        XCTAssertEqual(asked, [.hideApplication], "没在全屏，马上就藏")

        controller.window = full
        controller.perform(.hideApplication)
        controller.perform(.hideApplication)
        XCTAssertEqual(full.toggled, 1, "连按两下，不能刚出来又进去")
        XCTAssertEqual(asked.count, 1, "还没出来")
        controller.windowDidExitFullScreen(left)
        XCTAssertEqual(asked, [.hideApplication, .hideApplication])
        controller.windowDidExitFullScreen(left)
        XCTAssertEqual(asked.count, 2, "人自己退出来的，不跟着藏")
    }

    // MARK: 主菜单

    func testTheMainMenuLetsGoOfTheKeyboardThereToo() throws {
        let controller = try ExtraWindowController.standIn(model), window = controller.window!
        let menu = try XCTUnwrap(ControllerMenu.make(model: ControllerModel { _ in }, showDevices: {}) as? ControllerMenu.GuardedMenu)
        menu.keyWindow = { window }
        controller.screen.screen.isControlling = true
        XCTAssertFalse(menu.performKeyEquivalent(with: .pressing("m", code: 46, flags: .command)), "⌘M 归那台 Mac")
        XCTAssertTrue(controller.isControlling)
        XCTAssertTrue(menu.performKeyEquivalent(with: .pressing("\u{1B}", code: 53, flags: [.command, .option, .control])))
        XCTAssertFalse(controller.isControlling)

        let stop = NSMenuItem(title: "把键盘收回来", action: #selector(RemoteWindowController.performShortcut(_:)), keyEquivalent: "")
        stop.representedObject = PeaceDeskShortcut.releaseKeyboard
        XCTAssertTrue(controller.responds(to: stop.action), "菜单照着响应链找得到它")
        XCTAssertFalse(controller.validateMenuItem(stop))
        controller.screen.screen.isControlling = true
        XCTAssertTrue(controller.validateMenuItem(stop))

        // 断线的那一下，手上还没停的 ⌘W 不能关掉本机的窗口。
        controller.screen.screen.isControlling = false
        model.phase = .reconnecting(since: .now)
        XCTAssertFalse(menu.performKeyEquivalent(with: .pressing("m", code: 46, flags: .command)))
    }

    /// 它也是远程窗口，「连接」里的几样照样管那台 Mac。
    func testTheConnectionColumnWorksFromAnExtraWindow() throws {
        let window = try ExtraWindowController.standIn(model).window!, menu = try XCTUnwrap(ControllerMenu.make(model: ControllerModel { _ in }, showDevices: {}) as? ControllerMenu.GuardedMenu)
        menu.keyWindow = { window }
        let column = try XCTUnwrap(menu.items.compactMap(\.submenu).first { $0.title == "连接" })
        column.update()
        for title in ["切换那台的输入法", "锁屏", "断开"] {
            let index = column.indexOfItem(withTitle: title)
            XCTAssertTrue(try XCTUnwrap(column.item(at: index)).isEnabled, title)
            column.performActionForItem(at: index)
        }
        XCTAssertEqual(did.take(), [.switchInputSource, .lockScreen, .disconnect])
    }

    /// 主窗口可能在别的屏幕上，说在那里人看不见。
    func testTheSoundIsSwitchedInTheWindowInFront() throws {
        model.features = [.sound]
        let controller = try ExtraWindowController.standIn(model), screen = Offscreen(controller.window!)
        controller.perform(.toggleSound)
        XCTAssertFalse(model.request.playsSound)
        XCTAssertTrue(screen.wait { screen.says("那台 Mac 的声音关了，再按 ⌃⌥⌘S 打开") })
        controller.perform(.toggleSound)
        XCTAssertTrue(model.request.playsSound)
        XCTAssertTrue(screen.wait { screen.says("那台 Mac 的声音开了") })
        XCTAssertFalse(screen.says("声音关了"), "上一句已经不是真的了")
        XCTAssertNil(model.notice, "人没在看主窗口")
    }

    // MARK: 「显示」菜单

    private let window = RemoteWindowState()

    private func offered() -> NSMenu? {
        let menu = NSHostingMenu(rootView: ExtraScreensMenu(model: model, window: window))
        menu.update()
        let submenu = menu.items.first { $0.title == "在新窗口打开" }?.submenu
        submenu?.update()
        return submenu
    }

    func testOtherScreensAreOfferedInTheDisplayMenu() throws {
        let menu = try XCTUnwrap(offered())
        XCTAssertEqual(menu.items.map(\.title), ["外接显示器 · 3024 × 1964", "竖着的那块 · 3024 × 1964"])
        menu.performActionForItem(at: 1)
        XCTAssertEqual(did.take(), [.openScreen(3)])
        model.openScreens = [3]
        XCTAssertEqual(offered()?.items.map(\.title), ["外接显示器 · 3024 × 1964"])
        model.openScreens = [2, 3]
        XCTAssertNil(offered())
        model.openScreens = []
        model.abilities = []
        XCTAssertNil(offered(), "旧版的被控端没有这样能力")
        model.abilities = [.extraScreens]
        model.displays.removeLast(2)
        XCTAssertNil(offered(), "只有一块屏")
    }

    /// 接在那几块屏后面：都是开一个新窗口，不用另起一项。
    func testAnotherScreenCanBeMadeInANewWindow() throws {
        let shape = VirtualDisplayShape(width: 1512, height: 944, scale: 2), another = "另建一块，在新窗口打开"
        window.localScreenShape = { shape }
        XCTAssertEqual(offered()?.item(withTitle: another), nil, "那台 Mac 还不会")
        model.abilities = [.extraScreens, .addsScreens]
        XCTAssertEqual(offered()?.items.map(\.title), ["外接显示器 · 3024 × 1964", "竖着的那块 · 3024 × 1964", "", another])
        model.displays.removeLast(2)
        let menu = try XCTUnwrap(offered(), "只有一块屏也能加")
        XCTAssertEqual(menu.items.filter { !$0.isSeparatorItem }.map(\.title), [another])
        XCTAssertEqual(menu.item(withTitle: another)?.isEnabled, true)
        menu.performActionForItem(at: menu.indexOfItem(withTitle: another))
        XCTAssertEqual(did.take(), [.addScreen(shape)], "和这台 Mac 当前的屏幕一样大")
        model.wantedScreens = [AddedScreen(slot: 1, shape: shape), AddedScreen(slot: 2, shape: shape)]
        XCTAssertEqual(offered()?.item(withTitle: another)?.isEnabled, false, "最多加两块")
    }

    // MARK: 几个窗口怎么分

    func testTheLineIsSharedOnlyBetweenWindowsThatAreWatched() {
        XCTAssertNil(ExtraScreens.share(isFront: true, among: 1), "只有一个窗口时照旧")
        XCTAssertEqual(ExtraScreens.share(isFront: true, among: 2), 0.7)
        XCTAssertEqual(ExtraScreens.share(isFront: false, among: 2), 0.3)
        for count in 2...4 {
            let all = 0.7 + Double(count - 1) * (ExtraScreens.share(isFront: false, among: count) ?? 1)
            XCTAssertEqual(all, 1, accuracy: 1e-9)
        }
    }
}

/// 多开的窗口头一次放在哪。
final class FirstPlaceTests: XCTestCase {
    private let laptop = CGRect(x: 0, y: 0, width: 1512, height: 944), monitor = CGRect(x: 1512, y: -200, width: 2560, height: 1415)
    private let picture = CGSize(width: 2560, height: 1440), bar = 28.0

    private func place(_ picture: CGSize? = nil, beside windows: [CGRect], in areas: [CGRect]) throws -> CGRect {
        let place = try XCTUnwrap(FirstPlace.frame(for: picture ?? self.picture, titleBar: bar, beside: windows, in: areas))
        XCTAssertTrue(areas.contains { $0.contains(place) }, "\(place) 有一部分在屏幕外面")
        return place
    }

    func testItGoesNextToTheMainWindow() throws {
        let main = CGRect(x: 0, y: 100, width: 800, height: 600), place = try place(beside: [main], in: [laptop])
        XCTAssertFalse(place.intersects(main))
        XCTAssertGreaterThanOrEqual(place.width, 700, "空着的地方要用足")
        XCTAssertEqual(place.width / (place.height - bar), picture.width / picture.height, accuracy: 0.01, "照那块屏的形状")
    }

    func testASecondScreenIsUsedFirst() throws {
        // 主窗口这块屏上也有空，照样放过去。
        let place = try place(beside: [CGRect(x: 0, y: 0, width: 300, height: 300)], in: [laptop, monitor])
        XCTAssertTrue(monitor.contains(place))
        XCTAssertLessThanOrEqual(place.width, monitor.width * 0.8)
        XCTAssertLessThanOrEqual(place.height, monitor.height * 0.8)
        XCTAssertEqual(place.midX, monitor.midX, accuracy: 1)
        XCTAssertEqual(place.midY, monitor.midY, accuracy: 1)
    }

    func testTheThirdWindowAvoidsBothOthers() throws {
        let main = CGRect(x: 0, y: 0, width: 700, height: 900), second = try place(beside: [main], in: [laptop, monitor])
        XCTAssertTrue(monitor.contains(second))
        // 第二块屏被占得差不多了，回主窗口旁边找。
        let third = try place(beside: [main, second], in: [laptop, monitor])
        XCTAssertTrue(laptop.contains(third))
        XCTAssertFalse(third.intersects(main))
        XCTAssertGreaterThanOrEqual(third.width, FirstPlace.smallest)
    }

    /// 主窗口头一次打开就占八成，旁边放不下看得清的窗口，只好盖住一角。
    func testWithNoRoomLeftItTakesACornerAndStaysSmall() throws {
        let main = CGRect(x: 0, y: 0, width: 1210, height: 800), place = try place(beside: [main], in: [laptop])
        XCTAssertLessThan(place.width, laptop.width / 2)
        XCTAssertEqual(place.maxX, laptop.maxX)
        XCTAssertEqual(place.maxY, laptop.maxY, "右上角盖住得最少")
    }

    func testAnUprightScreenStaysUpright() throws {
        let place = try place(CGSize(width: 1440, height: 2560), beside: [CGRect(x: 0, y: 0, width: 900, height: 900)], in: [laptop])
        XCTAssertGreaterThan(place.height, place.width)
        XCTAssertGreaterThanOrEqual(place.height, FirstPlace.smallest)
    }

    /// 尺寸是那台 Mac 说的。
    func testNonsenseSizesDoNotMakeAUselessWindow() throws {
        XCTAssertNil(FirstPlace.frame(for: .zero, titleBar: bar, beside: [], in: [laptop]))
        XCTAssertNil(FirstPlace.frame(for: CGSize(width: -5, height: 20), titleBar: bar, beside: [], in: [laptop]))
        XCTAssertNil(FirstPlace.frame(for: picture, titleBar: bar, beside: [], in: []), "合上盖子的那一刻可能一块屏都没有")
        let strip = try place(CGSize(width: 1_000_000, height: 1), beside: [], in: [laptop]), thread = try place(CGSize(width: 1, height: 1_000_000), beside: [], in: [laptop])
        XCTAssertGreaterThan(strip.height, 200)
        XCTAssertGreaterThan(thread.width, 100)
    }
}

/// 每个场面存一张图，给人看。平时跳过，要看时设 `PEACEDESK_SHOTS=<文件夹>` 再跑。
@MainActor final class ExtraWindowScreenshotTests: XCTestCase {
    override func setUp() async throws {
        try XCTSkipIf(Offscreen.shotsFolder == nil, "没设 PEACEDESK_SHOTS")
        Offscreen.prepare()
    }

    private func save(_ name: String, _ model: RemoteSessionModel, _ picture: ExtraScreen.Picture = .live, screen: String = "外接显示器", dark: Bool = false, size: NSSize = NSSize(width: 900, height: 560),
                      isControlling: Bool = false) throws {
        let controller = try ExtraWindowController.standIn(model, picture, name: screen), window = controller.window!
        window.setContentSize(size)
        if picture != .waiting {
            let desktop = StandInPicture()
            desktop.frame = controller.screen.screen.bounds
            controller.screen.screen.addSubview(desktop)
        }
        controller.screen.screen.isControlling = isControlling
        let shown = Offscreen(window, dark: dark)
        if picture == .waiting { XCTAssertTrue(shown.wait(upTo: 30) { shown.says(String(localized: "正在等「\(screen)」的画面…")) }) }
        shown.save(name)
        controller.close()
    }

    func testExtraWindows() throws {
        let model = makeSession(), outage = makeSession(), locked = makeSession(), long = makeSession("工作室里那台名字特别特别长长到一行放不下的 Mac Studio（二楼靠窗）")
        (outage.phase, locked.screen) = (.reconnecting(since: .now), .locked)
        for dark in [false, true] {
            let look = dark ? "dark" : "light"
            try save("extra-live-\(look)", model, dark: dark, isControlling: true)
            try save("extra-click-\(look)", model, dark: dark)
            try save("extra-locked-\(look)", locked, dark: dark, isControlling: true)
            try save("extra-waiting-\(look)", model, .waiting, dark: dark)
            try save("extra-waiting-narrow-\(look)", long, .waiting, screen: "名字也特别特别长长到放不下的外接显示器", dark: dark, size: NSSize(width: 320, height: 200))
            try save("extra-reconnecting-\(look)", outage, .stale, dark: dark)
            try save("extra-narrow-\(look)", long, screen: "名字也特别特别长长到放不下的外接显示器", dark: dark, size: NSSize(width: 320, height: 200))
        }
    }
}

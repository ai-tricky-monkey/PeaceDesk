import AppKit
import PeaceDeskCore
import PeaceDeskLink
import SwiftUI
import XCTest
@testable import PeaceDeskControlKit

/// 应用主菜单，以及控制时不和那台 Mac 抢按键。
@MainActor final class ControllerUIMenuTests: XCTestCase {
    private let did = Recorder<ControllerAction>()
    private let didSession = Recorder<SessionAction>()
    private var showedDevices = 0
    private lazy var model = ControllerModel { [did] in did.record($0) }
    private lazy var menu = ControllerMenu.make(model: model) { [weak self] in self?.showedDevices += 1 }

    override func setUp() async throws { Offscreen.prepare() }

    private func item(_ title: String) throws -> NSMenuItem {
        func find(_ menu: NSMenu) -> NSMenuItem? { menu.items.lazy.compactMap { $0.title == title && $0.submenu == nil ? $0 : $0.submenu.flatMap(find) }.first }
        return try XCTUnwrap(find(menu), "菜单里没有「\(title)」")
    }

    private func choose(_ title: String) throws {
        let item = try item(title), menu = try XCTUnwrap(item.menu)
        menu.performActionForItem(at: menu.index(of: item))
    }

    private func column(_ title: String) throws -> NSMenu { try XCTUnwrap(menu.items.compactMap(\.submenu).first { $0.title == title }) }

    /// 用过别的 Mac 应用的人，先去「文件」里找关闭，去「显示」里找全屏。空的是横线。
    func testMenusAreAllThere() throws {
        XCTAssertEqual(menu.items.map { $0.submenu?.title }, ["PeaceDesk", "文件", "编辑", "显示", "连接", "窗口", "帮助"])
        for (title, items) in [
            ("PeaceDesk", ["关于 PeaceDesk", "", "设置…", "", "隐藏 PeaceDesk", "隐藏其他", "全部显示", "", "退出 PeaceDesk"]),
            ("文件", ["新建终端标签页", "关闭窗口"]),
            ("编辑", ["撤销", "重做", "", "剪切", "拷贝", "粘贴", "全选", "", "拷贝这个画面"]),
            ("显示", ["屏幕", "进入全屏幕", "小窗", "画面回到原来大小", "文件面板", "", "终端字体…", "用回系统字体"]),
            ("连接", ["打开终端", "把键盘收回来", "", "共用剪贴板", "听那台 Mac 的声音", "切换那台的输入法", "", "锁屏", "断开"]),
            ("窗口", ["最小化", "缩放", "", "我的 Mac", "换到下一台 Mac", "藏起所有 PeaceDesk 窗口", "", "前置全部窗口"]),
            ("帮助", ["使用说明", "常见问题", "", "反馈问题…"]),
        ] { XCTAssertEqual(try column(title).items.filter { !$0.isHidden || $0.hasSubmenu }.map(\.title), items, title) }
    }

    /// 系统要往这两栏里放自己的东西，指错了，开着的窗口就会列到「帮助」里去。
    func testTheSystemKnowsWhichMenuIsWhich() {
        let before = (NSApp.mainMenu, NSApp.windowsMenu, NSApp.helpMenu)
        defer { (NSApp.mainMenu, NSApp.windowsMenu, NSApp.helpMenu) = before }
        ControllerMenu.install(menu)
        XCTAssertTrue(NSApp.mainMenu === menu)
        XCTAssertEqual(NSApp.windowsMenu?.title, "窗口")
        XCTAssertEqual(NSApp.helpMenu?.title, "帮助")
    }

    func testHelpLeadsToOurPagesAndTheReport() throws {
        for title in ["使用说明", "常见问题", "反馈问题…"] { try choose(title) }
        XCTAssertEqual(did.take(), [.openWebPage(.guide), .openWebPage(.commonQuestions), .reportProblem])
    }

    /// 没有编辑菜单，地址输入框里就不能粘贴。
    func testTextFieldsCanCopyAndPaste() throws {
        for (title, key, action) in [("撤销", "z", "undo:"), ("剪切", "x", "cut:"), ("拷贝", "c", "copy:"), ("粘贴", "v", "paste:"), ("全选", "a", "selectAll:")] {
            let item = try item(title)
            XCTAssertEqual(item.keyEquivalent, key)
            XCTAssertEqual(item.action.map(NSStringFromSelector), action)
            XCTAssertNil(item.target, "要交给正在输入的那个框")
        }
    }

    /// 和别的 Mac 应用一样：第一栏，「关于」下面，按 ⌘, 打开。
    func testSettingsAreWhereEveryMacAppHasThem() throws {
        XCTAssertEqual(menu.items[0].submenu?.items.prefix(4).map(\.title), ["关于 PeaceDesk", "", "设置…", ""])
        let item = try item("设置…")
        XCTAssertEqual(item.keyEquivalent, ",")
        XCTAssertEqual(item.keyEquivalentModifierMask, .command)
        try choose("设置…")
        XCTAssertEqual(did.take(), [.showSettings])
    }

    /// 没有终端窗口在前面时，系统会自己把这一项变灰。
    func testATerminalTabCanBeOpenedFromTheMenu() throws {
        let item = try item("新建终端标签页")
        XCTAssertEqual(item.keyEquivalent, "t")
        XCTAssertEqual(item.action, #selector(NSResponder.newWindowForTab(_:)))
        XCTAssertNil(item.target)
        XCTAssertTrue(TerminalWindowController.instancesRespond(to: #selector(NSResponder.newWindowForTab(_:))))
        XCTAssertFalse(RemoteWindowController.instancesRespond(to: #selector(NSResponder.newWindowForTab(_:))), "远程窗口不接，按了不能有反应")
    }

    /// 字体只有终端窗口管，别的窗口在前面时系统会把这两项变灰。
    func testTheTerminalFontIsChangedFromTheMenu() throws {
        for (title, action) in [("终端字体…", #selector(TerminalWindowController.chooseTerminalFont)), ("用回系统字体", #selector(TerminalWindowController.useSystemFont))] {
            let item = try item(title)
            XCTAssertEqual(item.action, action)
            XCTAssertNil(item.target)
            XCTAssertFalse(RemoteWindowController.instancesRespond(to: action))
        }
    }

    func testTheListOfMacsCanBeBroughtBack() throws {
        try choose("我的 Mac")
        XCTAssertEqual(showedDevices, 1)
    }

    // MARK: 控制时不抢按键

    private lazy var session = {
        let session = RemoteSessionModel(id: .sample(1), hostName: "书房的 Mac mini") { [didSession] in didSession.record($0) }
        session.phase = .connected
        session.isControlling = true
        return session
    }()

    private let commandKeys = [("q", UInt16(12)), ("w", 13), ("c", 8), ("v", 9), ("a", 0), ("z", 6), ("m", 46), ("h", 4), ("0", 29), (",", 43)]

    /// 画面没收下的按键，系统会来问主菜单。控制时菜单一律说「不是我的」，按键才会回到画面那里，而不是退掉本机的应用。
    func testShortcutsBelongToThatMacWhileControlling() throws {
        let controller = RemoteWindowController(model: session, screenView: StandInPicture())
        (menu as! ControllerMenu.GuardedMenu).keyWindow = { controller.window }
        // 菜单要是没让开，真的「退出」会把跑测试的进程关掉，看起来反而像全部通过。
        try item("退出 PeaceDesk").action = #selector(NSApplication.arrangeInFront(_:))
        for (key, code) in commandKeys { XCTAssertFalse(menu.performKeyEquivalent(with: .pressing(key, code: code, flags: .command)), "⌘\(key) 被本机的菜单抢走了") }
        XCTAssertFalse(menu.performKeyEquivalent(with: .pressing("f", code: 3, flags: [.command, .control])))
        XCTAssertEqual(didSession.take(), [])
        XCTAssertEqual(showedDevices, 0)
    }

    func testStopShortcutStaysOnThisMac() {
        let controller = RemoteWindowController(model: session, screenView: StandInPicture())
        (menu as! ControllerMenu.GuardedMenu).keyWindow = { controller.window }
        XCTAssertTrue(menu.performKeyEquivalent(with: .pressing("\u{1B}", code: 53, flags: [.command, .option, .control])))
        XCTAssertEqual(didSession.take(), [.stopControlling])
        // 没按全就不算，那是要送过去的「强制退出」。
        XCTAssertFalse(menu.performKeyEquivalent(with: .pressing("\u{1B}", code: 53, flags: [.command, .option])))
        XCTAssertEqual(didSession.take(), [])
    }

    func testShortcutsWorkAgainOnceControlStops() throws {
        let controller = RemoteWindowController(model: session, screenView: StandInPicture())
        (menu as! ControllerMenu.GuardedMenu).keyWindow = { controller.window }
        session.isControlling = false
        XCTAssertTrue(menu.performKeyEquivalent(with: .pressing("0", code: 29, flags: .command)))
        XCTAssertEqual(showedDevices, 1)
        let stop = try item("把键盘收回来")
        XCTAssertFalse(controller.validateMenuItem(stop), "没在控制时是灰的")
        session.isControlling = true
        XCTAssertTrue(controller.validateMenuItem(stop))
    }

    /// 断线被发现的那一刻，人可能正给那台 Mac 按着 ⌘W、⌘Q。收下的话会关掉远程窗口，或者退出整个应用。
    func testShortcutsPressedAsTheConnectionDropsAreNotTakenHere() throws {
        let controller = RemoteWindowController(model: session, screenView: StandInPicture()), window = try XCTUnwrap(controller.window)
        (menu as! ControllerMenu.GuardedMenu).keyWindow = { window }
        // 没显示过的窗口不在响应链里，直接指给它。
        try item("关闭窗口").target = window
        try item("退出 PeaceDesk").action = #selector(NSApplication.arrangeInFront(_:))
        session.isControlling = false
        session.phase = .reconnecting(since: .now)
        for (key, code) in commandKeys { XCTAssertFalse(menu.performKeyEquivalent(with: .pressing(key, code: code, flags: .command)), "⌘\(key) 被本机的菜单抢走了") }
        XCTAssertEqual(didSession.take(), [])
        // 过了一会儿，就是看见断线了才按的。
        var isClosed = false
        controller.onClose = { isClosed = true }
        session.phase = .reconnecting(since: .now - 1)
        XCTAssertTrue(menu.performKeyEquivalent(with: .pressing("w", code: 13, flags: .command)))
        XCTAssertTrue(isClosed)
    }

    /// ⌘Tab 切回来，手还没离开 ⌘ 就按 W 或 Q：键盘正要过去，这一下不能关掉远程窗口、退出应用。
    func testShortcutsPressedJustBeforeControlBeginsAreNotTakenHere() throws {
        final class Hands { var holdCommand = true, areHere = true }
        let hands = Hands()
        let screen = RemoteScreenView(picture: NSView(), pictureRect: { .zero }, system: .init(
            isFocused: { _ in hands.areHere }, isKeyPressed: { hands.holdCommand && $0 == 0x37 }, pressedButtons: { 0 }, isSecureInputActive: { false }, isMenuOpen: { false },
            isCaptureAllowed: { false }, startCapture: { _ in nil }, localKeyboard: { LocalKeyboard(isCapsLockOn: false, inputSource: nil) }, restoreLocalKeyboard: { _ in }))
        session.isControlling = false
        session.hasPicture = true
        let controller = RemoteWindowController(model: session, screenView: screen), window = try XCTUnwrap(controller.window)
        (menu as! ControllerMenu.GuardedMenu).keyWindow = { window }
        try item("关闭窗口").target = window
        try item("退出 PeaceDesk").action = #selector(NSApplication.arrangeInFront(_:))
        var isClosed = false
        controller.onClose = { isClosed = true }

        XCTAssertTrue(window.makeFirstResponder(screen))
        screen.takeControlWhenReady()
        for (key, code) in commandKeys { XCTAssertFalse(menu.performKeyEquivalent(with: .pressing(key, code: code, flags: .command)), "⌘\(key) 被本机的菜单抢走了") }
        XCTAssertFalse(isClosed)
        XCTAssertTrue(menu.performKeyEquivalent(with: .pressing("\u{1B}", code: 53, flags: prefix)), "⌃⌥⌘ 开头的照常")
        XCTAssertEqual(didSession.take(), [.stopControlling])

        // 又切走了，键盘不过去了，菜单照常。
        hands.areHere = false
        screen.takeControlWhenReady()
        hands.holdCommand = false
        XCTAssertTrue(menu.performKeyEquivalent(with: .pressing("w", code: 13, flags: .command)))
        XCTAssertTrue(isClosed)
    }

    // MARK: ⌃⌥⌘ 开头的快捷键

    private let prefix: NSEvent.ModifierFlags = [.control, .option, .command]

    /// 菜单里写的键，就是真按的时候认的那个键。
    func testEveryPeaceDeskShortcutIsListed() throws {
        let listed: [(title: String, key: String, code: UInt16, shortcut: PeaceDeskShortcut)] = [
            ("把键盘收回来", "\u{1B}", 53, .releaseKeyboard), ("进入全屏幕", "\r", 36, .toggleFullScreen), ("小窗", "m", 46, .toggleMini), ("文件面板", "f", 3, .toggleFiles),
            ("打开终端", "t", 17, .openTerminal), ("藏起所有 PeaceDesk 窗口", "h", 4, .hideApplication), ("拷贝这个画面", "c", 8, .copyPicture), ("听那台 Mac 的声音", "s", 1, .toggleSound),
            ("画面回到原来大小", "0", 29, .showWholePicture),
        ]
        for (title, key, code, shortcut) in listed {
            let item = try item(title)
            XCTAssertEqual(item.keyEquivalent, key, title)
            XCTAssertEqual(item.keyEquivalentModifierMask, prefix, title)
            XCTAssertEqual(PeaceDeskShortcut(keyCode: code), shortcut, title)
            XCTAssertNil(item.target, "交给最前面的窗口：\(title)")
        }
        // 平常进全屏的 ⌃⌘F 照样管用，只是不再列一遍。
        let usual = try XCTUnwrap(column("显示").items.first { $0.action == #selector(NSWindow.toggleFullScreen(_:)) && $0.keyEquivalent == "f" })
        XCTAssertTrue(usual.isHidden && usual.allowsKeyEquivalentWhenHidden)
    }

    /// 不管前面是哪种窗口都能换。照键的位置认：有的键盘上那个键打出来的不是「`」。没得换时变灰，按了也不出声。
    func testSwitchingMacsWorksFromAnyWindow() throws {
        let controller = RemoteWindowController(model: session, screenView: StandInPicture()), item = try item("换到下一台 Mac"), menu = menu as! ControllerMenu.GuardedMenu
        XCTAssertEqual(item.keyEquivalent, "`")
        XCTAssertEqual(item.keyEquivalentModifierMask, prefix)
        func press(isRepeat: Bool = false) -> Bool {
            menu.performKeyEquivalent(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: prefix, timestamp: 0, windowNumber: 0, context: nil, characters: "<", charactersIgnoringModifiers: "<", isARepeat: isRepeat, keyCode: 0x32)!)
        }
        for count in [1, 2] {
            model.canShowNextMac = { count > 1 }
            item.menu?.update()
            XCTAssertEqual(item.isEnabled, count > 1)
        }
        menu.keyWindow = { controller.window }
        XCTAssertTrue(press())
        try choose("换到下一台 Mac")
        XCTAssertEqual(didSession.take(), [.showNextMac, .showNextMac], "从眼前这台往下数")
        menu.keyWindow = { nil }
        XCTAssertTrue(press())
        try choose("换到下一台 Mac")
        XCTAssertTrue(press(isRepeat: true), "按住不放只算一次")
        XCTAssertEqual(did.take(), [.showNextMac, .showNextMac])
        XCTAssertEqual(didSession.take(), [])
    }

    /// 有几块屏要打开菜单时才知道。只有一块就不列。
    func testScreensAreListedWhenThereAreSeveral() throws {
        let controller = RemoteWindowController(model: session, screenView: StandInPicture()), column = try column("显示"), screens = try XCTUnwrap(column.items.first { $0.title == "屏幕" })
        (menu as! ControllerMenu.GuardedMenu).keyWindow = { controller.window }
        func open() { column.delegate?.menuNeedsUpdate?(column) }
        session.displays = [.sample(1, "内建显示器", isMain: true)]
        open()
        XCTAssertTrue(screens.isHidden)
        session.displays.append(.sample(2, "外接显示器"))
        session.features = [.virtualDisplay]
        open()
        XCTAssertFalse(screens.isHidden)
        let list = try XCTUnwrap(screens.submenu), items = list.items.filter { !$0.isSeparatorItem }
        XCTAssertEqual(items.map(\.title), ["看哪块屏幕", "内建显示器 · 3024 × 1964", "外接显示器 · 3024 × 1964", "另建一块，和我的屏幕一样大", "另建一块，大小跟着窗口变"], "和工具栏上的「屏幕」一样")
        XCTAssertEqual(items.map(\.keyEquivalent), ["", "1", "2", "", ""])
        XCTAssertEqual(items.map(\.state), [.off, .on, .off, .off, .off])
        list.performActionForItem(at: list.indexOfItem(withTitle: "外接显示器 · 3024 × 1964"))
        XCTAssertEqual(session.request.display, 2)
        session.phase = .reconnecting(since: .now)
        open()
        XCTAssertEqual(screens.submenu?.items.contains { $0.state == .on && $0.isEnabled }, false, "断着的时候换不了")
    }

    /// 打开「屏幕」在的那一栏，不管是哪一栏。
    private func openedScreens() throws -> NSMenuItem {
        let screens = try XCTUnwrap(menu.items.compactMap(\.submenu).flatMap(\.items).first { $0.title == "屏幕" }), column = try XCTUnwrap(screens.menu)
        column.delegate?.menuNeedsUpdate?(column)
        return screens
    }

    /// 列出来的是上次打开菜单时最前面的那台。换到别的窗口再按 ⌃⌥⌘1，不能在背后换它的屏幕。
    func testNumbersDoNothingBehindOtherWindows() throws {
        let controller = RemoteWindowController(model: session, screenView: StandInPicture())
        (session.displays, session.showing) = ([.sample(1, "内建显示器", isMain: true), .sample(2, "外接显示器")], 2)
        (menu as! ControllerMenu.GuardedMenu).keyWindow = { controller.window }
        XCTAssertFalse(try openedScreens().isHidden)
        (menu as! ControllerMenu.GuardedMenu).keyWindow = { nil }
        XCTAssertFalse(menu.performKeyEquivalent(with: .pressing("1", code: 18, flags: prefix)))
        XCTAssertEqual(didSession.take(), [])
        XCTAssertTrue(try openedScreens().isHidden, "最前面的不是远程窗口")
    }

    /// 列出来的留到下次打开菜单。窗口关了，画面占着的几十兆内存要跟着还回去。
    func testTheMenuDoesNotKeepTheClosedPicture() throws {
        weak var picture: PictureView?
        try autoreleasepool {
            let view = try PictureView(), screen = RemoteScreenView(picture: view, pictureRect: { .zero }, system: .standIn)
            screen.magnifier = PictureMagnifier(picture: view, stage: screen)
            let session = RemoteSessionModel(id: .sample(1), hostName: "书房的 Mac mini"), controller = RemoteWindowController(model: session, screenView: screen)
            (session.phase, session.displays, picture) = (.connected, [.sample(1, "内建显示器", isMain: true), .sample(2, "外接显示器")], view)
            (menu as! ControllerMenu.GuardedMenu).keyWindow = { controller.window }
            XCTAssertFalse(try openedScreens().isHidden)
            (menu as! ControllerMenu.GuardedMenu).keyWindow = { nil }
            controller.close()
        }
        let end = Date.now.addingTimeInterval(2)
        while picture != nil, Date.now < end { autoreleasepool { _ = RunLoop.main.run(mode: .default, before: Date.now.addingTimeInterval(0.01)) } }
        XCTAssertNil(picture)
    }

    /// 画面没收下时菜单兜底，在不在控制都一样。按住不放只算一次。
    func testPeaceDeskShortcutsWorkWhetherOrNotControlling() {
        let controller = RemoteWindowController(model: session, screenView: StandInPicture())
        (menu as! ControllerMenu.GuardedMenu).keyWindow = { controller.window }
        session.features = [.files]
        for isControlling in [true, false] {
            session.isControlling = isControlling
            XCTAssertTrue(menu.performKeyEquivalent(with: .pressing("f", code: 3, flags: prefix)))
            XCTAssertEqual(session.files.isShown, isControlling)
        }
        let held = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: prefix, timestamp: 0, windowNumber: 0, context: nil, characters: "f", charactersIgnoringModifiers: "f", isARepeat: true, keyCode: 3)!
        XCTAssertTrue(menu.performKeyEquivalent(with: held))
        XCTAssertFalse(session.files.isShown)
    }

    /// 做不了的是灰的，正开着的打勾。
    func testItemsShowWhatCanBeDone() throws {
        let controller = RemoteWindowController(model: session, screenView: StandInPicture())
        func check(_ title: String, _ isEnabled: Bool, _ state: NSControl.StateValue = .off, line: UInt = #line) throws {
            let item = try item(title)
            XCTAssertEqual(controller.validateMenuItem(item), isEnabled, title, line: line)
            XCTAssertEqual(item.state, state, title, line: line)
        }
        for title in ["小窗", "文件面板", "打开终端", "听那台 Mac 的声音"] { try check(title, false) }
        session.hasPicture = true
        session.features = [.files, .sound]
        session.terminal = TerminalAccess(userName: "demo", hostKeys: [], isRemoteLoginOn: true, isKeyAuthorized: true)
        for title in ["小窗", "文件面板", "打开终端"] { try check(title, true) }
        session.files.isShown = true
        try check("文件面板", true, .on)
        controller.perform(.toggleMini)
        try check("小窗", true, .on)
        try check("文件面板", true)
        session.hasPicture = false
        try check("小窗", true, .on)
        try check("听那台 Mac 的声音", true, .on)
        controller.performShortcut(try item("听那台 Mac 的声音"))
        XCTAssertFalse(session.request.playsSound)
        try check("听那台 Mac 的声音", true)
        session.phase = .reconnecting(since: .now)
        try check("听那台 Mac 的声音", false)
    }

    func testOtherWindowsKeepTheirShortcuts() {
        (menu as! ControllerMenu.GuardedMenu).keyWindow = { nil }
        XCTAssertTrue(menu.performKeyEquivalent(with: .pressing("0", code: 29, flags: .command)))
        XCTAssertEqual(showedDevices, 1)
    }

    private var everyItem: [NSMenuItem] {
        func all(_ menu: NSMenu) -> [NSMenuItem] { menu.items.flatMap { [$0] + ($0.submenu.map(all) ?? []) } }
        return all(menu)
    }

    /// 自检：一个应用里不能有两项抢同一个快捷键。
    func testNoTwoItemsShareAShortcut() {
        let keys = everyItem.filter { !$0.keyEquivalent.isEmpty }.map { "\($0.keyEquivalentModifierMask.rawValue)-\($0.keyEquivalent)" }
        XCTAssertEqual(keys.count, Set(keys).count)
    }

    /// 记下选了菜单里的哪一项。
    private final class Hand: NSObject {
        var chosen: [String] = []
        @objc func choose(_ item: NSMenuItem) { chosen.append(item.title) }
    }

    /// PeaceDesk 用的那些键，按着 ⇧ 打出来的字符。
    private let shifted: [(String, UInt16)] = [("\u{1B}", 53), ("\r", 36), ("M", 46), ("F", 3), ("T", 17), ("H", 4), ("C", 8), ("S", 1), (")", 29), ("~", 0x32), ("!", 18)]

    /// 窗口比主菜单先被问到，工具栏的菜单里也写着这些键。没在控制时画面不收，会一直问到它们那里。
    func testAllFourModifiersChooseNothingInTheToolbar() throws {
        session.features = [.files, .sound, .clipboard]
        (session.hasPicture, session.displays, session.showing) = (true, [.sample(1, "内建显示器", isMain: true), .sample(2, "外接显示器")], 1)
        let picture = RemoteScreenView(picture: try PictureView(), pictureRect: { .zero }, system: .standIn)
        let controller = RemoteWindowController(model: session, screenView: picture), bare = RemoteWindowController(model: session, screenView: StandInPicture())
        for window in [controller.window!, bare.window!] { Offscreen(window).settle() }
        picture.isControlling = false
        for (key, code) in shifted { _ = controller.window!.performKeyEquivalent(with: .pressing(key, code: code, flags: prefix.union(.shift))) }
        XCTAssertEqual(didSession.take(), [])
        XCTAssertFalse(session.isMini)
        // 换一个什么都不收的画面，工具栏就认了：确实会问到它。
        XCTAssertTrue(bare.window!.performKeyEquivalent(with: .pressing("\r", code: 36, flags: prefix)))
        XCTAssertEqual(didSession.take(), [.toggleFullScreen])
    }

    /// 多按了 ⇧ 就不归 PeaceDesk，在不在控制都一样。没人收下的按键，系统会自己照菜单里写的键再对一遍；⎋ 和 ↩ 按着 ⇧ 也还是那个字符。
    func testAllFourModifiersChooseNothingInTheMenu() {
        let controller = RemoteWindowController(model: session, screenView: StandInPicture()), menu = menu as! ControllerMenu.GuardedMenu, hand = Hand()
        for item in everyItem where item.keyEquivalentModifierMask == prefix && !item.keyEquivalent.isEmpty { (item.target, item.action) = (hand, #selector(Hand.choose)) }
        for isControlling in [true, false] {
            session.isControlling = isControlling
            for window in [controller.window, nil] {
                menu.keyWindow = { window }
                for (key, code) in shifted { XCTAssertFalse(menu.performKeyEquivalent(with: .pressing(key, code: code, flags: prefix.union(.shift))), key) }
            }
        }
        XCTAssertEqual(didSession.take(), [])
        XCTAssertEqual(did.take(), [])
        XCTAssertEqual(hand.chosen, [])
        // 正好三个就认，锁着大写也一样。
        for flags in [prefix, prefix.union(.capsLock)] {
            menu.keyWindow = { nil }
            XCTAssertTrue(menu.performKeyEquivalent(with: .pressing("s", code: 1, flags: flags)))
            menu.keyWindow = { controller.window }
            XCTAssertTrue(menu.performKeyEquivalent(with: .pressing("\u{1B}", code: 53, flags: flags)))
        }
        XCTAssertEqual(hand.chosen, ["听那台 Mac 的声音", "听那台 Mac 的声音"])
        XCTAssertEqual(didSession.take(), [.stopControlling, .stopControlling])
    }

    // MARK: 「连接」

    /// 没有快捷键的几样，管的是最前面那个窗口连着的那台。最前面不是远程窗口、那台做不了，就是灰的。
    func testTheConnectionColumnIsAboutTheMacInFront() throws {
        let controller = RemoteWindowController(model: session, screenView: StandInPicture()), menu = menu as! ControllerMenu.GuardedMenu, column = try column("连接")
        func enabled() throws -> [String] {
            column.update()
            return ["共用剪贴板", "切换那台的输入法", "锁屏", "断开"].filter { title in column.items.first { $0.title == title }?.isEnabled == true }
        }
        session.features = [.clipboard]
        menu.keyWindow = { nil }
        XCTAssertEqual(try enabled(), [])
        menu.keyWindow = { controller.window }
        XCTAssertEqual(try enabled(), ["共用剪贴板", "切换那台的输入法", "锁屏", "断开"])
        for title in ["切换那台的输入法", "锁屏", "断开"] { try choose(title) }
        XCTAssertEqual(didSession.take(), [.switchInputSource, .lockScreen, .disconnect])
        session.features = []
        XCTAssertEqual(try enabled(), ["切换那台的输入法", "锁屏", "断开"])
        session.phase = .reconnecting(since: .now)
        XCTAssertEqual(try enabled(), ["断开"])
        session.phase = .ended(.byHost(.stoppedAtHost))
        XCTAssertEqual(try enabled(), [], "已经断了")
    }

    /// 两个方向一起开、一起关。只开着一个方向时打横线，点一下就都打开，和工具栏上的一样。
    func testTheClipboardIsSharedFromTheMenu() throws {
        let controller = RemoteWindowController(model: session, screenView: StandInPicture()), item = try item("共用剪贴板")
        (menu as! ControllerMenu.GuardedMenu).keyWindow = { controller.window }
        session.features = [.clipboard]
        for (sends, receives, state, shares) in [(false, false, NSControl.StateValue.off, true), (true, false, .mixed, true), (false, true, .mixed, true), (true, true, .on, false)] {
            (session.sendsClipboard, session.receivesClipboard) = (sends, receives)
            item.menu?.update()
            XCTAssertEqual(item.state, state)
            try choose("共用剪贴板")
            XCTAssertEqual([session.sendsClipboard, session.receivesClipboard], [shares, shares])
        }
        // 那台 Mac 不会，以前开着的也不算。
        (session.sendsClipboard, session.receivesClipboard, session.features) = (true, true, [])
        item.menu?.update()
        XCTAssertEqual(item.state, .off)
    }
}

/// 菜单栏打开来是什么样，给人看。平时跳过，要看时设 `PEACEDESK_SHOTS=<文件夹>` 再跑。
@MainActor final class ControllerUIMenuScreenshotTests: XCTestCase {
    override func setUp() async throws {
        try XCTSkipIf(Offscreen.shotsFolder == nil, "没设 PEACEDESK_SHOTS")
        Offscreen.prepare()
    }

    /// 远程窗口在前一张，「我的 Mac」在前一张。
    func testColumns() {
        let session = RemoteSessionModel(id: .sample(1), hostName: "书房的 Mac mini"), model = ControllerModel()
        (session.phase, session.hasPicture, session.isControlling, session.showing) = (.connected, true, true, 1)
        session.features = [.sound, .clipboard, .files]
        (session.sendsClipboard, session.receivesClipboard) = (true, false)
        session.displays = [.sample(1, "内建显示器", isMain: true), .sample(2, "工作室里那块名字特别特别长的外接显示器")]
        session.terminal = TerminalAccess(userName: "demo", hostKeys: [], isRemoteLoginOn: true, isKeyAuthorized: true)
        let remote = RemoteWindowController(model: session, screenView: StandInPicture()), devices = ControllerWindowController(model: model, privateNetworkAddresses: { [] })
        for (name, front) in [("remote", remote), ("devices", devices)] as [(String, NSWindowController)] {
            let menu = ControllerMenu.make(model: model, showDevices: {}) as! ControllerMenu.GuardedMenu
            menu.keyWindow = { front.window }
            var columns = menu.items.compactMap(\.submenu)
            for column in columns { open(column, over: front) }
            columns += columns.flatMap(\.items).compactMap(\.submenu).filter { !$0.items.isEmpty }
            let rows = [Array(columns.prefix(4)), Array(columns.dropFirst(4))]
            let picture = VStack(alignment: .leading, spacing: 20) {
                ForEach(rows, id: \.self) { row in
                    HStack(alignment: .top, spacing: 16) {
                        ForEach(row, id: \.self) { column in
                            VStack(alignment: .leading, spacing: 6) {
                                Text(verbatim: column.title).font(.headline)
                                MenuRows(items: column.items).frame(width: 260).overlay { RoundedRectangle(cornerRadius: 8).stroke(.separator) }
                            }
                        }
                    }
                }
            }
            for dark in [false, true] { Offscreen(picture, width: 1130, dark: dark).save("menubar-\(name)\(dark ? "-dark" : "")") }
        }
        remote.close()
    }

    /// 打开这一栏。没显示过的窗口不在响应链里，系统问不到它，所以照同样的次序自己问一遍：归谁管，现在能不能点。
    private func open(_ column: NSMenu, over front: NSWindowController) {
        column.delegate?.menuNeedsUpdate?(column)
        // SwiftUI 做的菜单自己管着每一项能不能点。
        guard column.autoenablesItems else { return }
        column.autoenablesItems = false
        for item in column.items {
            if let submenu = item.submenu {
                submenu.title = item.title
                open(submenu, over: front)
            } else if let action = item.action {
                let owner = [item.target as? NSObject, front.window, front, NSApp].compactMap(\.self).first { $0.responds(to: action) }
                item.isEnabled = (owner as? NSMenuItemValidation)?.validateMenuItem(item) ?? (owner != nil)
            }
        }
    }
}

import AppKit
import PeaceDeskCore
import PeaceDeskLink
import XCTest
@testable import PeaceDeskControlKit

/// 进出全屏，和全屏时从顶边滑出来的胶囊。
@MainActor final class ControllerUIFullScreenTests: XCTestCase {
    private let did = Recorder<SessionAction>()
    private let picture = StandInPicture()
    private lazy var model = {
        let model = RemoteSessionModel(id: .sample(1), hostName: "书房的 Mac mini") { [did] in did.record($0) }
        model.phase = .connected
        model.features = [.sound, .clipboard, .files]
        model.displays = [.sample(1, "内建显示器", isMain: true), .sample(2, "外接显示器")]
        model.showing = 1
        model.hasPicture = true
        model.isControlling = true
        model.terminal = TerminalAccess(userName: "demo", hostKeys: [], isRemoteLoginOn: true, isKeyAuthorized: true)
        return model
    }()

    // 时间、鼠标和键盘都由测试拨。
    private var now = 0.0, pointer = NSPoint(x: -5000, y: -5000), isButtonDown = false, modifiers: ModifierFlags = [], isFocused = true, reducesMotion = true
    private lazy var hands = FullScreenBar.System(now: { [unowned self] in now }, pointer: { [unowned self] in pointer }, isButtonDown: { [unowned self] in isButtonDown },
                                                  modifiers: { [unowned self] in modifiers }, isFocused: { [unowned self] _ in isFocused }, reducesMotion: { [unowned self] in reducesMotion })

    override func setUp() async throws { Offscreen.prepare() }

    // MARK: 胶囊什么时候出来

    private let chosen = Recorder<PeaceDeskShortcut>()
    /// 和屏幕一样宽，上面留一条，像有刘海的屏幕那样。
    private lazy var window = {
        let display = NSScreen.main?.frame ?? NSRect(x: 0, y: 0, width: 1512, height: 982)
        let window = NSWindow(contentRect: NSRect(x: display.minX, y: display.maxY - 540, width: display.width, height: 500), styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView!.wantsLayer = true
        return window
    }()
    private var stage: NSView { window.contentView! }
    private var middle: CGFloat { window.frame.width / 2 }
    private lazy var bar = FullScreenBar(content: FullScreenBarContent(model: model, window: RemoteWindowState()) { [chosen] in chosen.record($0) }, stage: stage, system: hands)

    /// 鼠标到画面里的这个地方，原点在左上角。
    private func movePointer(_ x: CGFloat, _ y: CGFloat) {
        pointer = NSPoint(x: window.frame.minX + x, y: window.frame.maxY - y)
        bar.mouseMoved(with: NSEvent.mouseEvent(with: .mouseMoved, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 0, pressure: 0)!)
    }

    /// 过了这么久。
    private func wait(_ seconds: TimeInterval) {
        now += seconds
        bar.look()
    }

    private func isShown(_ expected: Bool, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(bar.isShown, expected, message, file: file, line: line)
        // 收起后画面上什么都不能剩下，多一层就多一分延迟。
        XCTAssertEqual(stage.subviews.count, expected ? 1 : 0, message, file: file, line: line)
    }

    func testHoldingThePrefixBringsTheBarOut() {
        bar.start()
        (modifiers, bar.isPrefixHeld) = (PeaceDeskShortcut.prefix, true)
        wait(0.25)
        isShown(false, "多半是在按快捷键")
        wait(0.1)
        isShown(true)
        wait(5)
        isShown(true)
        bar.isPrefixHeld = false
        wait(0.05)
        isShown(false)
    }

    /// 按着的时候用掉了，就不是要看它。
    func testUsingAShortcutDoesNotBringTheBarOut() {
        bar.start()
        (modifiers, bar.isPrefixHeld) = (PeaceDeskShortcut.prefix, true)
        wait(0.2)
        bar.isPrefixHeld = false
        wait(1)
        isShown(false)
    }

    /// 有人把大写锁定改成一下按齐四个键，按住它是在给那台 Mac 按快捷键。
    func testHoldingAllFourModifiersDoesNotBringTheBarOut() {
        bar.start()
        (modifiers, bar.isPrefixHeld) = (PeaceDeskShortcut.prefix.union(.shift), true)
        wait(1)
        isShown(false)
        modifiers = PeaceDeskShortcut.prefix.union([.capsLock, .function])
        wait(0.05)
        isShown(false, "松开 ⇧ 才开始数")
        wait(0.4)
        isShown(true, "锁着大写、按着 fn 不算多按")
    }

    /// 开着菜单时松开，窗口收不到。要问键盘本身，不然它就一直留着了。
    func testTheBarNoticesThePrefixWasReleasedElsewhere() {
        bar.start()
        (modifiers, bar.isPrefixHeld) = (PeaceDeskShortcut.prefix, true)
        wait(0.4)
        isShown(true)
        modifiers = []
        wait(0.05)
        isShown(false)
    }

    func testRestingAtTheTopBringsTheBarOut() {
        bar.start()
        movePointer(middle, 1)
        wait(0.45)
        isShown(false, "只是路过")
        wait(0.1)
        isShown(true)
    }

    /// 那台 Mac 的菜单在左边，状态图标在右边，拖着东西经过顶上也很常见。
    func testTheBarStaysAwayFromTheRestOfTheMenuBar() {
        bar.start()
        for (x, y) in [(middle * 0.6, 1), (middle * 1.4, 1), (middle, 10)] as [(CGFloat, CGFloat)] {
            movePointer(x, y)
            wait(2)
            isShown(false, "\(x), \(y)")
        }
        isButtonDown = true
        movePointer(middle, 1)
        wait(2)
        isShown(false, "正拖着东西")
    }

    /// 有刘海的屏幕，全屏的窗口上面还有一条黑边。鼠标顶到头时已经在窗口外面了。
    func testThePointerCanGoAboveTheWindow() {
        bar.start()
        movePointer(middle, -10)
        wait(0.6)
        isShown(true)
    }

    func testTheBarLeavesWithThePointer() {
        bar.start()
        movePointer(middle, 1)
        wait(0.6)
        stage.layoutSubtreeIfNeeded()
        let place = stage.subviews[0].frame, bottom = stage.bounds.maxY - place.minY
        movePointer(middle, bottom + 15)
        wait(5)
        isShown(true, "还在旁边")
        movePointer(middle, bottom + 25)
        wait(0.05)
        isShown(false)
    }

    /// 停在三分之一的最边上也会叫出来，要走得到中间的胶囊上。到过以后，才算离它有多远。
    func testThePointerCanTravelToTheBar() {
        // 少几样，胶囊短一些，两头才空得出来。
        (model.features, model.displays) = ([], [])
        bar.start()
        let edge = window.frame.width / 3 + 5
        movePointer(edge, 1)
        wait(0.6)
        isShown(true)
        XCTAssertGreaterThan(stage.subviews[0].frame.minX, edge + 30)
        movePointer(edge + 5, 20)
        wait(0.05)
        isShown(true, "正在路上")
        movePointer(middle, 20)
        wait(0.05)
        movePointer(edge + 5, 20)
        wait(0.05)
        isShown(false)
    }

    /// 键盘不在那台 Mac 上时，菜单栏和标题栏都没有，胶囊是唯一看得见的出口。
    func testTheBarStaysWhileTheKeyboardIsHere() {
        bar.start()
        bar.isIdle = true
        isShown(false, "切回来的那一下，等修饰键松开就接上了")
        wait(0.6)
        isShown(true)
        movePointer(middle, 400)
        wait(60)
        isShown(true)
        isFocused = false
        bar.check()
        isShown(false, "正在用别的窗口")
        isFocused = true
        bar.check()
        wait(0.6)
        isShown(true)
        bar.isIdle = false
        wait(0.05)
        isShown(false)
    }

    func testTheBarOnlyWorksInFullScreen() {
        bar.isIdle = true
        movePointer(middle, 1)
        wait(2)
        isShown(false)
        bar.start()
        wait(0.6)
        isShown(true)
        bar.stop()
        isShown(false)
        wait(2)
        isShown(false)
        XCTAssertTrue(stage.trackingAreas.isEmpty)
    }

    /// 有动画时也要收得干净，收到一半又要出来就留着。
    func testTheBarIsGoneOnceItHasSlidAway() throws {
        try XCTSkipIf((CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool == true, "锁着屏时，系统不会说动画走完了")
        let screen = Offscreen(window)
        reducesMotion = false
        bar.start()
        (modifiers, bar.isPrefixHeld) = (PeaceDeskShortcut.prefix, true)
        wait(0.4)
        XCTAssertTrue(screen.wait { stage.subviews.first?.alphaValue == 1 })
        for isBack in [true, false] {
            bar.isPrefixHeld = false
            wait(0.05)
            XCTAssertFalse(bar.isShown)
            if isBack {
                bar.isPrefixHeld = true
                wait(0.4)
            }
            // 机器忙的时候，动画会晚一点才走完。
            screen.wait(upTo: isBack ? 0.4 : 5) { !isBack && stage.subviews.isEmpty }
            isShown(isBack)
        }
    }

    // MARK: 胶囊里有什么

    private func show(_ change: () -> Void = {}) -> Offscreen {
        change()
        bar.start()
        (modifiers, bar.isPrefixHeld) = (PeaceDeskShortcut.prefix, true)
        wait(0.4)
        let screen = Offscreen(window)
        screen.settle()
        return screen
    }

    func testTheBarShowsOnlyWhatThatMacCanDo() {
        let screen = show()
        XCTAssertEqual(screen.buttonNames, ["屏幕", "文件", "终端", "更多", "退出全屏"])
        model.displays.removeLast()
        model.features = []
        screen.settle()
        XCTAssertEqual(screen.buttonNames, ["终端", "更多", "退出全屏"])
        // 断了也要出得去。
        model.phase = .reconnecting(since: .now)
        screen.settle()
        XCTAssertEqual(screen.buttonNames, ["终端", "退出全屏"])
    }

    func testTheBarSaysHowToGoOn() {
        let screen = show()
        XCTAssertFalse(screen.says("点一下画面继续"))
        model.isControlling = false
        screen.settle()
        XCTAssertTrue(screen.says("点一下画面继续"))
        model.phase = .reconnecting(since: .now)
        screen.settle()
        XCTAssertFalse(screen.says("点一下画面继续"), "没连着，点了也没用")
    }

    func testTheBarsButtons() {
        let screen = show()
        for name in ["文件", "终端", "退出全屏"] { screen.press(name) }
        XCTAssertEqual(chosen.take(), [.toggleFiles, .openTerminal, .toggleFullScreen])
    }

    /// 按钮之间的空当、胶囊的边上也归它，不能点到下面那台 Mac 的菜单栏。
    func testNothingUnderTheBarCanBeClicked() {
        _ = show()
        let place = stage.subviews[0].frame.insetBy(dx: 1, dy: 1)
        for x in stride(from: place.minX, through: place.maxX, by: 3) {
            for y in [place.minY, place.midY, place.maxY] {
                XCTAssertTrue(stage.hitTest(NSPoint(x: x, y: y))?.isDescendant(of: stage.subviews[0]) == true, "\(x - place.minX), \(y - place.minY)")
            }
        }
    }

    /// 胶囊是按着 ⌃⌥⌘ 叫出来的，点它的时候手多半还没松开。⌃ 加点击算右键，所以点在它上面的当成没按着。
    func testClicksOnTheBarIgnoreThePrefix() {
        _ = show()
        let place = stage.subviews[0].frame
        func flags(at point: NSPoint) -> NSEvent.ModifierFlags {
            let click = NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [.control, .option, .command, .shift], timestamp: 5, windowNumber: window.windowNumber, context: nil,
                                           eventNumber: 7, clickCount: 2, pressure: 1)!
            let seen = bar.withoutPrefix(click)
            XCTAssertEqual([seen.locationInWindow, NSPoint(x: seen.timestamp, y: Double(seen.clickCount))], [point, NSPoint(x: 5, y: 2)], "别的都照原样")
            return seen.modifierFlags.intersection(.deviceIndependentFlagsMask)
        }
        XCTAssertEqual(flags(at: NSPoint(x: place.midX, y: place.midY)), .shift)
        XCTAssertEqual(flags(at: NSPoint(x: place.midX, y: place.minY - 5)), [.control, .option, .command, .shift], "点在画面上的要原样送过去")
    }

    /// 存几张图给人看。平时跳过，要看时设 `PEACEDESK_SHOTS=<文件夹>` 再跑。
    func testScreenshots() throws {
        try XCTSkipIf(Offscreen.shotsFolder == nil, "没设 PEACEDESK_SHOTS")
        window.setContentSize(NSSize(width: 1512, height: 944))
        picture.frame = stage.bounds
        stage.addSubview(picture)
        let screen = show()
        screen.save("bar")
        model.isControlling = false
        screen.settle()
        screen.save("bar-idle")
        (model.features, model.displays, model.terminal, model.phase) = ([], [], nil, .reconnecting(since: .now))
        screen.settle()
        screen.save("bar-least")
    }

    // MARK: 进出全屏

    private var toggled = 0, hidden = 0, miniaturized = 0, remembered: [DeviceID: Bool] = [:]
    private let note = Notification(name: NSWindow.didEnterFullScreenNotification)

    private func makeController(answer: RemoteWindowController.TransferChoice = .cancel) -> RemoteWindowController {
        var layout = RemoteWindowLayout.System()
        // 系统的动画换成立刻完成。
        layout.toggleFullScreen = { [unowned self] window in
            toggled += 1
            guard let controller = window.windowController as? RemoteWindowController else { return XCTFail("窗口没有主人") }
            if model.isFullScreen {
                controller.windowWillExitFullScreen(note)
                controller.windowDidExitFullScreen(note)
            } else {
                controller.windowWillEnterFullScreen(note)
                window.setFrame(NSRect(x: 0, y: 0, width: 1512, height: 944), display: false)
                controller.windowDidEnterFullScreen(note)
            }
        }
        layout.miniaturize = { [unowned self] _ in miniaturized += 1 }
        layout.hideApplication = { [unowned self] in hidden += 1 }
        layout.isFocused = { [unowned self] _ in isFocused }
        layout.wasFullScreen = { [unowned self] in remembered[$0] ?? false }
        layout.rememberFullScreen = { [unowned self] in remembered[$0] = $1 }
        layout.miniPlace = { _ in nil }
        layout.rememberMiniPlace = { _, _ in }
        return RemoteWindowController(model: model, screenView: picture, noticeLifetime: { _ in .seconds(4) }, system: .init(askAboutTransfers: { $2(answer) }, layout: layout, bar: hands))
    }

    func testFullScreenLeavesOnlyThePicture() throws {
        let controller = makeController(), window = try XCTUnwrap(controller.window), before = window.frame
        // 自动隐藏的话，鼠标去点那台 Mac 的菜单栏和程序坞时，本机的会先弹出来挡住。
        XCTAssertEqual(controller.window(window, willUseFullScreenPresentationOptions: []), [.fullScreen, .hideMenuBar, .hideDock])
        controller.perform(.toggleFullScreen)
        XCTAssertTrue(model.isFullScreen)
        XCTAssertEqual(window.toolbar?.isVisible, false)
        XCTAssertEqual(picture.convert(picture.bounds, to: window.contentView), window.contentView?.bounds)
        controller.perform(.toggleFullScreen)
        XCTAssertFalse(model.isFullScreen)
        XCTAssertEqual(window.toolbar?.isVisible, true)
        XCTAssertEqual(window.frame, before)
    }

    /// 提示和胶囊都贴着顶边。胶囊出来了要告诉提示，让到它下面。
    func testTipsAreToldWhenTheBarIsOut() throws {
        let controller = makeController(), screen = Offscreen(try XCTUnwrap(controller.window))
        controller.perform(.toggleFullScreen)
        XCTAssertFalse(controller.state.showsCapsule)
        model.isControlling = false
        screen.settle()
        now += 1
        XCTAssertTrue(screen.wait { controller.state.showsCapsule })
        controller.perform(.toggleFullScreen)
        XCTAssertFalse(controller.state.showsCapsule)
    }

    /// 全屏时藏掉工具栏，窗口的大小跟着变。这些都不是人摆的，不能记成大窗口的位置。
    func testFullScreenDoesNotOverwriteTheRememberedPlace() throws {
        let place = placeOnMainScreen(width: 800, height: 600), last = makeController()
        last.window!.setFrame(place, display: false)
        rememberPlace(of: last.window!, as: "PeaceDeskRemote-\(model.id)")
        last.close()
        let controller = makeController(), window = try XCTUnwrap(controller.window), name = window.frameAutosaveName
        XCTAssertNotEqual(name, "")
        controller.perform(.toggleFullScreen)
        XCTAssertEqual(window.frameAutosaveName, "")
        controller.perform(.toggleFullScreen)
        XCTAssertEqual(window.frameAutosaveName, name)
        XCTAssertEqual(window.frame, place)
    }

    func testAFailedTransitionLeavesTheWindowAsItWas() throws {
        let controller = makeController(), window = try XCTUnwrap(controller.window), before = window.frame
        controller.windowWillEnterFullScreen(note)
        controller.windowDidFailToEnterFullScreen(window)
        XCTAssertFalse(model.isFullScreen)
        XCTAssertEqual(window.toolbar?.isVisible, true)
        XCTAssertEqual(window.frame, before)
        controller.perform(.toggleFullScreen)
        controller.windowWillExitFullScreen(note)
        controller.windowDidFailToExitFullScreen(window)
        XCTAssertTrue(model.isFullScreen)
        XCTAssertEqual(window.toolbar?.isVisible, false)
        // 之后还能再试。
        controller.perform(.toggleFullScreen)
        XCTAssertFalse(model.isFullScreen)
    }

    /// 上次是全屏的，下次等画面出来、窗口也在最前面时自己进去。只替人做一次。
    func testFullScreenIsRememberedForEachMac() {
        remembered[model.id] = true
        model.hasPicture = false
        let controller = makeController(), screen = Offscreen(controller.window!)
        XCTAssertEqual(toggled, 0, "画面还没有")
        isFocused = false
        model.hasPicture = true
        screen.settle()
        XCTAssertEqual(toggled, 0, "人正在用别的窗口")
        isFocused = true
        controller.windowDidBecomeKey(note)
        XCTAssertTrue(model.isFullScreen)
        controller.perform(.toggleFullScreen)
        XCTAssertEqual(remembered[model.id], false, "人自己退出的")
        model.hasPicture = false
        screen.settle()
        model.hasPicture = true
        screen.settle()
        XCTAssertFalse(model.isFullScreen)
        controller.perform(.toggleFullScreen)
        XCTAssertEqual(remembered[model.id], true)
        XCTAssertNil(remembered[.sample(2)])
    }

    /// 全屏时直接关掉窗口，系统会先把它退出来。那不是人不要全屏了。
    func testClosingInFullScreenIsNotLeavingIt() {
        let controller = makeController()
        controller.perform(.toggleFullScreen)
        controller.windowWillClose(note)
        controller.windowWillExitFullScreen(note)
        controller.windowDidExitFullScreen(note)
        XCTAssertEqual(remembered[model.id], true)
    }

    /// 全屏的窗口藏不起来，也缩不进程序坞。先出来再做，回来时还是全屏。
    func testHidingAndMinimisingLeaveFullScreenFirst() {
        let controller = makeController(answer: .minimize)
        controller.perform(.hideApplication)
        XCTAssertEqual([hidden, toggled], [1, 0])
        model.files.transfers = [.init(name: "a.zip", direction: .toHost, state: .running(bytesPerSecond: 1))]
        for leave in [{ controller.perform(.hideApplication) }, { XCTAssertFalse(controller.windowShouldClose(controller.window!)) }] {
            if !model.isFullScreen { controller.perform(.toggleFullScreen) }
            leave()
            XCTAssertFalse(model.isFullScreen)
            XCTAssertEqual(remembered[model.id], true)
            controller.windowDidBecomeKey(note)
            XCTAssertTrue(model.isFullScreen)
        }
        XCTAssertEqual([hidden, miniaturized], [2, 1])
        // 回来以后人自己退出的，就不再替他进了。
        controller.perform(.toggleFullScreen)
        controller.windowDidBecomeKey(note)
        XCTAssertFalse(model.isFullScreen)
    }

    // MARK: 胶囊和窗口接在一起

    /// 全屏时收回键盘，要看得见怎么出去；接着控制就收起。画面上除了它什么都没有。
    func testTheBarFollowsTheKeyboardInFullScreen() throws {
        let controller = makeController(), screen = Offscreen(controller.window!), stage = try XCTUnwrap(picture.superview), quiet = stage.subviews.count
        controller.perform(.toggleFullScreen)
        model.isControlling = false
        screen.settle()
        now += 1
        XCTAssertTrue(screen.wait { stage.subviews.count == quiet + 1 })
        XCTAssertTrue(screen.buttonNames.contains("退出全屏"))
        screen.press("退出全屏")
        XCTAssertFalse(model.isFullScreen)
        XCTAssertEqual(stage.subviews.count, quiet)
        controller.perform(.toggleFullScreen)
        now += 1
        XCTAssertTrue(screen.wait { stage.subviews.count == quiet + 1 })
        model.isControlling = true
        XCTAssertTrue(screen.wait { stage.subviews.count == quiet })
    }
}

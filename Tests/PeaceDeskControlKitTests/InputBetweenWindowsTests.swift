import AppKit
@testable import PeaceDeskControlKit
import PeaceDeskCore
import XCTest

/// 同一台 Mac 开着两个窗口，旁边还有另一台的一个。窗口从不显示，谁在最前面由这里说了算，先后次序照系统的来。
@MainActor private final class Desk {
    /// 系统只管最前面那个窗口的光标矩形：重排一次，鼠标又不在它里面，光标就换回箭头。
    private final class Window: NSWindow {
        var needsCursorRects = false
        /// 系统自己排标题栏时也会叫，那些不算。
        override func invalidateCursorRects(for view: NSView) { if view is RemoteScreenView { needsCursorRects = true } }
    }

    static let main = 0, extra = 1, otherMac = 2

    let keyboard = FakeKeyboard()
    let windows: [NSWindow], views: [RemoteScreenView]
    /// 看得见的窗口，上面的在前。
    var visible: [NSWindow]
    /// 别的应用的窗口盖在最上面。
    var isCoveredByAnotherApp = false
    var isCaptureAllowed = false
    private(set) var front: NSWindow?
    private var isAppActive = false
    private var captures: [KeyboardCapture] = []
    /// 送出去的，照先后。送给另一台的前面写着「另一台」。
    private var sent: [String] = []

    init() {
        weak var desk: Desk?
        let keyboard = keyboard
        var system = RemoteScreenView.System.standIn
        system.isFocused = { desk?.front === $0 }
        system.isKeyPressed = { keyboard.pressed.contains($0) }
        system.isCaptureAllowed = { desk?.isCaptureAllowed ?? false }
        system.startCapture = {
            let capture = KeyboardCapture(receive: $0)
            desk?.captures.append(capture)
            return capture
        }
        system.topWindow = { point in desk?.isCoveredByAnotherApp == true ? nil : desk?.visible.first { NSMouseInRect(point, $0.frame, false) } }
        system.bringToFront = { desk?.bringToFront($0) }
        windows = ([0, 500, 1_000] as [CGFloat]).map { Window(contentRect: CGRect(x: $0, y: 100, width: 400, height: 240), styleMask: [.titled], backing: .buffered, defer: true) }
        views = windows.map { _ in RemoteScreenView(picture: NSView(), pictureRect: { CGRect(x: 50, y: 20, width: 300, height: 200) }, system: system) }
        visible = windows
        desk = self
        for (index, view) in views.enumerated() {
            windows[index].isReleasedWhenClosed = false
            windows[index].contentView = view
            view.display = index == Desk.extra ? 7 : 0
            if index != Desk.otherMac { view.siblings = { [unowned view] in desk?.views.prefix(2).filter { $0 !== view } ?? [] } }
            let to = index == Desk.otherMac ? "另一台 " : ""
            view.onInput = { desk?.sent.append(to + Self.words($0)) }
            view.onPointerMove = { [unowned view] x, y in desk?.sent.append("\(to)移 \(view.pointerDisplay): \(x) \(y)") }
        }
    }

    // MARK: 送出去的

    private static let modifiers: [(code: UInt16, flag: ModifierFlags, name: String)] = [
        (FakeKeyboard.control, .control, "⌃"), (FakeKeyboard.option, .option, "⌥"), (FakeKeyboard.shift, .shift, "⇧"), (FakeKeyboard.command, .command, "⌘"),
    ]

    private static func words(_ event: InputEvent) -> String {
        func names(_ flags: ModifierFlags) -> String { modifiers.filter { flags.contains($0.flag) }.map(\.name).joined() }
        return switch event {
        case .releaseAll: "全松开"
        case .key(let code, let isDown, _, _): (modifiers.first { $0.code == code }?.name ?? "键 \(code) ") + (isDown ? "↓" : "↑")
        case .button(let button, let isDown, _, let at, let flags): "\(names(flags))\(["左", "右", "中"][Int(button)])\(isDown ? "↓" : "↑") \(at.display): \(at.x) \(at.y)"
        case .scroll(let delta, let at, let flags): "\(names(flags))滚 \(at.display): \(delta.y) \(delta.phase) \(delta.momentumPhase)"
        default: "\(event)"
        }
    }

    func take() -> [String] {
        defer { sent = [] }
        return sent
    }

    // MARK: 键盘

    /// 新建的截获先看到，都不要的才交给最前面的窗口。
    func type(_ event: CGEvent) {
        guard !captures.reversed().contains(where: { $0.takes(event, type: event.type) }) else {
            // 截获到的，要到主线程的下一轮才交过来。
            let isDone = XCTestExpectation()
            DispatchQueue.main.async { isDone.fulfill() }
            return XCTAssertEqual(XCTWaiter().wait(for: [isDone], timeout: 5), .completed)
        }
        guard let view = views.first(where: { $0.window === front }), let event = NSEvent(cgEvent: event) else { return }
        switch event.type {
        case .flagsChanged: view.flagsChanged(with: event)
        case .keyUp: view.keyUp(with: event)
        default: view.keyDown(with: event)
        }
    }

    // MARK: 窗口

    func bringToFront(_ window: NSWindow) {
        guard window !== front else { return }
        resignFront()
        (front, isAppActive) = (window, true)
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
    }

    func switchToAnotherApp() {
        resignFront()
        isAppActive = false
        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: nil)
    }

    private func resignFront() {
        let old = front
        front = nil
        if let old { NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: old) }
    }

    // MARK: 鼠标

    /// 窗口里的位置，不给就是画面正中。
    func mouse(_ type: NSEvent.EventType, _ x: CGFloat = 200, _ y: CGFloat = 120) -> NSEvent {
        let flags = Self.modifiers.reduce(into: NSEvent.ModifierFlags()) { if keyboard.pressed.contains($1.code) { $0.insert(.init(rawValue: UInt($1.flag.rawValue))) } }
        return NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: y), modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0,
                                  context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
    }

    /// 点一下画面正中。
    ///
    /// 平常的左键，系统先把窗口带到前面，再问这一下要不要。只按着 ⌘ 的左键、右键和中键不动窗口，也不问，直接交过来。
    /// - Parameters:
    ///   - before: 按下以后、系统来处理之前的事。
    ///   - whilePressed: 还没抬起来的时候。
    func click(_ index: Int, _ down: NSEvent.EventType = .leftMouseDown, before: () -> Void = {}, whilePressed: () -> Void = {}) {
        let press = mouse(down), view = views[index], window = windows[index]
        before()
        if down == .leftMouseDown, press.modifierFlags.intersection([.shift, .control, .option, .command]) != .command, front !== window {
            bringToFront(window)
            guard view.acceptsFirstMouse(for: press) else { return }
        }
        if down == .leftMouseDown { window.makeFirstResponder(view) }
        switch down {
        case .leftMouseDown:
            view.mouseDown(with: press)
            whilePressed()
            view.mouseUp(with: mouse(.leftMouseUp))
        case .rightMouseDown:
            view.rightMouseDown(with: press)
            whilePressed()
            view.rightMouseUp(with: mouse(.rightMouseUp))
        default: XCTFail("\(down)")
        }
    }

    /// 登记过要移动的视图才收得到。
    func move(on index: Int, _ x: CGFloat = 200, _ y: CGFloat = 120) {
        let isWanted = views[index].trackingAreas.contains { isAppActive && $0.options.contains(.activeInActiveApp) || front === windows[index] && $0.options.contains(.activeInKeyWindow) }
        if isWanted { views[index].mouseMoved(with: mouse(.mouseMoved, x, y)) }
    }

    /// 系统把要重排的光标矩形排好。`index` 是鼠标在哪个窗口上。
    func layOutCursorRects(whilePointerIsOn index: Int) {
        for case let window as Window in windows where window.needsCursorRects {
            window.needsCursorRects = false
            if window === front, window !== windows[index] { NSCursor.arrow.set() }
        }
    }

    func scroll(_ index: Int, _ y: Int32, _ phase: CGScrollPhase? = nil, momentum: CGMomentumScrollPhase = .none) {
        let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: y, wheel2: 0, wheel3: 0)!
        event.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase?.rawValue ?? 0))
        event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: Int64(momentum.rawValue))
        for modifier in FakeKeyboard.modifiers where keyboard.pressed.contains(modifier.code) { event.flags.insert(.init(rawValue: modifier.bits)) }
        // 没有窗口的 CGEvent 转过来，位置是翻转后的屏幕坐标，所以先翻一次。
        event.location = CGPoint(x: 200, y: CGDisplayBounds(CGMainDisplayID()).height - 120)
        views[index].scrollWheel(with: NSEvent(cgEvent: event)!)
    }
}

/// 在同一台 Mac 的几个窗口之间来回，和在一个窗口里一样跟手；从别处过来的第一下照旧只用来接管。
@MainActor final class InputBetweenWindowsTests: XCTestCase {
    private lazy var desk = Desk()
    /// 那台 Mac 的一个看得见的光标。
    private let hand = CursorState.shape(CursorShape(png: NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                                          colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!.representation(using: .png, properties: [:])!,
                                                     width: 8, height: 8, hotSpotX: 0, hotSpotY: 0))
    private var main: RemoteScreenView { desk.views[Desk.main] }
    private var extra: RemoteScreenView { desk.views[Desk.extra] }

    /// 没有应用对象时系统光标是空的，一碰就崩。只创建，不激活。
    override func setUp() async throws {
        _ = NSApplication.shared
        NSCursor.arrow.set()
        desk.bringToFront(desk.windows[Desk.main])
        XCTAssertTrue(main.isControlling)
        main.cursor = .drawnInPicture
        desk.layOutCursorRects(whilePointerIsOn: Desk.main)
    }

    // MARK: 第一下就算数

    func testTheFirstClickInAnotherWindowOfTheSameMacCounts() {
        desk.click(Desk.extra)
        XCTAssertEqual(desk.take(), ["全松开", "移 7: 0.5 0.5", "左↓ 7: 0.5 0.5", "移 7: 0.5 0.5", "左↑ 7: 0.5 0.5"], "那边先松开，再按下")
        XCTAssertTrue(extra.isControlling && !main.isControlling)
        desk.click(Desk.main)
        XCTAssertEqual(desk.take(), ["全松开", "移 0: 0.5 0.5", "左↓ 0: 0.5 0.5", "移 0: 0.5 0.5", "左↑ 0: 0.5 0.5"])
        XCTAssertTrue(main.isControlling && !extra.isControlling)
    }

    /// 只按着 ⌘ 点时，系统不把窗口带到前面来，直接交过来。
    func testModifiersHeldWhileClickingAreHeldOverThereToo() {
        for (key, name) in [(FakeKeyboard.command, "⌘"), (FakeKeyboard.shift, "⇧"), (FakeKeyboard.option, "⌥"), (FakeKeyboard.control, "⌃")] {
            desk.bringToFront(desk.windows[Desk.main])
            _ = desk.take()
            desk.type(desk.keyboard.press(key))
            desk.click(Desk.extra)
            XCTAssertEqual(desk.take(), ["\(name)↓", "全松开", "\(name)↓", "移 7: 0.5 0.5", "\(name)左↓ 7: 0.5 0.5", "移 7: 0.5 0.5", "\(name)左↑ 7: 0.5 0.5"])
            XCTAssertTrue(desk.front === desk.windows[Desk.extra], "接下来打的字归这个窗口")
            desk.type(desk.keyboard.release(key))
            XCTAssertEqual(desk.take(), ["\(name)↑"])
            for _ in 0..<3 { extra.check() }
            XCTAssertEqual(desk.take(), [], "没有剩下还按着的")
        }
    }

    /// 在旧窗口里按下的键，抬起也由旧窗口的截获收着。
    func testAModifierTakenByTheOldWindowIsReleasedInTheNewOne() {
        desk.isCaptureAllowed = true
        desk.bringToFront(desk.windows[Desk.extra])
        desk.bringToFront(desk.windows[Desk.main])
        _ = desk.take()
        desk.type(desk.keyboard.press(FakeKeyboard.command))
        desk.click(Desk.extra)
        XCTAssertEqual(desk.take().prefix(3), ["⌘↓", "全松开", "⌘↓"])
        desk.type(desk.keyboard.release(FakeKeyboard.command))
        XCTAssertEqual(desk.take(), ["⌘↑"], "一直按着的话，接下来点什么都成了 ⌘ 点击")
        desk.type(desk.keyboard.press(4))
        desk.type(desk.keyboard.release(4))
        XCTAssertEqual(desk.take(), ["键 4 ↓", "键 4 ↑"])
    }

    /// 用右键点，系统也不把窗口带到前面来。
    func testARightClickCountsToo() {
        desk.move(on: Desk.extra)
        _ = desk.take()
        desk.click(Desk.extra, .rightMouseDown) { } whilePressed: { XCTAssertEqual(NSCursor.current, extra.pictureCursor, "按着的时候也是那台的光标") }
        XCTAssertEqual(desk.take(), ["全松开", "移 7: 0.5 0.5", "右↓ 7: 0.5 0.5", "移 7: 0.5 0.5", "右↑ 7: 0.5 0.5"])
        XCTAssertTrue(extra.isControlling && desk.front === desk.windows[Desk.extra])
    }

    /// 主窗口的键盘还停在文件面板里：从多开的窗口点回画面，这一下照样算数。
    func testTheFirstClickCountsEvenWhenTheFilePanelHadTheKeyboard() {
        final class Field: NSView { override var acceptsFirstResponder: Bool { true } }
        let field = Field()
        main.addSubview(field)
        desk.bringToFront(desk.windows[Desk.extra])
        desk.windows[Desk.main].makeFirstResponder(field)
        _ = desk.take()
        desk.click(Desk.main)
        XCTAssertEqual(desk.take(), ["全松开", "移 0: 0.5 0.5", "左↓ 0: 0.5 0.5", "移 0: 0.5 0.5", "左↑ 0: 0.5 0.5"])
    }

    /// 从别的应用点回来，人是冲着窗口来的。系统先把键盘还给刚才那个窗口也一样。
    func testTheClickThatComesBackFromAnotherAppOnlyTakesOver() {
        for returnsToOldWindow in [false, true] {
            desk.bringToFront(desk.windows[Desk.main])
            desk.switchToAnotherApp()
            _ = desk.take()
            desk.click(Desk.extra) { if returnsToOldWindow { desk.bringToFront(desk.windows[Desk.main]) } }
            XCTAssertEqual(desk.take(), returnsToOldWindow ? ["全松开"] : [])
            XCTAssertTrue(extra.isControlling)
            desk.click(Desk.extra)
            XCTAssertEqual(desk.take(), ["移 7: 0.5 0.5", "左↓ 7: 0.5 0.5", "移 7: 0.5 0.5", "左↑ 7: 0.5 0.5"], "接管以后照常")
        }
        // 只按着 ⌘ 点、用右键点别的应用后面的窗口，窗口不会到前面来，也就不接管。
        desk.switchToAnotherApp()
        _ = desk.take()
        _ = desk.keyboard.press(FakeKeyboard.command)
        desk.click(Desk.extra)
        _ = desk.keyboard.release(FakeKeyboard.command)
        desk.click(Desk.extra, .rightMouseDown)
        XCTAssertEqual(desk.take(), [])
        XCTAssertNil(desk.front)
    }

    func testAfterStoppingByHandTheFirstClickOnlyTakesOver() {
        main.isControlling = false
        desk.click(Desk.extra)
        XCTAssertEqual(desk.take(), ["全松开"])
        XCTAssertTrue(extra.isControlling)
        desk.click(Desk.main)
        XCTAssertEqual(desk.take(), ["全松开", "移 0: 0.5 0.5", "左↓ 0: 0.5 0.5", "移 0: 0.5 0.5", "左↑ 0: 0.5 0.5"], "人又在控制了，回到停过的那个也算数")
    }

    func testAnotherMacsWindowOnlyTakesOver() {
        desk.click(Desk.otherMac)
        XCTAssertEqual(desk.take(), ["全松开"])
        XCTAssertTrue(desk.views[Desk.otherMac].isControlling)
        desk.click(Desk.main)
        XCTAssertEqual(desk.take(), ["另一台 全松开"])
        XCTAssertTrue(main.isControlling)
    }

    /// 那块屏的画面断着，点它不能把键盘从好好的那个窗口拿走。
    func testAPictureThatIsNotLiveTakesNothing() {
        extra.canControl = { false }
        desk.click(Desk.extra, .rightMouseDown)
        XCTAssertTrue(main.isControlling && desk.front === desk.windows[Desk.main])
        XCTAssertEqual(desk.take(), [])
        desk.click(Desk.extra)
        XCTAssertFalse(extra.isControlling)
        XCTAssertEqual(desk.take(), ["全松开"])
    }

    // MARK: 不点也跟着

    func testThePointerIsFollowedOverTheOtherWindow() {
        desk.move(on: Desk.extra)
        desk.layOutCursorRects(whilePointerIsOn: Desk.extra)
        XCTAssertEqual(desk.take(), ["移 7: 0.5 0.5"])
        XCTAssertEqual(NSCursor.current, extra.pictureCursor)
        XCTAssertTrue(main.isControlling && !extra.isControlling && desk.front === desk.windows[Desk.main], "键盘还在原来的窗口")
        desk.type(desk.keyboard.press(4))
        desk.type(desk.keyboard.release(4))
        XCTAssertEqual(desk.take(), ["键 4 ↓", "键 4 ↑"])

        // 那边换了光标。最前面的窗口这时去重排自己的矩形，系统就把光标换回箭头了。
        main.cursor = hand
        desk.layOutCursorRects(whilePointerIsOn: Desk.extra)
        XCTAssertEqual(NSCursor.current, extra.pictureCursor)
        desk.move(on: Desk.extra, 380)
        XCTAssertEqual(desk.take(), ["移 7: 1.0 0.5"], "刚离开画面时也送一次")
        XCTAssertEqual(NSCursor.current, .arrow, "那边的光标可能是透明的")
        desk.move(on: Desk.extra, 390)
        XCTAssertEqual(desk.take(), [])
        desk.move(on: Desk.main)
        XCTAssertEqual(NSCursor.current, main.pictureCursor, "回来时已经是新的")
    }

    /// 键盘收回来，或者切到了别的应用，另一个画面上的光标也要还给本机。
    func testTheOtherWindowLetsGoOfThePointerToo() {
        let ways: [@MainActor () -> Void] = [{ [main] in main.isControlling = false }, { [desk] in desk.switchToAnotherApp() }]
        for stop in ways {
            desk.bringToFront(desk.windows[Desk.main])
            main.isControlling = true
            desk.move(on: Desk.extra)
            XCTAssertEqual(NSCursor.current, extra.pictureCursor)
            stop()
            XCTAssertEqual(NSCursor.current, .arrow)
            _ = desk.take()
            desk.move(on: Desk.extra, 210)
            XCTAssertEqual(desk.take(), [])
            XCTAssertEqual(NSCursor.current, .arrow)
        }
        desk.bringToFront(desk.windows[Desk.otherMac])
        _ = desk.take()
        desk.move(on: Desk.extra)
        XCTAssertEqual(desk.take(), [], "键盘在另一台那里")
    }

    /// 几个窗口叠着时，鼠标底下的每一个都可能收到移动。
    func testOnlyTheWindowOnTopFollowsThePointer() {
        desk.windows[Desk.extra].setFrameOrigin(desk.windows[Desk.main].frame.origin)
        func moveOverBoth() -> [String] {
            for index in [Desk.main, Desk.extra] { desk.move(on: index) }
            return desk.take()
        }
        XCTAssertEqual(moveOverBoth(), ["移 0: 0.5 0.5"])
        desk.visible.swapAt(0, 1)
        XCTAssertEqual(moveOverBoth(), ["移 7: 0.5 0.5"])
        // 上面又盖了一个，例如设置。
        let settings = NSWindow(contentRect: desk.windows[Desk.main].frame, styleMask: [.titled], backing: .buffered, defer: true)
        settings.isReleasedWhenClosed = false
        desk.visible.insert(settings, at: 0)
        desk.move(on: Desk.extra)
        XCTAssertEqual(desk.take(), [])
        desk.visible.removeFirst()
        desk.isCoveredByAnotherApp = true
        desk.move(on: Desk.extra)
        XCTAssertEqual(desk.take(), [])
        XCTAssertEqual(moveOverBoth(), ["移 0: 0.5 0.5"], "正在控制的那个照旧，全屏时系统也会在它上面放一个窗口")
    }

    /// 鼠标划到了另一个窗口上，这边知道它离开了，可能是在那边已经跟上以后。
    func testLeavingForTheOtherWindowDoesNotPullThePointerBack() {
        desk.move(on: Desk.main)
        _ = desk.take()
        desk.move(on: Desk.extra)
        desk.move(on: Desk.main, 700)
        XCTAssertEqual(desk.take(), ["移 7: 0.5 0.5"])
        XCTAssertEqual(NSCursor.current, extra.pictureCursor)
        desk.move(on: Desk.main)
        desk.move(on: Desk.extra, -300)
        XCTAssertEqual(desk.take(), ["移 0: 0.5 0.5"])
        XCTAssertEqual(NSCursor.current, main.pictureCursor)
        // 划到了窗口外面，停在那块屏的边上：藏起来的程序坞在那里。
        desk.move(on: Desk.extra)
        desk.move(on: Desk.extra, 440)
        XCTAssertEqual(desk.take(), ["移 7: 0.5 0.5", "移 7: 1.0 0.5"])
    }

    func testAPictureThatIsNotLiveDoesNotFollowThePointer() {
        extra.canControl = { false }
        desk.move(on: Desk.extra)
        XCTAssertEqual(desk.take(), [])
        XCTAssertEqual(NSCursor.current, .arrow)
    }

    /// 滚的是鼠标底下的那个，键盘留在原来的窗口，手上按着的也不带过去。
    func testScrollingTheOtherWindowLeavesTheKeyboardWhereItIs() {
        desk.type(desk.keyboard.press(FakeKeyboard.command))
        XCTAssertEqual(desk.take(), ["⌘↓"])
        for (y, phase) in [(0, .began), (-8, .changed), (0, .ended)] as [(Int32, CGScrollPhase)] { desk.scroll(Desk.extra, y, phase) }
        desk.scroll(Desk.extra, -3, momentum: .begin)
        desk.scroll(Desk.extra, 0, momentum: .end)
        XCTAssertEqual(desk.take(), ["移 7: 0.5 0.5", "滚 7: 0.0 1 0", "移 7: 0.5 0.5", "滚 7: -8.0 2 0", "移 7: 0.5 0.5", "滚 7: 0.0 4 0",
                                     "移 7: 0.5 0.5", "滚 7: -3.0 0 1", "移 7: 0.5 0.5", "滚 7: 0.0 0 3"])
        XCTAssertTrue(main.isControlling && !extra.isControlling && desk.front === desk.windows[Desk.main])
        desk.type(desk.keyboard.release(FakeKeyboard.command))
        XCTAssertEqual(desk.take(), ["⌘↑"])
    }
}

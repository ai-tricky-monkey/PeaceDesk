import AppKit
import PeaceDeskCore
@testable import PeaceDeskControlKit
import IOKit.hidsystem
import Synchronization
import XCTest

/// 一台假的本机：焦点、授权、键盘状态都由测试说了算。窗口从不显示，事件直接交给视图。
@MainActor
private final class Desk {
    let keyboard = FakeKeyboard()
    var isFocused = true, isCaptureAllowed = false, isLimitedToChosenApps = false, isSecureInputActive = false, isMenuOpen = false
    var pressedButtons = 0
    var localKeyboard = LocalKeyboard(isCapsLockOn: false, inputSource: "ABC")
    private(set) var restored: [LocalKeyboard] = []
    private(set) var captures: [KeyboardCapture] = []

    private(set) var inputs: [InputEvent] = []
    private(set) var moves: [PointerPosition] = []
    private(set) var controlling: [Bool] = []
    private(set) var hints: [InputHint?] = []
    private(set) var shortcuts: [PeaceDeskShortcut] = []
    private(set) var prefixes: [Bool] = []

    var pictureRect = CGRect(x: 50, y: 20, width: 300, height: 200)
    let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 400, height: 240), styleMask: [.titled, .miniaturizable], backing: .buffered, defer: true)
    let view: RemoteScreenView

    init() {
        weak var desk: Desk?
        let keyboard = keyboard
        view = RemoteScreenView(picture: NSView(), pictureRect: { desk?.pictureRect ?? .zero }, system: .init(
            isFocused: { _ in desk?.isFocused ?? false },
            isKeyPressed: { keyboard.pressed.contains($0) },
            pressedButtons: { desk?.pressedButtons ?? 0 },
            isSecureInputActive: { desk?.isSecureInputActive ?? false },
            isMenuOpen: { desk?.isMenuOpen ?? false },
            isCaptureAllowed: { desk?.isCaptureAllowed ?? false },
            isLimitedToChosenApps: { desk?.isLimitedToChosenApps ?? false },
            startCapture: { receive in
                // 没有开始截获，事件由测试直接交给它。
                let capture = KeyboardCapture(receive: receive)
                desk?.captures.append(capture)
                return capture
            },
            localKeyboard: { desk?.localKeyboard ?? LocalKeyboard(isCapsLockOn: false, inputSource: nil) },
            restoreLocalKeyboard: {
                desk?.restored.append($0)
                desk?.localKeyboard = $0
            }))
        window.isReleasedWhenClosed = false
        window.contentView = view
        desk = self
        view.onInput = { desk?.inputs.append($0) }
        view.onPointerMove = { desk?.moves.append(PointerPosition(sequence: desk!.view.pointerSequence, x: $0, y: $1)) }
        view.onControllingChange = { desk?.controlling.append($0) }
        view.onHint = { desk?.hints.append($0) }
        view.onShortcut = { desk?.shortcuts.append($0) }
        view.onPrefixChange = { desk?.prefixes.append($0) }
    }

    /// 窗口到最前面来，或者被别的窗口盖过去。
    func setFocused(_ isFocused: Bool) {
        self.isFocused = isFocused
        NotificationCenter.default.post(name: isFocused ? NSWindow.didBecomeKeyNotification : NSWindow.didResignKeyNotification, object: window)
    }

    /// 按着 ⌃⌥⌘ 再按这个键，然后全松开。
    func typeShortcut(_ code: UInt16) {
        let prefix = [FakeKeyboard.control, FakeKeyboard.option, FakeKeyboard.command]
        prefix.forEach { type(keyboard.press($0)) }
        type(keyboard.press(code), keyboard.release(code))
        prefix.forEach { type(keyboard.release($0)) }
    }

    /// 窗口坐标，原点在左下角。
    func mouse(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat, clicks: Int = 1, flags: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: y), modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                           eventNumber: 0, clickCount: clicks, pressure: 1)!
    }

    /// 没有窗口的 CGEvent 转过来，位置是翻转后的屏幕坐标，所以先翻一次。
    func fromCG(_ event: CGEvent, at x: CGFloat, _ y: CGFloat) -> NSEvent {
        event.location = CGPoint(x: x, y: CGDisplayBounds(CGMainDisplayID()).height - y)
        let result = NSEvent(cgEvent: event)!
        XCTAssertEqual(result.locationInWindow, NSPoint(x: x, y: y))
        return result
    }

    func otherButton(_ number: Int64, isDown: Bool) -> NSEvent {
        let event = CGEvent(mouseEventSource: nil, mouseType: isDown ? .otherMouseDown : .otherMouseUp, mouseCursorPosition: .zero, mouseButton: .center)!
        event.setIntegerValueField(.mouseEventButtonNumber, value: number)
        event.setIntegerValueField(.mouseEventClickState, value: 1)
        return fromCG(event, at: 200, 120)
    }

    func scroll(_ y: Int32, units: CGScrollEventUnit = .pixel, phase: CGScrollPhase? = nil, momentum: CGMomentumScrollPhase = .none, at point: CGPoint = CGPoint(x: 200, y: 120),
                holding flags: CGEventFlags = []) -> NSEvent {
        let event = CGEvent(scrollWheelEvent2Source: nil, units: units, wheelCount: 1, wheel1: y, wheel2: 0, wheel3: 0)!
        event.flags = flags
        event.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase?.rawValue ?? 0))
        event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: Int64(momentum.rawValue))
        return fromCG(event, at: point.x, point.y)
    }

    func startControlling() {
        view.isControlling = true
        clear()
    }

    /// 照系统的走法把按键交给视图：按着 ⌘ 时先问快捷键；抬起被系统扣下，只有本地监视器看得到。
    func type(_ events: CGEvent...) {
        for event in events.map({ NSEvent(cgEvent: $0)! }) {
            if event.type == .systemDefined || event.type == .keyUp && event.modifierFlags.contains(.command) {
                _ = view.takesFromMonitor(event)
            } else if event.type == .keyUp {
                XCTAssertFalse(view.takesFromMonitor(event))
                view.keyUp(with: event)
            } else if event.type == .flagsChanged {
                view.flagsChanged(with: event)
            } else if !event.modifierFlags.contains(.command) || !view.performKeyEquivalent(with: event) {
                view.keyDown(with: event)
            }
        }
    }

    func clear() {
        inputs.removeAll()
        moves.removeAll()
        controlling.removeAll()
        hints.removeAll()
        restored.removeAll()
        shortcuts.removeAll()
        prefixes.removeAll()
    }

    /// 键码，抬起记成负数；全部抬起记成 0。
    var strokes: [Int] {
        inputs.compactMap {
            switch $0 {
            case .key(let code, let isDown, _, _): isDown ? Int(code) : -Int(code)
            case .releaseAll: 0
            default: nil
            }
        }
    }

    var buttons: [String] {
        inputs.compactMap {
            guard case .button(let button, let isDown, let clicks, let at, _) = $0 else { return nil }
            return "\(button)\(isDown ? "↓" : "↑")\(clicks) \(at.x) \(at.y)"
        }
    }
}

@MainActor
final class InputScreenViewTests: XCTestCase {
    private lazy var desk = Desk()

    /// 没有应用对象时系统光标是空的，一碰就崩。只创建，不激活。
    override func setUp() async throws { _ = NSApplication.shared }

    private func letMainCatchUp(for seconds: Double = 0) {
        let done = expectation(description: "main")
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { done.fulfill() }
        wait(for: [done], timeout: 5)
    }

    /// 机器忙的时候定时会晚很多，所以等到发生为止，不按固定的时长等。
    private func waitUntil(_ happens: () -> Bool, line: UInt = #line) {
        let deadline = Date(timeIntervalSinceNow: 5)
        while !happens(), Date() < deadline { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01)) }
        XCTAssertTrue(happens(), line: line)
    }

    // MARK: 坐标

    func testPositionsAreRelativeToThePicture() {
        // 四周有黑边，还带小数：外接屏的缩放和视网膜屏都会这样。
        let picture = CGRect(x: 50.5, y: 20.25, width: 300, height: 200)
        let cases: [(CGPoint, Float, Float)] = [
            (CGPoint(x: 50.5, y: 220.25), 0, 0), (CGPoint(x: 350.5, y: 20.25), 1, 1), (CGPoint(x: 200.5, y: 120.25), 0.5, 0.5),
            (CGPoint(x: 51, y: 219.75), 0.5 / 300, 0.5 / 200), (CGPoint(x: 0, y: 0), 0, 1), (CGPoint(x: 9999, y: 9999), 1, 0),
            // 鼠标顶到头时停在最后一个点上，也要算到边。被控机的屏更大时，差这一点就弹不出藏起来的程序坞。
            (CGPoint(x: 349.5, y: 21.25), 1, 1), (CGPoint(x: 349, y: 21.75), 298.5 / 300, 198.5 / 200),
        ]
        for (point, x, y) in cases {
            let upright = RemoteScreenView.relativePosition(of: point, in: picture, isFlipped: false)
            XCTAssertEqual(upright?.x ?? -1, x, accuracy: 1e-6)
            XCTAssertEqual(upright?.y ?? -1, y, accuracy: 1e-6)
            // 翻转的坐标系里，同一个高度从上往下数。
            let mirrored = CGPoint(x: point.x, y: picture.minY + picture.maxY - point.y)
            let flipped = RemoteScreenView.relativePosition(of: mirrored, in: picture, isFlipped: true)
            XCTAssertEqual(flipped?.x ?? -1, x, accuracy: 1e-6)
            XCTAssertEqual(flipped?.y ?? -1, y, accuracy: 1e-6)
        }
        XCTAssertNil(RemoteScreenView.relativePosition(of: .zero, in: .zero, isFlipped: false), "还没有画面")
        XCTAssertNil(RemoteScreenView.relativePosition(of: .zero, in: .null, isFlipped: false))
    }

    // MARK: 鼠标

    /// 把窗口带到最前面的那一下、接管的那一下，可能正好落在那台 Mac 的一个按钮上，都不能送过去。同一台的几个窗口之间另算，见 `InputBetweenWindowsTests`。
    func testTheClickThatTakesControlIsNotSent() {
        XCTAssertFalse(desk.view.acceptsFirstMouse(for: desk.mouse(.leftMouseDown, 200, 120)))
        XCTAssertTrue(desk.view.hitTest(NSPoint(x: 200, y: 120)) === desk.view, "显示画面的子视图不能把点击截走")
        desk.view.mouseDown(with: desk.mouse(.leftMouseDown, 10, 10))
        desk.view.mouseUp(with: desk.mouse(.leftMouseUp, 10, 10))
        XCTAssertEqual(desk.controlling, [], "黑边不是画面")
        desk.view.mouseDown(with: desk.mouse(.leftMouseDown, 200, 120))
        desk.view.mouseDragged(with: desk.mouse(.leftMouseDragged, 230, 120))
        desk.view.mouseUp(with: desk.mouse(.leftMouseUp, 230, 120))
        XCTAssertEqual(desk.controlling, [true])
        XCTAssertTrue(desk.window.firstResponder === desk.view)
        XCTAssertTrue(desk.inputs.isEmpty && desk.moves.isEmpty, "按下、拖动和抬起都不发")
        desk.view.mouseDown(with: desk.mouse(.leftMouseDown, 200, 120))
        desk.view.mouseUp(with: desk.mouse(.leftMouseUp, 200, 120))
        XCTAssertEqual(desk.buttons, ["0↓1 0.5 0.5", "0↑1 0.5 0.5"])
    }

    /// 全屏时把鼠标顶到最上面点菜单栏：AppKit 的坐标里，屏幕最上面一行正好等于画面的上边界。
    func testTheTopmostRowBelongsToThePicture() {
        desk.startControlling()
        desk.view.mouseDown(with: desk.mouse(.leftMouseDown, 50, 220))
        XCTAssertEqual(desk.buttons, ["0↓1 0.0 0.0"])
        desk.clear()
        desk.view.mouseMoved(with: desk.mouse(.mouseMoved, 60, 220))
        desk.view.mouseMoved(with: desk.mouse(.mouseMoved, 80, 220))
        XCTAssertEqual(desk.moves.map(\.x), [10.0 / 300, 30.0 / 300])
        for (x, y) in [(200, 20), (350, 120)] as [(CGFloat, CGFloat)] { desk.view.rightMouseDown(with: desk.mouse(.rightMouseDown, x, y)) }
        XCTAssertTrue(desk.inputs.isEmpty, "下边和右边的界线已经是黑边了")
    }

    func testThePositionArrivesBeforeTheClick() {
        desk.startControlling()
        desk.view.mouseMoved(with: desk.mouse(.mouseMoved, 100, 120))
        desk.view.mouseDown(with: desk.mouse(.leftMouseDown, 200, 120))
        desk.view.mouseDragged(with: desk.mouse(.leftMouseDragged, 230, 120))
        XCTAssertEqual(desk.moves.map(\.x), [50.0 / 300, 0.5, 0.6])
        guard case .button(_, _, _, let at, _) = desk.inputs[0] else { return XCTFail() }
        XCTAssertEqual(at.x, 0.5)
        XCTAssertTrue(desk.moves[1].sequence < at.sequence && at.sequence < desk.moves[2].sequence, "移动和点击共用一个计数器，被控端才知道谁先谁后")
    }

    /// 切换标签页之类会重建视图，会话还是原来那个。
    func testARebuiltViewKeepsCounting() {
        var held = HeldInputs()
        for _ in 0..<2 {
            desk = Desk()
            desk.startControlling()
            for x in [100, 200, 300] as [CGFloat] { desk.view.mouseMoved(with: desk.mouse(.mouseMoved, x, 120)) }
            XCTAssertEqual(desk.moves.map { held.accept($0) }, [true, true, true], "被控端把新的移动当成旧的丢了，鼠标就不动")
        }
    }

    func testDoubleClicksAndEveryButton() {
        desk.startControlling()
        desk.view.mouseDown(with: desk.mouse(.leftMouseDown, 200, 120, clicks: 2))
        desk.view.mouseUp(with: desk.mouse(.leftMouseUp, 200, 120, clicks: 2))
        desk.view.rightMouseDown(with: desk.mouse(.rightMouseDown, 200, 120))
        desk.view.rightMouseUp(with: desk.mouse(.rightMouseUp, 200, 120))
        for number: Int64 in [2, 4] {
            desk.view.otherMouseDown(with: desk.otherButton(number, isDown: true))
            desk.view.otherMouseUp(with: desk.otherButton(number, isDown: false))
        }
        desk.view.otherMouseDown(with: desk.otherButton(32, isDown: true))
        XCTAssertEqual(desk.buttons.map { String($0.prefix(3)) }, ["0↓2", "0↑2", "1↓1", "1↑1", "2↓1", "2↑1", "4↓1", "4↑1"], "编号到 32 对方会当成坏数据")
    }

    func testDraggingPastTheEdgeKeepsGoing() {
        desk.startControlling()
        desk.view.mouseDown(with: desk.mouse(.leftMouseDown, 200, 120))
        // 黑边、窗口外面，都夹到边上继续发。
        desk.view.mouseDragged(with: desk.mouse(.leftMouseDragged, 20, 120))
        desk.view.mouseDragged(with: desk.mouse(.leftMouseDragged, -500, 900))
        desk.view.mouseDragged(with: desk.mouse(.leftMouseDragged, 900, -40))
        desk.view.mouseUp(with: desk.mouse(.leftMouseUp, 900, -40))
        XCTAssertEqual(desk.moves.dropFirst().map { [$0.x, $0.y] }, [[0, 0.5], [0, 0], [1, 1], [1, 1]])
        XCTAssertEqual(desk.buttons, ["0↓1 0.5 0.5", "0↑1 1.0 1.0"])
        desk.clear()
        desk.view.mouseDown(with: desk.mouse(.leftMouseDown, 20, 120))
        desk.view.mouseDragged(with: desk.mouse(.leftMouseDragged, 200, 120))
        desk.view.mouseUp(with: desk.mouse(.leftMouseUp, 200, 120))
        XCTAssertTrue(desk.inputs.isEmpty && desk.moves.isEmpty, "按在黑边上的不算")
    }

    /// 往外拖文件要跟着左键走，窗口外面也算。
    func testOnlyDragsWithTheLeftButtonAreFollowed() {
        var followed: [NSPoint] = []
        desk.view.onLeftDrag = { [unowned desk] in
            XCTAssertFalse(desk.moves.isEmpty, "先送过去，再说")
            followed.append($0.locationInWindow)
        }
        desk.startControlling()
        desk.view.rightMouseDown(with: desk.mouse(.rightMouseDown, 200, 120))
        desk.view.rightMouseDragged(with: desk.mouse(.rightMouseDragged, 210, 120))
        desk.view.rightMouseUp(with: desk.mouse(.rightMouseUp, 210, 120))
        desk.view.mouseDown(with: desk.mouse(.leftMouseDown, 20, 120))
        desk.view.mouseDragged(with: desk.mouse(.leftMouseDragged, 200, 120))
        XCTAssertEqual(followed, [], "右键不算，按在黑边上的也不算")
        desk.view.mouseDown(with: desk.mouse(.leftMouseDown, 200, 120))
        let outside = desk.mouse(.leftMouseDragged, 900, -40)
        desk.view.mouseDragged(with: outside)
        XCTAssertEqual(followed, [outside.locationInWindow])
        desk.view.mouseUp(with: desk.mouse(.leftMouseUp, 900, -40))
        desk.view.mouseDragged(with: outside)
        XCTAssertEqual(followed.count, 1)
    }

    func testMovingOutOfThePictureStopsAtTheEdge() {
        desk.view.mouseMoved(with: desk.mouse(.mouseMoved, 200, 120))
        XCTAssertTrue(desk.moves.isEmpty, "没在控制，不能动被控机的鼠标")
        desk.startControlling()
        for x in [300, 380, 390] as [CGFloat] { desk.view.mouseMoved(with: desk.mouse(.mouseMoved, x, 120)) }
        XCTAssertEqual(desk.moves.map(\.x), [250.0 / 300, 1], "划得快时最后一个点离边还远，要补到边上，被控机的程序坞才弹得出来；之后就不再跟着")
        desk.view.mouseMoved(with: desk.mouse(.mouseMoved, 200, 120))
        desk.view.mouseExited(with: desk.mouse(.mouseMoved, 200, -30))
        XCTAssertEqual(desk.moves.suffix(2).map(\.y), [0.5, 1])
    }

    func testALostMouseUpIsMadeUp() {
        desk.startControlling()
        desk.view.mouseDown(with: desk.mouse(.leftMouseDown, 200, 120))
        desk.pressedButtons = 1
        desk.view.check()
        XCTAssertEqual(desk.buttons, ["0↓1 0.5 0.5"])
        desk.pressedButtons = 0
        desk.view.check()
        XCTAssertEqual(desk.buttons, ["0↓1 0.5 0.5", "0↑1 0.5 0.5"])
        desk.view.mouseUp(with: desk.mouse(.leftMouseUp, 200, 120))
        XCTAssertEqual(desk.buttons.count, 2, "补过之后迟到的那次不再发")
    }

    func testClicksCarryTheModifiersHeld() {
        desk.startControlling()
        desk.type(desk.keyboard.press(FakeKeyboard.shift))
        desk.view.mouseDown(with: desk.mouse(.leftMouseDown, 200, 120, flags: [.command, .capsLock]))
        guard case .button(_, _, _, _, let flags) = desk.inputs.last else { return XCTFail() }
        XCTAssertEqual(flags.intersection([.command, .shift, .capsLock]), [.command, .shift])
    }

    /// 被控机的光标可能是透明的，留在画面外面，鼠标就看不见了。
    func testTheCursorIsGivenBackOutsideThePicture() {
        desk.view.cursor = .drawnInPicture
        desk.view.mouseDown(with: desk.mouse(.leftMouseDown, 200, 120))
        XCTAssertEqual(NSCursor.current, desk.view.pictureCursor)
        desk.view.mouseUp(with: desk.mouse(.leftMouseUp, 200, 120))
        desk.view.mouseDown(with: desk.mouse(.leftMouseDown, 200, 120))
        desk.view.mouseDragged(with: desk.mouse(.leftMouseDragged, 900, 120))
        desk.view.mouseUp(with: desk.mouse(.leftMouseUp, 900, 120))
        XCTAssertEqual(NSCursor.current, .arrow, "拖到外面才松手")
        desk.view.cursor = .hidden
        XCTAssertEqual(NSCursor.current, .arrow, "鼠标不在画面上，被控机换光标与它无关")
        desk.view.mouseMoved(with: desk.mouse(.mouseMoved, 200, 120))
        desk.view.cursor = .drawnInPicture
        XCTAssertEqual(NSCursor.current, desk.view.pictureCursor)
        desk.view.isControlling = false
        XCTAssertEqual(NSCursor.current, .arrow)
        desk.view.isControlling = true
        XCTAssertEqual(NSCursor.current, .arrow, "离开这段时间鼠标可能去了别处")
    }

    /// 盖在画面上的东西，例如全屏时的工具条：鼠标在它上面就归它，那边的不跟着动。
    func testThePointerOnSomethingOverThePictureStaysHere() {
        let stage = NSView(frame: desk.view.frame), bar = NSView(frame: NSRect(x: 150, y: 180, width: 100, height: 30)), clearLayer = PassThrough(frame: stage.bounds)
        desk.window.contentView = stage
        for view in [desk.view, clearLayer] { stage.addSubview(view) }
        desk.view.cursor = .drawnInPicture
        desk.startControlling()
        desk.view.mouseMoved(with: desk.mouse(.mouseMoved, 200, 120))
        stage.addSubview(bar)
        for x in [200, 210] as [CGFloat] { desk.view.mouseMoved(with: desk.mouse(.mouseMoved, x, 190)) }
        XCTAssertEqual(desk.moves.map(\.y), [0.5])
        XCTAssertEqual(NSCursor.current, .arrow, "那边的光标可能是透明的")
        desk.view.mouseMoved(with: desk.mouse(.mouseMoved, 200, 140))
        XCTAssertEqual(desk.moves.map(\.y), [0.5, 0.4], "让点击穿过去的那一层不算")
        // 按着拖过去的不能断在半路。
        desk.view.mouseDown(with: desk.mouse(.leftMouseDown, 200, 120))
        desk.view.mouseDragged(with: desk.mouse(.leftMouseDragged, 200, 190))
        XCTAssertEqual(desk.moves.last?.y, 30.0 / 200)
    }

    private final class PassThrough: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    // MARK: 滚动

    func testScrollingKeepsItsPhases() {
        desk.startControlling()
        desk.view.scrollWheel(with: desk.scroll(0, phase: .began))
        desk.view.scrollWheel(with: desk.scroll(-8, phase: .changed))
        desk.view.scrollWheel(with: desk.scroll(0, phase: .ended))
        desk.view.scrollWheel(with: desk.scroll(-6, momentum: .begin))
        // 惯性还没停，鼠标已经移到画面外了。
        desk.view.scrollWheel(with: desk.scroll(-3, momentum: .continuous, at: CGPoint(x: 5, y: 5)))
        desk.view.scrollWheel(with: desk.scroll(0, momentum: .end, at: CGPoint(x: 5, y: 5)))
        desk.view.scrollWheel(with: desk.scroll(-3, phase: .began, at: CGPoint(x: 5, y: 5)))
        desk.view.scrollWheel(with: desk.scroll(2, units: .line))
        let scrolls = desk.inputs.compactMap { if case .scroll(let delta, let at, _) = $0 { (delta, at) } else { nil } }
        XCTAssertEqual(scrolls.map(\.0), [
            ScrollDelta(x: 0, y: 0, isPrecise: true, phase: 1), ScrollDelta(x: 0, y: -8, isPrecise: true, phase: 2), ScrollDelta(x: 0, y: 0, isPrecise: true, phase: 4),
            ScrollDelta(x: 0, y: -6, isPrecise: true, momentumPhase: 1), ScrollDelta(x: 0, y: -3, isPrecise: true, momentumPhase: 2),
            ScrollDelta(x: 0, y: 0, isPrecise: true, momentumPhase: 3), ScrollDelta(x: 0, y: 2, isPrecise: false),
        ])
        XCTAssertTrue(scrolls.allSatisfy { $0.1.x == 0.5 && $0.1.y == 0.5 }, "鼠标不在画面上时，滚动留在原来的位置")
    }

    func testAnInterruptedScrollIsEnded() {
        for (interrupted, ending) in [(desk.scroll(-8, phase: .changed), ScrollDelta(x: 0, y: 0, isPrecise: true, phase: 4)),
                                      (desk.scroll(-8, momentum: .continuous), ScrollDelta(x: 0, y: 0, isPrecise: true, momentumPhase: 3))] {
            desk.startControlling()
            desk.view.scrollWheel(with: interrupted)
            desk.view.isControlling = false
            guard case .scroll(let last, _, _) = desk.inputs[1] else { return XCTFail() }
            XCTAssertEqual(last, ending, "不收尾，被控机上拉过头的页面弹不回来")
            XCTAssertEqual(desk.inputs.last, .releaseAll)
        }
        desk.startControlling()
        desk.view.scrollWheel(with: desk.scroll(0, phase: .ended))
        desk.view.isControlling = false
        XCTAssertEqual(desk.inputs.count, 2, "已经结束的不再补")
    }

    private var scrolls: [(delta: ScrollDelta, flags: ModifierFlags)] { desk.inputs.compactMap { if case .scroll(let delta, _, let flags) = $0 { (delta, flags) } else { nil } } }

    /// 鼠标停在画面上就能滚，不用先点。过去的只有滚动：键盘还在这边，手上按着的键也不带过去。
    func testScrollingNeedsNoClick() {
        let swipe: [(Int32, CGScrollPhase?, CGMomentumScrollPhase)] = [
            (0, .mayBegin, .none), (0, .began, .none), (-8, .changed, .none), (0, .ended, .none), (-6, nil, .begin), (-3, nil, .continuous), (0, nil, .end),
        ]
        for (y, phase, momentum) in swipe { desk.view.scrollWheel(with: desk.scroll(y, phase: phase, momentum: momentum, holding: .maskCommand)) }
        desk.view.scrollWheel(with: desk.scroll(2, units: .line, holding: .maskCommand))
        XCTAssertEqual(scrolls.map(\.delta.y), [0, 0, -8, 0, -6, -3, 0, 2])
        XCTAssertEqual(scrolls.map(\.delta.phase), [128, 1, 2, 4, 0, 0, 0, 0])
        XCTAssertEqual(scrolls.map(\.delta.momentumPhase), [0, 0, 0, 0, 1, 2, 3, 0])
        XCTAssertTrue(scrolls.allSatisfy { $0.flags.isEmpty })
        XCTAssertEqual(desk.inputs.count, scrolls.count)
        XCTAssertEqual(desk.moves.map(\.x), Array(repeating: 0.5, count: 8), "先把鼠标挪过去，滚的才是它底下的")
        XCTAssertTrue(!desk.view.isControlling && desk.controlling.isEmpty)
        // 点一下照旧只用来接管。
        desk.clear()
        desk.view.mouseDown(with: desk.mouse(.leftMouseDown, 200, 120))
        desk.view.mouseUp(with: desk.mouse(.leftMouseUp, 200, 120))
        XCTAssertEqual(desk.controlling, [true])
        XCTAssertTrue(desk.inputs.isEmpty)
    }

    /// 切走时手指还没停、惯性还没完，剩下的不能接着滚。
    func testTheRestOfASwipeStopsWhenSwitchingAway() {
        for (last, rest) in [(desk.scroll(-8, phase: .changed), [desk.scroll(-8, phase: .changed), desk.scroll(0, phase: .ended), desk.scroll(-6, momentum: .begin), desk.scroll(0, momentum: .end)]),
                             (desk.scroll(-8, momentum: .continuous), [desk.scroll(-3, momentum: .continuous), desk.scroll(0, momentum: .end)])] {
            desk.isFocused = true
            desk.startControlling()
            desk.view.scrollWheel(with: last)
            desk.setFocused(false)
            XCTAssertEqual(desk.inputs.count, 3, "滚动、收尾、全松开")
            desk.clear()
            for event in rest { desk.view.scrollWheel(with: event) }
            XCTAssertTrue(desk.inputs.isEmpty && desk.moves.isEmpty)
        }
        desk.view.scrollWheel(with: desk.scroll(-8, phase: .began))
        desk.view.scrollWheel(with: desk.scroll(0, phase: .ended))
        XCTAssertEqual(scrolls.count, 2, "重新滑的就算")
        desk.view.scrollWheel(with: desk.scroll(-8, phase: .changed))
        desk.view.scrollWheel(with: desk.scroll(0, phase: .ended))
        XCTAssertEqual(scrolls.count, 2, "从别处滑到一半过来的不算")
    }

    func testScrollingWithoutAClickStartsOnThePicture() {
        for phase in [CGScrollPhase.began, .changed] { desk.view.scrollWheel(with: desk.scroll(-8, phase: phase, at: phase == .began ? CGPoint(x: 5, y: 5) : CGPoint(x: 200, y: 120))) }
        XCTAssertTrue(desk.inputs.isEmpty && desk.moves.isEmpty, "从黑边上开始的")
        desk.view.scrollWheel(with: desk.scroll(-8, phase: .began))
        desk.view.scrollWheel(with: desk.scroll(-8, phase: .changed, at: CGPoint(x: 5, y: 5)))
        XCTAssertEqual(scrolls.count, 2, "从画面上开始的，送到它结束")
        XCTAssertEqual(desk.moves.count, 1)
        // 又从黑边上开始了一次，刚才那次还没结束。
        desk.view.scrollWheel(with: desk.scroll(-8, phase: .began, at: CGPoint(x: 5, y: 5)))
        XCTAssertEqual(scrolls.map(\.delta.phase), [1, 2, 4], "给它收尾")

        // 上面盖着东西，例如全屏时的工具条。
        let stage = NSView(frame: desk.view.frame), bar = NSView(frame: NSRect(x: 150, y: 100, width: 100, height: 40))
        desk.window.contentView = stage
        for view in [desk.view, bar] { stage.addSubview(view) }
        desk.clear()
        desk.view.scrollWheel(with: desk.scroll(-8, phase: .began))
        XCTAssertTrue(desk.inputs.isEmpty && desk.moves.isEmpty)
        bar.removeFromSuperview()
        desk.view.canControl = { false }
        desk.view.scrollWheel(with: desk.scroll(-8, phase: .began))
        XCTAssertTrue(desk.inputs.isEmpty && desk.moves.isEmpty, "断着、没有画面、缩成了小窗")
    }

    /// 没在控制，滚到一半画面断了：只补收尾。这时让那边全松开的话，别的窗口里按着的键也跟着松了。
    func testAScrollWithoutAClickIsEndedWhenThePictureGoes() {
        desk.view.scrollWheel(with: desk.scroll(-8, phase: .began))
        desk.view.canControl = { false }
        desk.view.pauseControlling()
        XCTAssertEqual(scrolls.map(\.delta.phase), [1, 4])
        XCTAssertEqual(desk.inputs.count, 2)
        desk.view.scrollWheel(with: desk.scroll(-8, phase: .changed))
        XCTAssertEqual(desk.inputs.count, 2)
    }

    // MARK: 键盘

    func testTypingGoesStraightToTheOtherMac() {
        desk.startControlling()
        let keyboard = desk.keyboard
        desk.type(keyboard.press(4), keyboard.hold(4), keyboard.release(4), keyboard.press(FakeKeyboard.shift), keyboard.press(1), keyboard.release(1), keyboard.release(FakeKeyboard.shift))
        XCTAssertEqual(desk.strokes, [4, 4, -4, 0x38, 1, -1, -0x38])
        XCTAssertEqual(desk.inputs[1], .key(code: 4, isDown: true, isRepeat: true, flags: ModifierFlags(rawValue: 0x100)))
        XCTAssertNil(desk.view.inputContext, "本机输入法不能介入")
    }

    /// AppKit 不把按着 ⌘ 时松开的键交给视图。
    func testNoOrderOfReleasingCommandLeavesAKeyDown() {
        let keyboard = desk.keyboard, command = FakeKeyboard.command
        desk.startControlling()
        desk.type(keyboard.press(command), keyboard.press(8), keyboard.release(8), keyboard.release(command))
        desk.type(keyboard.press(command), keyboard.press(8), keyboard.release(command), keyboard.release(8))
        desk.type(keyboard.press(command), keyboard.press(8), keyboard.press(9), keyboard.release(9), keyboard.release(command), keyboard.release(8))
        XCTAssertEqual(desk.strokes, [0x37, 8, -8, -0x37, 0x37, 8, -0x37, -8, 0x37, 8, 9, -9, -0x37, -8])
        for _ in 0..<2 { desk.view.check() }
        XCTAssertEqual(desk.strokes.count, 14, "没有剩下要补的")
    }

    /// 扣下的那一次什么都不发，它的重复和抬起也不发。两条路各来一次的，只问一次。
    func testAKeyHeldBackIsNotSent() {
        desk.isCaptureAllowed = true
        desk.startControlling()
        let keyboard = desk.keyboard, capture = desk.captures[0]
        var asked: [(UInt16, ModifierFlags)] = []
        desk.view.holdsBack = { signal, modifiers in
            guard signal.kind == .press(isRepeat: false), signal.code == 9 else { return false }
            asked.append((signal.code, modifiers))
            return true
        }
        let command = keyboard.press(FakeKeyboard.command), paste = keyboard.press(9)
        for event in [command, paste, keyboard.hold(9)] { XCTAssertTrue(capture.takes(event, type: event.type)) }
        letMainCatchUp()
        desk.type(paste)
        desk.type(keyboard.release(9), keyboard.press(8), keyboard.release(8), keyboard.release(FakeKeyboard.command))
        XCTAssertEqual(desk.strokes, [Int(FakeKeyboard.command), 8, -8, -Int(FakeKeyboard.command)])
        XCTAssertEqual(asked.map(\.0), [9])
        XCTAssertTrue(asked.first?.1.contains(.command) == true)
    }

    func testShortcutsStayWithLocalMenusWhenNotControlling() {
        _ = desk.keyboard.press(FakeKeyboard.command)
        let press = NSEvent(cgEvent: desk.keyboard.press(0x0D))!
        XCTAssertFalse(desk.view.performKeyEquivalent(with: press))
        desk.startControlling()
        XCTAssertTrue(desk.view.performKeyEquivalent(with: press), "否则 ⌘W 会关掉本机的窗口")
    }

    /// ⌃⌥⌘ 加这几个键归 PeaceDesk，在不在控制都一样，一个也不发过去。⌃⌥⌘9 没那么多屏也留下：不然多接一块屏，同一个组合就换了主人。
    func testShortcutsWorkWhetherOrNotControlling() {
        for isControlling in [true, false] {
            desk.view.isControlling = isControlling
            desk.clear()
            for code: UInt16 in [0x24, 0x2E, 0x03, 0x11, 0x04, 0x13, 0x19, 0x08, 0x01, 0x32, 0x1D] { desk.typeShortcut(code) }
            XCTAssertEqual(desk.shortcuts, [.toggleFullScreen, .toggleMini, .toggleFiles, .openTerminal, .hideApplication, .showDisplay(2), .showDisplay(9), .copyPicture, .toggleSound, .showNextMac, .showWholePicture])

            XCTAssertTrue(Set(desk.strokes.map(abs)).isSubset(of: [0x3B, 0x3A, 0x37]), "\(desk.strokes)")
        }
    }

    /// 那台 Mac 上摆窗口的应用爱用 ⌃⌥⌘←。PeaceDesk 用不上的都送过去；不在控制时还给本机。
    func testUnusedCombinationsGoToThatMac() {
        let left: UInt16 = 0x7B
        desk.startControlling()
        desk.typeShortcut(left)
        XCTAssertEqual(desk.strokes, [0x3B, 0x3A, 0x37, 0x7B, -0x7B, -0x3B, -0x3A, -0x37])
        let arrow = desk.inputs.compactMap { input -> ModifierFlags? in
            guard case .key(left, true, _, let flags) = input else { return nil }
            return flags
        }
        XCTAssertEqual(arrow.map { $0.isSuperset(of: [.control, .option, .command]) }, [true], "三个修饰键都要带着")
        desk.view.isControlling = false
        [FakeKeyboard.control, FakeKeyboard.option, FakeKeyboard.command].forEach { _ = desk.keyboard.press($0) }
        XCTAssertFalse(desk.view.performKeyEquivalent(with: NSEvent(cgEvent: desk.keyboard.press(left))!))
        XCTAssertEqual(desk.shortcuts, [])
    }

    /// 把大写锁定改成四键合一的人，拿 ⌃⌥⇧⌘M 在那台 Mac 上开应用。不能缩成小窗，也不能叫出全屏的工具条。
    func testAllFourModifiersBelongToThatMac() {
        let keyboard = desk.keyboard, four = [FakeKeyboard.control, FakeKeyboard.option, FakeKeyboard.shift, FakeKeyboard.command]
        desk.startControlling()
        four.forEach { desk.type(keyboard.press($0)) }
        desk.type(keyboard.press(0x2E), keyboard.hold(0x2E), keyboard.release(0x2E))
        four.forEach { desk.type(keyboard.release($0)) }
        XCTAssertEqual(desk.strokes, four.map(Int.init) + [0x2E, 0x2E, -0x2E] + four.map { -Int($0) })
        desk.view.isControlling = false
        four.forEach { _ = keyboard.press($0) }
        XCTAssertFalse(desk.view.performKeyEquivalent(with: NSEvent(cgEvent: keyboard.press(0x2E))!), "不在控制时还给本机")
        XCTAssertEqual(desk.shortcuts, [])
        XCTAssertEqual(desk.prefixes, [])
    }

    /// 同一次按键可能从两条路各来一次，按住不放还会一直重复。进出小窗做两遍就等于没做。
    func testAShortcutRunsOnce() {
        desk.isCaptureAllowed = true
        desk.startControlling()
        var ran = 0
        // 进了小窗就停下控制，另一条路上的同一次是在那之后才到的。
        desk.view.onShortcut = { [desk] _ in
            ran += 1
            desk.view.canControl = { false }
            desk.view.pauseControlling()
        }
        let keyboard = desk.keyboard, capture = desk.captures[0]
        for code in [FakeKeyboard.control, FakeKeyboard.option, FakeKeyboard.command] {
            let event = keyboard.press(code)
            XCTAssertTrue(capture.takes(event, type: event.type))
        }
        let press = keyboard.press(0x2E)
        XCTAssertTrue(capture.takes(press, type: press.type))
        letMainCatchUp()
        desk.type(press)
        desk.type(keyboard.hold(0x2E))
        XCTAssertEqual(ran, 1)
    }

    /// 换到下一台 Mac 以后，另一条路上的同一次会到那边的窗口里去，再算一次就又换回来了。
    func testAShortcutThatChangesWindowsRunsOnce() {
        let next = Desk()
        desk.isCaptureAllowed = true
        desk.startControlling()
        desk.view.onShortcut = { [desk] _ in
            desk.setFocused(false)
            next.setFocused(true)
        }
        let keyboard = desk.keyboard, capture = desk.captures[0]
        for code in [FakeKeyboard.control, FakeKeyboard.option, FakeKeyboard.command] {
            let event = keyboard.press(code)
            XCTAssertTrue(capture.takes(event, type: event.type))
        }
        let press = keyboard.press(0x32)
        XCTAssertTrue(capture.takes(press, type: press.type))
        letMainCatchUp()
        XCTAssertEqual(desk.strokes, [0x3B, 0x3A, 0x37, 0], "换走之前全松开了")
        next.type(press, keyboard.hold(0x32))
        XCTAssertEqual(next.shortcuts, [])
        next.type(keyboard.release(0x32), keyboard.press(0x32))
        XCTAssertEqual(next.shortcuts, [.showNextMac], "按着 ⌃⌥⌘ 再按一次，接着换")
    }

    /// 按住 ⌃⌥⌘ 会把全屏时的工具条叫出来。用它按完快捷键就不该再叫。
    func testHoldingThePrefixIsReported() {
        desk.startControlling()
        let keyboard = desk.keyboard
        desk.type(keyboard.press(FakeKeyboard.control), keyboard.press(FakeKeyboard.option))
        XCTAssertEqual(desk.prefixes, [])
        desk.type(keyboard.press(FakeKeyboard.command))
        XCTAssertEqual(desk.prefixes, [true])
        desk.type(keyboard.release(FakeKeyboard.option))
        XCTAssertEqual(desk.prefixes, [true, false])
        desk.type(keyboard.press(FakeKeyboard.option), keyboard.press(0x2E), keyboard.release(0x2E), keyboard.release(FakeKeyboard.command))
        XCTAssertEqual(desk.prefixes, [true, false, true, false])
        desk.type(keyboard.press(FakeKeyboard.command))
        desk.view.isControlling = false
        XCTAssertEqual(desk.prefixes, [true, false, true, false, true, false], "停下控制就算松开了，之后的不再经过这里")
    }

    /// 按着 ⌃⌥⌘ 在那台 Mac 上摆窗口，手会停一会儿。那不是要看工具条。
    func testUsingThePrefixOnThatMacIsReportedAsReleased() {
        desk.startControlling()
        let keyboard = desk.keyboard
        desk.type(keyboard.press(FakeKeyboard.control), keyboard.press(FakeKeyboard.option), keyboard.press(FakeKeyboard.command))
        XCTAssertEqual(desk.prefixes, [true])
        desk.type(keyboard.press(0x7B), keyboard.release(0x7B), keyboard.press(0x7C), keyboard.release(0x7C))
        XCTAssertEqual(desk.prefixes, [true, false])
    }

    func testStopShortcutStaysHere() {
        desk.startControlling()
        let keyboard = desk.keyboard
        desk.type(keyboard.press(FakeKeyboard.control), keyboard.press(FakeKeyboard.option), keyboard.press(FakeKeyboard.command), keyboard.press(FakeKeyboard.escape))
        XCTAssertFalse(desk.view.isControlling)
        XCTAssertEqual(desk.controlling, [false])
        XCTAssertEqual(desk.strokes, [0x3B, 0x3A, 0x37, 0], "Esc 不发，最后全部抬起")
        desk.type(keyboard.release(FakeKeyboard.command))
        XCTAssertEqual(desk.strokes.count, 4)
    }

    func testLostKeyUpsAreMadeUp() {
        desk.startControlling()
        desk.type(desk.keyboard.press(0x0D))
        desk.view.check()
        desk.view.check()
        XCTAssertEqual(desk.strokes, [0x0D], "还按着")
        desk.keyboard.pressed = []
        desk.isSecureInputActive = true
        for _ in 0..<3 { desk.view.check() }
        XCTAssertEqual(desk.strokes, [0x0D], "安全输入开着时问不到键盘的真实状态")
        desk.isSecureInputActive = false
        desk.view.check()
        XCTAssertEqual(desk.strokes, [0x0D])
        desk.view.check()
        XCTAssertEqual(desk.strokes, [0x0D, -0x0D])
    }

    // MARK: 自动开始控制

    /// 画面出来就能打字，切走再回来也接着打，都不用先点一下。
    func testControlFollowsTheWindowInFront() {
        desk.isFocused = false
        desk.view.takeControlWhenReady()
        XCTAssertFalse(desk.view.isControlling, "窗口不在最前面，先记着")
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: NSWindow())
        XCTAssertFalse(desk.view.isControlling, "来的是别的窗口")
        desk.setFocused(true)
        XCTAssertTrue(desk.view.isControlling)
        desk.setFocused(false)
        XCTAssertFalse(desk.view.isControlling)
        desk.setFocused(true)
        XCTAssertEqual(desk.controlling, [true, false, true])
        desk.view.pauseControlling()
        desk.view.canControl = { false }
        desk.setFocused(true)
        XCTAssertFalse(desk.view.isControlling, "还没有画面")
    }

    /// ⌘Tab 切回来的那一刻 ⌘ 还按着，它不能漏到那台 Mac 上。
    func testControlWaitsUntilTheModifiersAreReleased() {
        let command = desk.keyboard.press(FakeKeyboard.command)
        desk.setFocused(true)
        desk.type(command)
        letMainCatchUp(for: 0.15)
        XCTAssertFalse(desk.view.isControlling)
        desk.type(desk.keyboard.release(FakeKeyboard.command))
        waitUntil { desk.view.isControlling }
        desk.type(desk.keyboard.press(8), desk.keyboard.release(8))
        XCTAssertEqual(desk.strokes, [8, -8])
        // 等着的时候又切走了，就不等了。
        desk.setFocused(false)
        _ = desk.keyboard.press(FakeKeyboard.command)
        desk.setFocused(true)
        desk.setFocused(false)
        _ = desk.keyboard.release(FakeKeyboard.command)
        desk.isFocused = true
        letMainCatchUp(for: 0.15)
        XCTAssertFalse(desk.view.isControlling)
    }

    func testControlWaitsUntilTheMenuIsClosed() {
        desk.isMenuOpen = true
        desk.view.takeControlWhenReady()
        letMainCatchUp(for: 0.15)
        XCTAssertFalse(desk.view.isControlling, "键盘正归菜单用")
        desk.isMenuOpen = false
        waitUntil { desk.view.isControlling }
    }

    /// 自己停下的，是不想控制了。切走再回来也不能又开始，直到点一下画面。
    func testStoppingByHandLastsUntilThePictureIsClicked() {
        desk.startControlling()
        desk.typeShortcut(FakeKeyboard.escape)
        desk.setFocused(false)
        desk.setFocused(true)
        desk.view.takeControlWhenReady()
        XCTAssertFalse(desk.view.isControlling)
        desk.view.mouseDown(with: desk.mouse(.leftMouseDown, 200, 120))
        XCTAssertTrue(desk.view.isControlling)
        desk.setFocused(false)
        desk.setFocused(true)
        XCTAssertTrue(desk.view.isControlling)
    }

    private final class Field: NSView {
        override var acceptsFirstResponder: Bool { true }
    }

    /// 键盘停在文件面板里时不抢。点回画面就接上，那一下点击也不能送过去：系统先换键盘归谁，再把点击交过来。
    func testTheKeyboardIsNotTakenFromTheFilePanel() {
        let field = Field()
        desk.view.addSubview(field)
        desk.window.makeFirstResponder(field)
        desk.setFocused(true)
        XCTAssertFalse(desk.view.isControlling)
        desk.window.makeFirstResponder(desk.view)
        desk.view.mouseDown(with: desk.mouse(.leftMouseDown, 200, 120))
        desk.view.mouseUp(with: desk.mouse(.leftMouseUp, 200, 120))
        letMainCatchUp()
        XCTAssertEqual(desk.controlling, [true])
        XCTAssertEqual(desk.buttons, [])
        // 不是点回来的，例如面板收起来了。
        desk.window.makeFirstResponder(field)
        XCTAssertFalse(desk.view.isControlling)
        desk.window.makeFirstResponder(desk.view)
        waitUntil { desk.view.isControlling }
    }

    // MARK: 失去焦点

    func testLosingFocusReleasesEverything() {
        let center = NotificationCenter.default
        let ways: [(String, () -> Void)] = [
            ("窗口失去焦点", { [desk] in center.post(name: NSWindow.didResignKeyNotification, object: desk.window) }),
            ("应用切走", { center.post(name: NSApplication.didResignActiveNotification, object: nil) }),
            ("最小化", { [desk] in center.post(name: NSWindow.willMiniaturizeNotification, object: desk.window) }),
            ("焦点给了窗口里别的控件", { [desk] in desk.window.makeFirstResponder(nil) }),
            ("藏起来", { [desk] in desk.view.isHidden = true }),
            ("漏了通知，靠核对发现", { [desk] in desk.isFocused = false; desk.view.check() }),
            ("移出窗口", { [desk] in desk.window.contentView = NSView() }),
        ]
        for (name, lose) in ways {
            desk.isFocused = true
            desk.view.isHidden = false
            desk.startControlling()
            center.post(name: NSWindow.didResignKeyNotification, object: NSWindow())
            XCTAssertTrue(desk.view.isControlling, "\(name)之前，别的窗口与它无关")
            desk.type(desk.keyboard.press(0x0D))
            desk.view.mouseDown(with: desk.mouse(.leftMouseDown, 200, 120))
            lose()
            XCTAssertFalse(desk.view.isControlling, name)
            XCTAssertEqual(desk.inputs.last, .releaseAll, name)
            XCTAssertEqual(desk.controlling, [false], name)
            let count = desk.inputs.count
            _ = desk.keyboard.release(0x0D)
            desk.view.mouseDragged(with: desk.mouse(.leftMouseDragged, 200, 120))
            desk.view.mouseUp(with: desk.mouse(.leftMouseUp, 200, 120))
            XCTAssertEqual(desk.inputs.count, count, "\(name)：已经全部抬起，之后的不再发")
        }
    }

    /// ⌘Tab 切走时，应用看不到 ⌘ 是什么时候松开的，所以按记着的算，不问键盘。
    func testLeavingSaysWhetherCommandWasHeld() {
        let center = NotificationCenter.default, command = FakeKeyboard.command
        var left: [Bool] = []
        desk.view.onLeave = { left.append($0) }
        // ⌃⌥⌘ 是 PeaceDesk 自己的快捷键，它换到下一台、藏起窗口，都不是系统快捷键没送过去。
        let ways: [(keys: [UInt16], isHeld: Bool)] = [([], false), ([command], true), ([command, FakeKeyboard.shift], true), ([FakeKeyboard.option], false), ([FakeKeyboard.control, FakeKeyboard.option, command], false)]
        for (keys, isHeld) in ways {
            desk.setFocused(true)
            XCTAssertTrue(desk.view.isControlling)
            for key in keys { desk.type(desk.keyboard.press(key)) }
            desk.keyboard.pressed = []
            center.post(name: NSWindow.didResignKeyNotification, object: NSWindow())
            XCTAssertEqual(left, [], "别的窗口与它无关")
            // 应用切走时，这两样都会来。
            desk.setFocused(false)
            center.post(name: NSApplication.didResignActiveNotification, object: nil)
            XCTAssertEqual(left, [isHeld], "\(keys)")
            XCTAssertFalse(desk.view.isControlling)
            left = []
        }
        // 松开了才走的不算。
        desk.setFocused(true)
        desk.type(desk.keyboard.press(command), desk.keyboard.release(command))
        desk.setFocused(false)
        XCTAssertEqual(left, [false])
        // 人自己收回了键盘，之后去哪都与它无关。
        desk.setFocused(true)
        desk.typeShortcut(FakeKeyboard.escape)
        desk.type(desk.keyboard.press(command))
        desk.setFocused(false)
        XCTAssertEqual(left, [false])
    }

    func testControlNeedsFocus() {
        desk.isFocused = false
        desk.view.isControlling = true
        XCTAssertFalse(desk.view.isControlling, "窗口不在前面就截获，会把打在别的应用里的字送走")
        desk.view.mouseDown(with: desk.mouse(.leftMouseDown, 200, 120))
        XCTAssertTrue(desk.inputs.isEmpty && desk.controlling.isEmpty)
    }

    func testReleasingEverythingKeepsControl() {
        desk.startControlling()
        desk.type(desk.keyboard.press(0x0D))
        desk.view.releaseAll()
        XCTAssertEqual(desk.strokes, [0x0D, 0])
        XCTAssertTrue(desk.view.isControlling)
        desk.type(desk.keyboard.hold(0x0D), desk.keyboard.release(0x0D))
        XCTAssertEqual(desk.strokes, [0x0D, 0], "对方已经抬起了")
    }

    // MARK: 截获

    func testHintsTellWhyShortcutsStayHere() {
        desk.view.isControlling = true
        XCTAssertEqual(desk.hints, [.shortcutsStayLocal])
        desk.isLimitedToChosenApps = true
        desk.view.check()
        XCTAssertTrue(desk.captures.isEmpty, "没有授权时去建截获，系统会弹提示")
        (desk.isCaptureAllowed, desk.isLimitedToChosenApps) = (true, false)
        desk.view.check()
        XCTAssertEqual(desk.captures.count, 1, "刚给的授权，不用重新点画面")
        desk.isSecureInputActive = true
        desk.view.check()
        desk.isSecureInputActive = false
        desk.view.check()
        desk.view.capturesSystemShortcuts = false
        desk.view.capturesSystemShortcuts = true
        desk.view.isControlling = false
        XCTAssertEqual(desk.hints, [.shortcutsStayLocal, .onlyChosenAppsAllowed, nil, .secureInputActive, nil])
        XCTAssertEqual(desk.captures.count, 2)
    }

    /// 控制着的时候打开本机的菜单，方向键和 Esc 要能用在菜单上，不能被截走。
    func testAnOpenMenuGetsTheKeyboardBack() {
        let menu = NSMenu()
        desk.isCaptureAllowed = true
        desk.startControlling()
        desk.isMenuOpen = true
        NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: menu)
        let press = desk.keyboard.press(FakeKeyboard.escape)
        XCTAssertFalse(desk.captures[0].takes(press, type: press.type))
        desk.view.check()
        XCTAssertEqual(desk.captures.count, 1)
        desk.isMenuOpen = false
        NotificationCenter.default.post(name: NSMenu.didEndTrackingNotification, object: menu)
        XCTAssertEqual(desk.captures.count, 2, "菜单收起来就接着截")
        XCTAssertTrue(desk.view.isControlling)
        XCTAssertEqual(desk.hints, [], "只是让一让，不用提示")
    }

    /// 按着 ⌃⌥⌘ 叫出全屏的工具条，点开上面的菜单以后才松手：松手那一下归了菜单，这里看不到。
    func testModifiersReleasedWhileAMenuIsOpenDoNotLinger() {
        let menu = NSMenu(), keyboard = desk.keyboard, prefix = [FakeKeyboard.control, FakeKeyboard.option, FakeKeyboard.command]
        desk.startControlling()
        prefix.forEach { desk.type(keyboard.press($0)) }
        desk.isMenuOpen = true
        NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: menu)
        prefix.forEach { _ = keyboard.release($0) }
        desk.isMenuOpen = false
        NotificationCenter.default.post(name: NSMenu.didEndTrackingNotification, object: menu)
        XCTAssertEqual(desk.strokes, [0x3B, 0x3A, 0x37, -0x37, -0x3A, -0x3B])
        desk.type(keyboard.press(4), keyboard.release(4))
        XCTAssertEqual(desk.shortcuts, [], "只按了 H，不是要藏起所有窗口")
        XCTAssertEqual(desk.strokes.suffix(2), [4, -4])
    }

    func testABrokenCaptureIsReplaced() {
        desk.isCaptureAllowed = true
        desk.startControlling()
        desk.view.check()
        XCTAssertEqual(desk.captures.count, 1)
        desk.captures[0].hasFailed.store(true, ordering: .relaxed)
        desk.view.check()
        XCTAssertEqual(desk.captures.count, 2)
        XCTAssertEqual(desk.hints, [], "接上了就不用提示")
        desk.isCaptureAllowed = false
        desk.view.check()
        let press = desk.keyboard.press(8)
        XCTAssertFalse(desk.captures.last!.takes(press, type: press.type), "授权被收回")
        XCTAssertEqual(desk.hints, [.shortcutsStayLocal])
    }

    func testCapturedKeysAreSent() {
        desk.isCaptureAllowed = true
        desk.startControlling()
        let keyboard = desk.keyboard, capture = desk.captures[0]
        for event in [keyboard.press(0x37), keyboard.press(0x30), keyboard.release(0x30), keyboard.release(0x37)] {
            XCTAssertTrue(capture.takes(event, type: event.type))
        }
        letMainCatchUp()
        XCTAssertEqual(desk.strokes, [0x37, 0x30, -0x30, -0x37])
        desk.view.isControlling = false
        let press = keyboard.press(8)
        XCTAssertFalse(capture.takes(press, type: press.type), "停止控制后键盘立刻还给本机")
    }

    func testStopShortcutWorksWhileCapturing() {
        desk.isCaptureAllowed = true
        desk.startControlling()
        let keyboard = desk.keyboard, capture = desk.captures[0]
        for code in [FakeKeyboard.control, FakeKeyboard.option, FakeKeyboard.command, FakeKeyboard.escape] {
            let event = keyboard.press(code)
            XCTAssertTrue(capture.takes(event, type: event.type), "本机也不该收到")
        }
        letMainCatchUp()
        XCTAssertFalse(desk.view.isControlling)
        XCTAssertEqual(desk.strokes, [0x3B, 0x3A, 0x37, 0])
    }

    /// 回调停得太久，系统会放弃等待，把同一个按键照样交给应用，于是两条路各来一次。
    func testTheSameKeyIsNeverSentTwice() {
        desk.isCaptureAllowed = true
        desk.startControlling()
        let keyboard = desk.keyboard, capture = desk.captures[0]
        let command = keyboard.press(0x37), tab = keyboard.press(0x30)
        XCTAssertTrue(capture.takes(command, type: command.type))
        XCTAssertTrue(capture.takes(tab, type: tab.type))
        letMainCatchUp()
        desk.type(command, tab)
        XCTAssertEqual(desk.strokes, [0x37, 0x30])
        // 这次应用先收到，连抬起都处理完了，截获那份才到。
        let letter = keyboard.press(8)
        desk.type(letter, keyboard.release(8))
        XCTAssertTrue(capture.takes(letter, type: letter.type))
        letMainCatchUp()
        XCTAssertEqual(desk.strokes, [0x37, 0x30, 8, -8])
        // 停用期间的抬起从视图来，同样算数。
        desk.type(keyboard.release(0x30), keyboard.release(0x37))
        XCTAssertEqual(desk.strokes, [0x37, 0x30, 8, -8, -0x30, -0x37])
    }

    /// 只有同一个键、同一时刻的才是重复。键盘一次报告里可以有两个键，时刻相同；两条路的先后也说明不了什么。
    func testOnlyTheVeryKeyAlreadySentIsSkipped() {
        desk.isCaptureAllowed = true
        desk.startControlling()
        let keyboard = desk.keyboard, capture = desk.captures[0]
        let first = keyboard.press(8), second = keyboard.press(9), earlier = keyboard.press(11), later = keyboard.press(12)
        second.timestamp = first.timestamp
        desk.type(first, later)
        for event in [second, earlier] { XCTAssertTrue(capture.takes(event, type: event.type)) }
        letMainCatchUp()
        XCTAssertEqual(desk.strokes, [8, 12, 9, 11])
        // 别的程序合成的按键，时刻可能全都一样：连打两下不是重复，抬起更不能挡，否则就卡住了。
        desk.clear()
        let synthetic = [keyboard.press(14), keyboard.release(14), keyboard.press(14)], release = keyboard.release(14)
        for event in synthetic + [release] { event.timestamp = 1 }
        for event in synthetic { XCTAssertTrue(capture.takes(event, type: event.type)) }
        letMainCatchUp()
        desk.type(release)
        XCTAssertEqual(desk.strokes, [14, -14, 14, -14])
    }

    // MARK: 大写锁定

    func testCapsLockLeavesThisMacAsItWas() {
        desk.isCaptureAllowed = true
        desk.startControlling()
        let keyboard = desk.keyboard, capture = desk.captures[0]
        for event in [keyboard.systemKey(NX_KEYTYPE_CAPS_LOCK, isDown: true), keyboard.flipCapsLock(), keyboard.systemKey(NX_KEYTYPE_CAPS_LOCK, isDown: false)] {
            XCTAssertTrue(capture.takes(event, type: event.type))
        }
        // 键盘系统在截获之前就翻了锁定；没有截获时，输入法也会跟着切。
        desk.localKeyboard = LocalKeyboard(isCapsLockOn: true, inputSource: "拼音")
        waitUntil { !desk.restored.isEmpty }
        XCTAssertEqual(desk.inputs, [.capsLockKey(isDown: true), .capsLockKey(isDown: false)])
        XCTAssertEqual(desk.restored, [LocalKeyboard(isCapsLockOn: false, inputSource: "ABC")])
    }

    func testStoppingRestoresThisMacAtOnce() {
        desk.startControlling()
        desk.type(desk.keyboard.systemKey(NX_KEYTYPE_CAPS_LOCK, isDown: true), desk.keyboard.systemKey(NX_KEYTYPE_CAPS_LOCK, isDown: false))
        desk.localKeyboard.isCapsLockOn = true
        desk.view.isControlling = false
        XCTAssertEqual(desk.restored, [LocalKeyboard(isCapsLockOn: false, inputSource: "ABC")])
        desk.localKeyboard.isCapsLockOn = true
        letMainCatchUp(for: 0.3)
        XCTAssertEqual(desk.restored.count, 1, "不在控制了，用户自己按的不能改")
    }

    func testAnInputSourceTheUserPickedIsKept() {
        desk.startControlling()
        desk.localKeyboard.inputSource = "拼音"
        for _ in 0..<2 { desk.view.check() }
        desk.type(desk.keyboard.systemKey(NX_KEYTYPE_CAPS_LOCK, isDown: true))
        desk.localKeyboard.inputSource = "ABC"
        desk.view.isControlling = false
        XCTAssertEqual(desk.restored.map(\.inputSource), ["拼音"], "在菜单栏里自己换的，不算大写锁定键弄的")
    }

    /// 键盘系统先翻锁定，事件后到，每两秒一次的核对可能正好夹在中间。
    func testACheckJustBeforeCapsLockArrivesDoesNotKeepTheMess() {
        desk.startControlling()
        desk.localKeyboard.isCapsLockOn = true
        desk.view.check()
        desk.type(desk.keyboard.systemKey(NX_KEYTYPE_CAPS_LOCK, isDown: true), desk.keyboard.systemKey(NX_KEYTYPE_CAPS_LOCK, isDown: false))
        desk.view.isControlling = false
        XCTAssertEqual(desk.restored.map(\.isCapsLockOn), [false])
    }

    /// 没有截获时，系统未必把大写锁定键的按下和抬起交给应用，只看得到锁定翻转。
    func testACapsLockFlipAloneCountsAsATap() {
        desk.startControlling()
        desk.type(desk.keyboard.flipCapsLock())
        waitUntil { desk.inputs == [.capsLockKey(isDown: true), .capsLockKey(isDown: false)] }
        desk.type(desk.keyboard.flipCapsLock())
        letMainCatchUp(for: 0.2)
        XCTAssertEqual(desk.inputs.count, 2, "这次是我们自己改回去引起的")
    }

    /// 翻转和按键谁先到，要看系统。
    func testACapsLockPressCountsOnceWhateverTheOrder() {
        desk.isCaptureAllowed = true
        desk.startControlling()
        let keyboard = desk.keyboard
        func press(flipsFirst: Bool) {
            let down = keyboard.systemKey(NX_KEYTYPE_CAPS_LOCK, isDown: true), flip = keyboard.flipCapsLock(), up = keyboard.systemKey(NX_KEYTYPE_CAPS_LOCK, isDown: false)
            for events in [flipsFirst ? [flip, down] : [down, flip], [up]] {
                for event in events { XCTAssertTrue(desk.captures[0].takes(event, type: event.type)) }
                letMainCatchUp(for: 0.2)
            }
        }
        press(flipsFirst: true)
        XCTAssertEqual(desk.inputs, [.capsLockKey(isDown: true), .capsLockKey(isDown: false)])
        keyboard.isCapsLockOn = false
        press(flipsFirst: false)
        XCTAssertEqual(desk.inputs.count, 4)
        // 不截获之后按键从视图来，那边可能看不到这个键。
        desk.view.capturesSystemShortcuts = false
        keyboard.isCapsLockOn = false
        desk.type(keyboard.flipCapsLock())
        waitUntil { desk.inputs.count == 6 }
    }

    // MARK: 收尾

    func testNothingOutlivesTheView() {
        weak var view: RemoteScreenView?
        var capture: KeyboardCapture?
        autoreleasepool {
            var desk: Desk? = Desk()
            desk!.isCaptureAllowed = true
            desk!.view.isControlling = true
            view = desk!.view
            capture = desk!.captures[0]
            desk = nil
        }
        XCTAssertNil(view)
        let press = FakeKeyboard().press(8)
        XCTAssertEqual(capture?.takes(press, type: press.type), false, "视图没了还在截，整台机器就打不了字")
    }
}

@preconcurrency import ApplicationServices
import PeaceDeskCore
import PeaceDeskLink
import Foundation
import IOKit.hidsystem
import Synchronization

/// 把主控端的键鼠变成本机的系统事件。
///
/// 投递要按到达的先后，又不能占住会话的线程，所以都在 `queue` 上做。除了创建时给的闭包，所有状态只在 `queue` 上读写。
public final class InputInjector: InputInjecting, @unchecked Sendable {
    /// 滚动量来自网络，不设上限的话转成整数会溢出。
    private static let maxScroll: Float = 10_000
    private static let escape: UInt16 = 0x35

    private let pressCapsLock: @Sendable (_ isDown: Bool) -> Void
    private let post: @Sendable (CGEvent) -> Void
    private let displayBounds: @Sendable (_ display: UInt32) -> CGRect
    private let isCapsLockOn: @Sendable () -> Bool
    private let bringForward: @Sendable (_ point: CGPoint) -> Bool

    private let queue = DispatchQueue(label: "peacedesk.input.inject", qos: .userInteractive)
    private let source = CGEventSource(stateID: .hidSystemState)
    /// 只用来问某个键自带哪些标志。从不拿它投递，所以不会混进别的按键留下的状态。
    private let neutralSource = CGEventSource(stateID: .privateState)

    /// 没指定之前是 0，系统当作主屏。
    private var display = kCGNullDirectDisplay
    /// 最近一次投递的位置。
    private var pointer: CGPoint?
    /// 按着的鼠标键，和那次按下的编号。
    private var heldButtons: [UInt8: Int64] = [:]
    private var presses: Int64 = 0
    private var clickCount: UInt8 = 1
    /// 移动没有自己的修饰键，沿用最近一次知道的。
    private var modifiers: ModifierFlags = []
    private var unscrolled = (x: Float(0), y: Float(0))
    /// 遮着屏幕、压着本地键盘的时候才有。
    private var suppression: LocalKeyboardSuppression?
    private let confirmed = Atomic<UInt64>(0)

    /// 远程最近一次按下回车或者鼠标的时刻，`LinkClock` 的。锁屏界面上的密码就是这样交上去的。
    var confirmedAt: UInt64 { confirmed.load(ordering: .relaxed) }

    /// 替远程的人按了回车，没有经过这里。
    func noteConfirmation() { confirmed.store(LinkClock.now(), ordering: .relaxed) }

    /// - Parameter pressCapsLock: 大写锁定键按下和抬起时，在投递用的队列上按顺序调用。它要当成系统按键处理，见 `InputEvent.capsLockKey`。
    public convenience init(pressCapsLock: @escaping @Sendable (_ isDown: Bool) -> Void) {
        let capsLock = CapsLockState()
        self.init(pressCapsLock: pressCapsLock, post: { $0.post(tap: .cghidEventTap) }, displayBounds: { CGDisplayBounds($0) },
                  isCapsLockOn: { capsLock.isOn }, bringForward: { FrontmostApp.bringForward(ownerOfWindowAt: $0) })
    }

    /// - Parameter bringForward: 让这个位置上的应用到最前面来，返回来了没有。
    init(pressCapsLock: @escaping @Sendable (_ isDown: Bool) -> Void, post: @escaping @Sendable (CGEvent) -> Void,
         displayBounds: @escaping @Sendable (_ display: UInt32) -> CGRect, isCapsLockOn: @escaping @Sendable () -> Bool,
         bringForward: @escaping @Sendable (_ point: CGPoint) -> Bool) {
        self.pressCapsLock = pressCapsLock
        self.post = post
        self.displayBounds = displayBounds
        self.isCapsLockOn = isCapsLockOn
        self.bringForward = bringForward
        // 默认投递之后有一小段时间不理本机的键鼠，坐在被控机前的人会觉得卡。
        source?.localEventsSuppressionInterval = 0
    }

    // MARK: InputInjecting

    public func aim(at display: UInt32) {
        queue.async { [self] in self.display = display }
    }

    public func movePointer(to position: PointerPosition, heldButtons: [UInt8]) {
        queue.async { [self] in
            guard let point = point(at: position) else { return }
            postMove(to: point, dragging: heldButtons.min())
        }
    }

    public func inject(_ event: InputEvent) {
        queue.async { [self] in
            switch event {
            case .key(let code, let isDown, let isRepeat, let flags):
                postKey(code, isDown: isDown, isRepeat: isRepeat, flags: flags)
            case .button(let button, let isDown, let clickCount, let position, let flags):
                postButton(button, isDown: isDown, clickCount: clickCount, at: position, flags: flags)
            case .scroll(let delta, let position, let flags):
                postScroll(delta, at: position, flags: flags)
            case .gesture(let gesture, let position, let flags):
                postGesture(gesture, at: position, flags: flags)
            case .capsLockKey(let isDown):
                pressCapsLock(isDown)
            case .releaseAll, .pointerRested:
                // 按住了什么、停在哪，都由会话记着：它会换成一个个抬起，或者一次移动。
                break
            }
        }
    }

    public func cancelDrag(releasingAt start: PointerPosition) {
        queue.async { [self] in
            // 屏幕不见了就在原地松手，总不能一直按着。
            guard heldButtons[0] != nil, let point = point(at: start) ?? pointer else { return }
            // Esc 只会送给最前面的应用。最前面的不是在拖的那个，就会关掉别的东西，宁可不按。
            if bringForward(point) {
                for isDown in [true, false] { postKey(Self.escape, isDown: isDown, isRepeat: false, flags: []) }
                // 要等它真的取消了再松手。
                Thread.sleep(forTimeInterval: 0.08)
            }
            // Esc 万一没起作用，在按下的地方松手，也等于没有动过。
            postMove(to: point, dragging: 0)
            postMouse(.leftMouseUp, button: 0, clickCount: 1, at: point)
            heldButtons[0] = nil
        }
    }

    /// 正在看的屏幕上的这个位置，换成本机的坐标，连同那块屏幕占的地方。屏幕不见了是 nil。
    func locate(_ position: PointerPosition) async -> (point: CGPoint, screen: CGRect)? {
        await withCheckedContinuation { answer in
            queue.async { [self] in answer.resume(returning: point(at: position).map { ($0, displayBounds(display)) }) }
        }
    }

    /// 遮着屏幕时，不让这台 Mac 自己的键盘打进远程正在用的密码框，见 `LocalKeyboardSuppression`。
    func suppressLocalKeyboard(_ suppresses: Bool) {
        queue.async { [self] in
            guard suppresses != (suppression != nil), let source else { return }
            suppression = suppresses ? LocalKeyboardSuppression(on: source, queue: queue, post: post) : nil
        }
    }

    /// 投递别处造好的事件，在 `pressCapsLock` 里同步调用。
    ///
    /// 不是从 `source` 来的事件一投递，压着本地键盘的时间就按它的重新算，等于放开了。
    func postPrepared(_ event: CGEvent) {
        if suppression != nil { event.setSource(source) }
        post(event)
    }

    // MARK: 键盘

    private func postKey(_ code: UInt16, isDown: Bool, isRepeat: Bool, flags: ModifierFlags) {
        // 键码都在一个字节以内，更大的只能是坏数据，系统却会照收。
        guard code <= 0xFF, code != HeldInputs.capsLockKey,
              let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: isDown) else { return }
        event.flags = systemFlags(flags)
        if isDown, code == 36 || code == 76 { noteConfirmation() }
        // 系统按键码认出修饰键，造出来就是这个类型。
        if event.type == .flagsChanged {
            modifiers = flags
        } else {
            event.flags.formUnion(ownFlags(of: code))
            event.setIntegerValueField(.keyboardEventAutorepeat, value: isRepeat ? 1 : 0)
        }
        post(event)
    }

    /// 方向键、功能键和小键盘自带的标志。少了它们 ⌃方向键不生效，而断线时补的抬起不带任何标志。
    private func ownFlags(of code: UInt16) -> CGEventFlags {
        CGEvent(keyboardEventSource: neutralSource, virtualKey: code, keyDown: true)?.flags
            .intersection([.maskNumericPad, .maskSecondaryFn, .maskHelp]) ?? []
    }

    /// 标志必须每次写全：事件造出来时会继承之前留下的，残留的 fn 会让后面的字母变成地球键快捷键。
    ///
    /// 大写锁定以本机为准，主控端的与这里无关；标志里没有它，锁定开着打出来也是小写。
    private func systemFlags(_ flags: ModifierFlags) -> CGEventFlags {
        let flags = CGEventFlags(rawValue: UInt64(flags.subtracting(.capsLock).rawValue))
        return isCapsLockOn() ? flags.union(.maskAlphaShift) : flags
    }

    // MARK: 鼠标

    /// 屏幕不见了就返回 nil。
    private func point(at position: PointerPosition) -> CGPoint? {
        // 没说是哪块屏的，就是会话正在看的那块。
        let bounds = displayBounds(position.display == 0 ? display : position.display)
        guard bounds.width >= 1, bounds.height >= 1 else { return nil }
        // 右边和下边再过去一点就是相邻的屏，最远只能到最后一个点。
        return CGPoint(x: min(bounds.maxX - 1, bounds.minX + CGFloat(position.x) * bounds.width),
                       y: min(bounds.maxY - 1, bounds.minY + CGFloat(position.y) * bounds.height))
    }

    /// `button` 是按着拖的键，同时按着几个时和系统一样先算左键、再算右键。
    private func postMove(to point: CGPoint, dragging button: UInt8?) {
        switch button {
        case nil: postMouse(.mouseMoved, button: 0, clickCount: 0, at: point)
        case 0: postMouse(.leftMouseDragged, button: 0, clickCount: clickCount, at: point)
        case 1: postMouse(.rightMouseDragged, button: 1, clickCount: clickCount, at: point)
        case let button?: postMouse(.otherMouseDragged, button: button, clickCount: clickCount, at: point)
        }
    }

    private func postButton(_ button: UInt8, isDown: Bool, clickCount: UInt8, at position: PointerPosition, flags: ModifierFlags) {
        // 不知道点在哪就不点，但按下去的一定要抬起来。
        guard let point = point(at: position) ?? (isDown ? nil : pointer) else { return }
        modifiers = flags
        if isDown { noteConfirmation() }
        bringPointer(to: point)
        if isDown {
            presses += 1
            heldButtons[button] = presses
        }
        let type: CGEventType = switch button {
        case 0: isDown ? .leftMouseDown : .leftMouseUp
        case 1: isDown ? .rightMouseDown : .rightMouseUp
        default: isDown ? .otherMouseDown : .otherMouseUp
        }
        postMouse(type, button: button, clickCount: clickCount, at: point)
        self.clickCount = clickCount
        if !isDown { heldButtons[button] = nil }
    }

    /// 移动走的是会丢的通道。点击前先补一次，按钮高亮、菜单展开、拖放落点才和真实鼠标一样。
    private func bringPointer(to point: CGPoint) {
        if point != pointer { postMove(to: point, dragging: heldButtons.keys.min()) }
    }

    private func postMouse(_ type: CGEventType, button: UInt8, clickCount: UInt8, at point: CGPoint) {
        guard let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: .left) else { return }
        let last = pointer ?? point
        event.flags = systemFlags(modifiers)
        event.setIntegerValueField(.mouseEventButtonNumber, value: Int64(button))
        event.setIntegerValueField(.mouseEventClickState, value: Int64(clickCount))
        // 按下、拖动、松开是同一个编号，有的应用靠它认出是同一次拖动。
        event.setIntegerValueField(.mouseEventNumber, value: heldButtons[button] ?? 0)
        event.setIntegerValueField(.mouseEventDeltaX, value: Int64(point.x.rounded() - last.x.rounded()))
        event.setIntegerValueField(.mouseEventDeltaY, value: Int64(point.y.rounded() - last.y.rounded()))
        pointer = point
        post(event)
    }

    // MARK: 滚动

    /// 主控端给的滚动量已经算过它自己的「自然滚动」。系统只对真实设备做这个换算，投递的事件不会再反一次。
    private func postScroll(_ delta: ScrollDelta, at position: PointerPosition, flags: ModifierFlags) {
        guard let point = point(at: position) else { return }
        modifiers = flags
        bringPointer(to: point)
        let vertical = scrollAmount(delta.y, isPrecise: delta.isPrecise, unscrolled: &unscrolled.y)
        let horizontal = scrollAmount(delta.x, isPrecise: delta.isPrecise, unscrolled: &unscrolled.x)
        guard let event = CGEvent(scrollWheelEvent2Source: source, units: delta.isPrecise ? .pixel : .line, wheelCount: 2,
                                  wheel1: vertical.units, wheel2: horizontal.units, wheel3: 0) else { return }
        event.location = point
        event.flags = systemFlags(flags)
        event.setIntegerValueField(.scrollWheelEventIsContinuous, value: delta.isPrecise ? 1 : 0)
        event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: vertical.lines)
        event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: horizontal.lines)
        event.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: vertical.points)
        event.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: horizontal.points)
        event.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(delta.phase))
        event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: Int64(delta.momentumPhase))
        post(event)
    }

    /// 一个方向上的滚动量，系统同时要整数、行数和像素三种写法，一行按 10 个像素算。
    private func scrollAmount(_ value: Float, isPrecise: Bool, unscrolled: inout Float) -> (units: Int32, lines: Double, points: Int64) {
        let value = min(Self.maxScroll, max(-Self.maxScroll, value))
        guard isPrecise else {
            // 滚轮慢慢拨一格常常不到一行，往大里取整，才不会变成没动。
            return (Int32(value.rounded(.awayFromZero)), Double(value), Int64((value * 10).rounded(.awayFromZero)))
        }
        unscrolled += value
        let whole = unscrolled.rounded(.towardZero)
        unscrolled -= whole
        return (Int32(whole), Double(value) / 10, Int64(whole))
    }

    // MARK: 手势

    private func postGesture(_ gesture: TrackpadGesture, at position: PointerPosition, flags: ModifierFlags) {
        // 屏幕不见了就不做，但开始过的一定要收尾。
        guard let point = point(at: position) ?? (gesture.isOver ? pointer : nil), let event = CGEvent.gesture(gesture, from: source) else { return }
        // 取消多半是这边自己补的，它不知道按着哪些修饰键。
        if gesture.phase != .cancelled { modifiers = flags }
        bringPointer(to: point)
        event.location = point
        event.flags = systemFlags(modifiers)
        post(event)
    }
}

/// 本机的大写锁定开着没有，直接问键盘系统。
///
/// 不用 `CGEventSource.flagsState`：投递出去的标志会留在那里，锁定关掉以后可能读到的还是开着。
private final class CapsLockState: Sendable {
    private let connection: io_connect_t

    init() {
        var connection: io_connect_t = 0
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching(kIOHIDSystemClass))
        if service != 0 {
            IOServiceOpen(service, mach_task_self_, UInt32(kIOHIDParamConnectType), &connection)
            IOObjectRelease(service)
        }
        self.connection = connection
    }

    deinit { if connection != 0 { IOServiceClose(connection) } }

    var isOn: Bool {
        var isOn = false
        return connection != 0 && IOHIDGetModifierLockState(connection, Int32(kIOHIDCapsLockState), &isOn) == KERN_SUCCESS && isOn
    }
}

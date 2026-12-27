/// 被控端记着主控端按住了什么。断线、失去焦点或没有心跳时据此全部抬起，不会卡键。
public struct HeldInputs: Sendable {
    /// 按下的先后顺序，抬起时反着来：先抬字母键，再抬修饰键。
    public private(set) var keys: [UInt16] = []
    public private(set) var buttons: [UInt8] = []
    public private(set) var position = PointerPosition(sequence: 0, x: 0.5, y: 0.5)
    private var hasPosition = false
    private var isCapsLockDown = false
    private var gestures = OpenGestures()

    /// 大写锁定键的键码。它走 `InputEvent.capsLockKey`，从普通按键里来的一律不要。
    public static let capsLockKey: UInt16 = 0x39
    /// 左右两边的 ⌘、⇧、⌥、⌃，还有 fn。大写锁定也在中间，另外处理。
    private static let modifierKeys: ClosedRange<UInt16> = 0x36...0x3F

    public init() {}

    /// 返回真正需要注入的事件。
    public mutating func apply(_ event: InputEvent) -> [InputEvent] {
        switch event {
        case .key(let code, let isDown, _, let flags):
            guard code != Self.capsLockKey else { return [] }
            if isDown {
                let isHeld = keys.contains(code)
                if !isHeld { keys.append(code) }
                // 同一个键没抬起又按下，只可能是自动重复。
                return [.key(code: code, isDown: true, isRepeat: isHeld, flags: flags)]
            }
            // 修饰键的抬起，没记着也照样传：断流时这边先抬过一次，人可能还按着接着用，⌘Tab 的切换器要等到真正的抬起才收。多抬一次没有坏处。
            guard keys.contains(code) || Self.modifierKeys.contains(code) else { return [] }
            keys.removeAll { $0 == code }
        case .button(let button, let isDown, _, let at, _):
            moveTo(at)
            if isDown {
                guard !buttons.contains(button) else { return [] }
                buttons.append(button)
            } else {
                guard buttons.contains(button) else { return [] }
                buttons.removeAll { $0 == button }
            }
        case .scroll(_, let at, _):
            moveTo(at)
        case .gesture(let gesture, let at, let flags):
            moveTo(at)
            return gestures.apply(gesture).map { .gesture($0, at: at, flags: flags) }
        case .releaseAll:
            return releaseAll()
        case .capsLockKey(let isDown):
            guard isDown != isCapsLockDown else { return [] }
            isCapsLockDown = isDown
        case .pointerRested:
            // 位置走 `accept`。
            return []
        }
        return [event]
    }

    /// 指针移到了这里。不比已知位置更新的返回 false。
    public mutating func accept(_ new: PointerPosition) -> Bool {
        guard !hasPosition || Int32(bitPattern: new.sequence &- position.sequence) > 0 else { return false }
        moveTo(new)
        return true
    }

    public mutating func releaseAll() -> [InputEvent] {
        let releases = buttons.reversed().map { InputEvent.button($0, isDown: false, clickCount: 1, at: position, flags: []) }
            + keys.reversed().map { InputEvent.key(code: $0, isDown: false, isRepeat: false, flags: []) }
            + (isCapsLockDown ? [.capsLockKey(isDown: false)] : [])
        isCapsLockDown = false
        keys.removeAll()
        buttons.removeAll()
        return cancelGestures() + releases
    }

    /// 手指还捏着，可是后面的不会再来了。
    public mutating func cancelGestures() -> [InputEvent] { gestures.cancelAll().map { .gesture($0, at: position, flags: []) } }

    private mutating func moveTo(_ new: PointerPosition) {
        position = new
        hasPosition = true
    }
}

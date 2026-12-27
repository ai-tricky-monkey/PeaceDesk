import PeaceDeskCore

/// 替被控机按着哪些键，每次变化该发什么。
///
/// 一个键从按下到抬起都归同一方：开始控制之前就按着的普通键，之后的重复和抬起不发。
struct KeyboardRelay {
    /// 按下的先后顺序，包括修饰键。
    private(set) var heldKeys: [UInt16] = []
    private var isCapsLockDown = false
    /// 上次核对时键盘说已经松开的键。
    private var missing: Set<UInt16> = []
    /// 键盘上这个键现在是不是按着。
    private let isPressed: (UInt16) -> Bool

    init(isPressed: @escaping (UInt16) -> Bool) { self.isPressed = isPressed }

    func holdsPrefix(_ flags: ModifierFlags) -> Bool { PeaceDeskShortcut.holdsPrefix(outgoing(flags)) }

    /// 按着 ⌃⌥⌘ 时按下的，PeaceDesk 用得上的留在这里。在那之前就按着的，还归那台 Mac。
    func staysHere(_ signal: KeySignal) -> Bool {
        guard case .press = signal.kind, PeaceDeskShortcut(keyCode: signal.code) != nil else { return false }
        return !heldKeys.contains(signal.code) && holdsPrefix(signal.flags)
    }

    mutating func relay(_ signal: KeySignal) -> [InputEvent] {
        let wasDown = heldKeys.contains(signal.code)
        switch signal.kind {
        case .press(let isRepeat):
            guard wasDown || !isRepeat else { return [] }
            return matchModifiers(to: signal.flags) + [change(signal.code, isDown: true, isRepeat: isRepeat, flags: signal.flags)]
        case .release:
            return wasDown ? [change(signal.code, isDown: false, flags: signal.flags)] : []
        case .modifier:
            guard let key = ModifierKey.named(signal.code) else { return [] }
            let isDown = key.isDown(in: signal.flags) ?? !wasDown
            return (isDown == wasDown ? [] : [change(signal.code, isDown: isDown, flags: signal.flags)]) + matchModifiers(to: signal.flags)
        case .capsLock(let isDown):
            guard isDown != isCapsLockDown else { return [] }
            isCapsLockDown = isDown
            missing.remove(signal.code)
            return [.capsLockKey(isDown: isDown)]
        case .capsLockFlip:
            return []
        }
    }

    /// 开始控制时手上已经按着的修饰键，在那台 Mac 上也按下去。以键盘的实际状态为准。
    mutating func pressHeldModifiers() -> [InputEvent] {
        ModifierKey.sided.filter { isPressed($0.code) && !heldKeys.contains($0.code) }.map { change($0.code, isDown: true, flags: []) }
    }

    /// 和键盘的实际状态核对一次。连续两次都已松开才补上抬起，因为抬起可能还在路上。
    mutating func releaseMissing() -> [InputEvent] {
        // 大写锁定问不出是不是按着，按到第二次核对早就算长按了。
        let released = heldKeys.reversed().filter { !isPressed($0) } + (isCapsLockDown ? [HeldInputs.capsLockKey] : [])
        let lost = released.filter(missing.contains)
        missing = Set(released)
        return lost.map { code in
            guard code == HeldInputs.capsLockKey else { return change(code, isDown: false, flags: []) }
            isCapsLockDown = false
            missing.remove(code)
            return .capsLockKey(isDown: false)
        }
    }

    mutating func forgetAll() { self = KeyboardRelay(isPressed: isPressed) }

    /// 要发出去的标志。本机的大写锁定不带过去，那是被控机自己的事。
    ///
    /// 截获吞掉修饰键之后，后面的事件里还有没有它，要看系统，所以补上记着的。
    func outgoing(_ flags: ModifierFlags) -> ModifierFlags {
        heldKeys.compactMap(ModifierKey.named).reduce(flags.subtracting(.capsLock)) { $0.union($1.flag).union($1.ownBit) }
    }

    /// 事件带的修饰键和记着的对不上，就是漏掉过变化：开始控制之前就按着，或者别的程序的截获把抬起弄丢了。以键盘的实际状态为准。
    private mutating func matchModifiers(to flags: ModifierFlags) -> [InputEvent] {
        ModifierKey.sided.compactMap { key in
            guard let isDown = key.isDown(in: flags), isDown != heldKeys.contains(key.code), isDown == isPressed(key.code) else { return nil }
            return change(key.code, isDown: isDown, flags: [])
        }
    }

    private mutating func change(_ code: UInt16, isDown: Bool, isRepeat: Bool = false, flags: ModifierFlags) -> InputEvent {
        if !isDown { heldKeys.removeAll { $0 == code } } else if !heldKeys.contains(code) { heldKeys.append(code) }
        missing.remove(code)
        return .key(code: code, isDown: isDown, isRepeat: isRepeat, flags: outgoing(flags))
    }
}

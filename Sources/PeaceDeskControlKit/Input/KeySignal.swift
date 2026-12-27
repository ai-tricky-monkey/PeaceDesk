import CoreGraphics
import PeaceDeskCore
import IOKit.hidsystem

/// 键盘上的一次变化。截获到的和视图收到的都先变成它，后面走同一套判断。
struct KeySignal: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case press(isRepeat: Bool)
        case release
        /// 修饰键变了。系统不说是按下还是抬起，要从标志里看。
        case modifier
        /// 大写锁定键的按下和抬起。
        case capsLock(isDown: Bool)
        /// 大写锁定的状态翻了一次。它不是按键：只来一个事件，用这个键切输入法时根本不来。
        case capsLockFlip
    }

    var kind: Kind
    var code: UInt16
    var flags: ModifierFlags
    /// 系统记的时刻，只用来认出同一次按键。不能拿它量长短：各种机器上的单位不一定都是纳秒。
    var time: UInt64

    /// 说不准的不算。
    var isRelease: Bool {
        switch kind {
        case .release, .capsLock(isDown: false): true
        case .modifier: ModifierKey.named(code)?.isDown(in: flags) == false
        default: false
        }
    }
}

extension KeySignal {
    /// 不归我们管的事件返回 nil。
    ///
    /// 截获线程也用它，所以只读字段，不转成 NSEvent：转换会碰到只能在主线程用的输入法接口，进程会被系统终止；
    /// 大写锁定键的事件一转换，本机的输入法就跟着切了。
    init?(_ event: CGEvent) {
        code = UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
        flags = ModifierFlags(rawValue: UInt32(truncatingIfNeeded: event.flags.rawValue))
        time = event.timestamp
        switch event.type {
        case .keyDown: kind = .press(isRepeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0)
        case .keyUp: kind = .release
        case .flagsChanged: kind = code == HeldInputs.capsLockKey ? .capsLockFlip : .modifier
        case CGEventType(rawValue: UInt32(NX_SYSDEFINED)):
            // 没有公开的字段名，83 是 subtype，149 是 data1：高 16 位是哪个键，接着 8 位是按下还是抬起。
            guard let subtype = CGEventField(rawValue: 83), let data = CGEventField(rawValue: 149),
                  event.getIntegerValueField(subtype) == NX_SUBTYPE_AUX_CONTROL_BUTTONS else { return nil }
            let value = event.getIntegerValueField(data)
            guard value >> 16 & 0xFFFF == NX_KEYTYPE_CAPS_LOCK else { return nil }
            code = HeldInputs.capsLockKey
            kind = .capsLock(isDown: value >> 8 & 0xFF == NX_KEYDOWN)
        default: return nil
        }
    }
}

/// 一个修饰键，左右分开。
struct ModifierKey: Sendable {
    let code: UInt16
    /// 不分左右的标志。
    let flag: ModifierFlags
    /// 只属于这一个键的位，和它左右两边的合起来。
    let ownBit: ModifierFlags, eitherSide: ModifierFlags

    private init(_ code: UInt16, _ flag: ModifierFlags, own: UInt32, eitherSide: UInt32) {
        self.code = code
        self.flag = flag
        ownBit = ModifierFlags(rawValue: own)
        self.eitherSide = ModifierFlags(rawValue: eitherSide)
    }

    static let sided = [
        ModifierKey(0x38, .shift, own: 0x2, eitherSide: 0x6), ModifierKey(0x3C, .shift, own: 0x4, eitherSide: 0x6),
        ModifierKey(0x3B, .control, own: 0x1, eitherSide: 0x2001), ModifierKey(0x3E, .control, own: 0x2000, eitherSide: 0x2001),
        ModifierKey(0x3A, .option, own: 0x20, eitherSide: 0x60), ModifierKey(0x3D, .option, own: 0x40, eitherSide: 0x60),
        ModifierKey(0x37, .command, own: 0x8, eitherSide: 0x18), ModifierKey(0x36, .command, own: 0x10, eitherSide: 0x18),
    ]
    /// fn 只有一个，没有自己的位。方向键和功能键也带着它的标志，所以只有它自己的事件才说得准。
    static let function = ModifierKey(0x3F, .function, own: ModifierFlags.function.rawValue, eitherSide: ModifierFlags.function.rawValue)

    static func named(_ code: UInt16) -> ModifierKey? { code == function.code ? function : sided.first { $0.code == code } }

    /// 按标志看，这个键是不是按着。左右都按着时松开一个，不分左右的标志还在，所以要看它自己的位。
    /// 别的程序合成的事件可能不分左右，那就说不准，返回 nil。
    func isDown(in flags: ModifierFlags) -> Bool? {
        flags.contains(flag) && flags.isDisjoint(with: eitherSide) ? nil : flags.contains(ownBit)
    }
}

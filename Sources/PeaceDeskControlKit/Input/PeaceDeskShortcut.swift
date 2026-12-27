import AppKit
import PeaceDeskCore

/// ⌃⌥⌘ 加下面这几个键归 PeaceDesk，在不在控制都一样。其余的照常发给那台 Mac，⌃⌥⌘← 这类在那边也有用。
enum PeaceDeskShortcut: Hashable, Sendable {
    /// 把键盘收回来。
    case releaseKeyboard
    /// 换到第几块屏，从 1 数起。
    case showDisplay(Int)
    case toggleFullScreen
    case toggleMini
    case toggleFiles
    case openTerminal
    /// 把那台 Mac 此刻的画面拷进这台 Mac 的剪贴板。
    case copyPicture
    /// 开关那台 Mac 的声音。
    case toggleSound
    /// 换到下一台 Mac 的窗口，轮着来。
    case showNextMac
    /// 放大着的画面回到原来大小。放大是按住前缀滚动。
    case showWholePicture
    /// 藏起所有 PeaceDesk 窗口。
    case hideApplication

    static let prefix: ModifierFlags = [.control, .option, .command]

    /// 正好按着 ⌃⌥⌘。多按了 ⇧ 就不算：有人把大写锁定改成一下按齐四个键，那是给那台 Mac 的。锁着大写、按着 fn、方向键自己带的标志都不管。
    static func holdsPrefix(_ flags: ModifierFlags) -> Bool { flags.intersection(prefix.union(.shift)) == prefix }

    private static let keys: [UInt16: PeaceDeskShortcut] = [
        0x35: .releaseKeyboard, 0x24: .toggleFullScreen, 0x2E: .toggleMini, 0x03: .toggleFiles, 0x11: .openTerminal, 0x04: .hideApplication,
        0x08: .copyPicture, 0x01: .toggleSound,
        // Tab 上面的那个。只认位置：有的键盘上它打出来的不是「`」。
        0x32: .showNextMac,
        0x1D: .showWholePicture,
        0x12: .showDisplay(1), 0x13: .showDisplay(2), 0x14: .showDisplay(3), 0x15: .showDisplay(4), 0x17: .showDisplay(5),
        0x16: .showDisplay(6), 0x1A: .showDisplay(7), 0x1C: .showDisplay(8), 0x19: .showDisplay(9),
    ]

    /// 前缀之后按的那个键。没有派用场的返回 nil。
    init?(keyCode: UInt16) {
        guard let shortcut = Self.keys[keyCode] else { return nil }
        self = shortcut
    }

    /// 按着 ⇧ 的 ↩ 和 ⎋ 还是那个字符，系统的菜单会把多按了 ⇧ 的也认成 ⌃⌥⌘ 的那一项。要在问到菜单之前拦下。
    static func isMistakenByMenus(_ event: NSEvent) -> Bool {
        let flags = ModifierFlags(rawValue: UInt32(truncatingIfNeeded: event.modifierFlags.rawValue)), shortcut = Self(keyCode: event.keyCode)
        return flags.isSuperset(of: prefix.union(.shift)) && (shortcut == .toggleFullScreen || shortcut == .releaseKeyboard)
    }
}

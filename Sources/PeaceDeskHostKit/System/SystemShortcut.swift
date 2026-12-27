import PeaceDeskCore

/// 一个系统快捷键，比如锁屏的 ⌃⌘Q。
struct SystemShortcut: Equatable, Sendable {
    var code: UInt16
    var flags: ModifierFlags

    static let lockScreen = SystemShortcut(code: 12, flags: [.control, .command])

    private static let modifiers: [(code: UInt16, flag: ModifierFlags)] = [(59, .control), (58, .option), (56, .shift), (55, .command)]

    /// 修饰键也真的按下去，和实体键盘一样。fn 例外，只作为标志带上：单独按它会触发地球键自己的动作。
    var events: [InputEvent] {
        let modifiers = Self.modifiers.filter { flags.contains($0.flag) }
        var held: ModifierFlags = [], events: [InputEvent] = []
        for modifier in modifiers {
            held.insert(modifier.flag)
            events.append(.key(code: modifier.code, isDown: true, isRepeat: false, flags: held))
        }
        events.append(.key(code: code, isDown: true, isRepeat: false, flags: flags))
        events.append(.key(code: code, isDown: false, isRepeat: false, flags: flags))
        for modifier in modifiers.reversed() {
            held.remove(modifier.flag)
            events.append(.key(code: modifier.code, isDown: false, isRepeat: false, flags: held))
        }
        return events
    }
}

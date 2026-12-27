import AppKit
import PeaceDeskCore
@testable import PeaceDeskControlKit
import IOKit.hidsystem
import Synchronization
import XCTest

/// 一块假键盘：按下和抬起时造出系统会给的事件，只构造，不投递。
final class FakeKeyboard {
    static let modifiers: [(code: UInt16, bits: UInt64)] = [
        (0x38, 0x2_0002), (0x3C, 0x2_0004), (0x3B, 0x4_0001), (0x3E, 0x4_2000),
        (0x3A, 0x8_0020), (0x3D, 0x8_0040), (0x37, 0x10_0008), (0x36, 0x10_0010), (0x3F, 0x80_0000),
    ]
    static let command: UInt16 = 0x37, control: UInt16 = 0x3B, option: UInt16 = 0x3A, shift: UInt16 = 0x38, escape: UInt16 = 0x35

    /// 实际按着的键。
    var pressed: [UInt16] = []
    var isCapsLockOn = false
    /// 只往前走，几块键盘也共用一个，和真的一样：两次按键不会是同一时刻。
    private static let time = Atomic<UInt64>(1_000_000_000)

    func press(_ code: UInt16) -> CGEvent {
        pressed.append(code)
        return event(code, isDown: true)
    }

    func release(_ code: UInt16) -> CGEvent {
        pressed.removeAll { $0 == code }
        return event(code, isDown: false)
    }

    func hold(_ code: UInt16) -> CGEvent {
        let event = event(code, isDown: true)
        event.setIntegerValueField(.keyboardEventAutorepeat, value: 1)
        return event
    }

    /// 键盘顶上那排和大写锁定走的系统事件。
    func systemKey(_ key: Int32, isDown: Bool) -> CGEvent {
        let event = NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: [], timestamp: nextTime(), windowNumber: 0, context: nil,
                                       subtype: Int16(NX_SUBTYPE_AUX_CONTROL_BUTTONS), data1: Int(key) << 16 | Int(isDown ? NX_KEYDOWN : NX_KEYUP) << 8, data2: -1)
        return event!.cgEvent!
    }

    /// 锁定状态翻了一次。系统只给这一个事件，没有抬起。
    func flipCapsLock() -> CGEvent {
        isCapsLockOn.toggle()
        return event(HeldInputs.capsLockKey, isDown: true)
    }

    private func nextTime() -> TimeInterval {
        Double(Self.time.add(10_000_000, ordering: .relaxed).newValue) / 1e9
    }

    private func event(_ code: UInt16, isDown: Bool) -> CGEvent {
        let event = CGEvent(keyboardEventSource: CGEventSource(stateID: .privateState), virtualKey: code, keyDown: isDown)!
        // 真实事件带着键盘当时的全部修饰键，方向键和功能键另有自己的标志。
        var flags = event.type == .flagsChanged ? 0 : event.flags.rawValue & 0xE0_0000
        for modifier in Self.modifiers where pressed.contains(modifier.code) { flags |= modifier.bits }
        event.flags = CGEventFlags(rawValue: flags | (isCapsLockOn ? 0x1_0000 : 0) | 0x100)
        event.timestamp = CGEventTimestamp(nextTime() * 1e9)
        return event
    }
}

/// 按键台账：该发什么，还有什么按着。
final class InputKeyboardTests: XCTestCase {
    private let keyboard = FakeKeyboard()
    private lazy var relay = KeyboardRelay { [keyboard] in keyboard.pressed.contains($0) }

    private func relay(_ events: CGEvent...) -> [InputEvent] {
        events.flatMap { relay.relay(KeySignal($0)!) }
    }

    /// 只看键码和方向，抬起记成负数。
    private func strokes(_ events: [InputEvent]) -> [Int] {
        events.compactMap { if case .key(let code, let isDown, _, _) = $0 { isDown ? Int(code) : -Int(code) } else { nil } }
    }

    // MARK: 事件转换

    func testSignalsKeepWhatMatters() {
        XCTAssertEqual(KeySignal(keyboard.press(0x08))?.kind, .press(isRepeat: false))
        XCTAssertEqual(KeySignal(keyboard.hold(0x08))?.kind, .press(isRepeat: true))
        XCTAssertEqual(KeySignal(keyboard.release(0x08))?.kind, .release)
        let arrow = keyboard.press(0x7B)
        XCTAssertEqual(KeySignal(arrow), KeySignal(kind: .press(isRepeat: false), code: 0x7B, flags: ModifierFlags(rawValue: 0xA0_0100), time: arrow.timestamp))
        XCTAssertEqual(KeySignal(keyboard.press(FakeKeyboard.command))?.kind, .modifier)
        XCTAssertEqual(KeySignal(keyboard.systemKey(NX_KEYTYPE_CAPS_LOCK, isDown: true))?.kind, .capsLock(isDown: true))
        XCTAssertEqual(KeySignal(keyboard.systemKey(NX_KEYTYPE_CAPS_LOCK, isDown: false))?.kind, .capsLock(isDown: false))
        XCTAssertNil(KeySignal(keyboard.systemKey(NX_KEYTYPE_SOUND_UP, isDown: true)), "音量、亮度留在本机")
        XCTAssertNil(KeySignal(CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: .zero, mouseButton: .left)!))
    }

    // MARK: 修饰键

    func testEveryModifierIsToldApart() {
        for modifier in FakeKeyboard.modifiers {
            let events = relay(keyboard.press(modifier.code), keyboard.release(modifier.code))
            XCTAssertEqual(strokes(events), [Int(modifier.code), -Int(modifier.code)])
            guard case .key(_, _, _, let flags) = events[0], case .key(_, _, _, let remaining) = events[1] else { return XCTFail() }
            XCTAssertEqual(UInt64(flags.rawValue) & ~0x100, modifier.bits)
            XCTAssertEqual(remaining.rawValue & ~0x100, 0)
        }
    }

    func testReleasingOneOfTwoShifts() {
        XCTAssertEqual(strokes(relay(keyboard.press(0x38), keyboard.press(0x3C))), [0x38, 0x3C])
        XCTAssertEqual(strokes(relay(keyboard.release(0x38))), [-0x38], "右 ⇧ 还按着，不分左右的那一位没变")
        XCTAssertEqual(relay.heldKeys, [0x3C])
        XCTAssertEqual(strokes(relay(keyboard.release(0x3C))), [-0x3C])
        XCTAssertEqual(strokes(relay(keyboard.press(0x3C), keyboard.press(0x38), keyboard.release(0x3C), keyboard.release(0x38))), [0x3C, 0x38, -0x3C, -0x38])
    }

    /// 别的程序合成的按键只有不分左右的标志。
    func testModifiersWithoutSidesStillAlternate() {
        func change(_ flags: UInt64) -> CGEvent {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: FakeKeyboard.command, keyDown: true)!
            event.flags = CGEventFlags(rawValue: flags)
            return event
        }
        XCTAssertEqual(strokes(relay(change(0x10_0000), change(0))), [0x37, -0x37])
        XCTAssertEqual(strokes(relay(change(0x10_0000), change(0x10_0000))), [0x37, -0x37], "另一侧还按着")
        XCTAssertEqual(strokes(relay(change(0))), [], "没按过就谈不上抬起")
    }

    // MARK: 不留按着的键

    func testNoOrderOfReleasingCommandLeavesAKeyDown() {
        let command = FakeKeyboard.command
        let orders: [[(UInt16, Bool)]] = [
            [(command, true), (8, true), (8, false), (command, false)],
            [(command, true), (8, true), (command, false), (8, false)],
            [(command, true), (8, true), (9, true), (command, false), (9, false), (8, false)],
            [(command, true), (0x36, true), (8, true), (command, false), (8, false), (0x36, false)],
            [(8, true), (command, true), (8, false), (command, false)],
        ]
        for order in orders {
            let events = order.flatMap { relay($1 ? keyboard.press($0) : keyboard.release($0)) }
            XCTAssertEqual(strokes(events), order.map { $1 ? Int($0) : -Int($0) })
            XCTAssertEqual(relay.heldKeys, [])
        }
    }

    func testAKeyBelongsToWhoeverSawItPressed() {
        _ = keyboard.press(8)
        XCTAssertEqual(relay(keyboard.hold(8), keyboard.release(8)), [], "开始控制之前按下的，重复和抬起都不发")
        XCTAssertEqual(strokes(relay(keyboard.press(8), keyboard.hold(8), keyboard.release(8), keyboard.release(8))), [8, 8, -8])
    }

    func testLostReleasesAreMadeUpAfterTwoChecks() {
        _ = relay(keyboard.press(FakeKeyboard.command), keyboard.press(8), keyboard.press(9))
        keyboard.pressed = [9]
        XCTAssertEqual(relay.releaseMissing(), [], "抬起可能还在路上，先不急")
        XCTAssertEqual(strokes(relay.releaseMissing()), [-8, -0x37], "先抬字母，再抬修饰键")
        XCTAssertEqual(relay.heldKeys, [9])
        XCTAssertEqual(relay.releaseMissing(), [], "还按着的不动")
    }

    func testAKeyPressedAgainStartsOver() {
        _ = relay(keyboard.press(8))
        keyboard.pressed = []
        XCTAssertEqual(relay.releaseMissing(), [])
        _ = relay(keyboard.press(8))
        keyboard.pressed = []
        XCTAssertEqual(relay.releaseMissing(), [], "隔着一次新的按下，不算连续两次")
        XCTAssertEqual(strokes(relay.releaseMissing()), [-8])
    }

    /// 例如按着 ⌘ 点画面开始控制：不先补上按下，之后的抬起也送不到，被控机的 ⌘Tab 切换器会一直停在屏幕上。
    func testModifiersHeldBeforeControlArePressedFirst() {
        _ = keyboard.press(FakeKeyboard.command)
        XCTAssertEqual(strokes(relay(keyboard.press(0x30))), [0x37, 0x30])
        XCTAssertEqual(strokes(relay(keyboard.release(0x30), keyboard.release(FakeKeyboard.command))), [-0x30, -0x37])
    }

    /// 别的程序的截获卡住时，抬起可能到不了我们这里。
    func testALostModifierReleaseIsNoticedAtTheNextKey() {
        _ = relay(keyboard.press(FakeKeyboard.command))
        _ = keyboard.release(FakeKeyboard.command)
        let events = relay(keyboard.press(0x0D))
        XCTAssertEqual(strokes(events), [-0x37, 0x0D])
        guard case .key(_, _, _, let flags) = events[1] else { return XCTFail() }
        XCTAssertFalse(flags.contains(.command), "带着 ⌘ 就成了关窗口")
    }

    /// 吞掉修饰键之后，后面的事件里还有没有它的标志，要看系统。键盘说还按着就算按着。
    func testAModifierStillDownIsKeptEvenIfTheEventForgotIt() {
        _ = relay(keyboard.press(FakeKeyboard.command))
        let letter = keyboard.press(8)
        letter.flags = []
        let events = relay(letter)
        XCTAssertEqual(strokes(events), [8])
        guard case .key(_, _, _, let flags) = events[0] else { return XCTFail() }
        XCTAssertTrue(flags.contains(.command))
    }

    // MARK: 大写锁定

    func testCapsLockIsAKeyOfItsOwn() {
        let down = keyboard.systemKey(NX_KEYTYPE_CAPS_LOCK, isDown: true), up = keyboard.systemKey(NX_KEYTYPE_CAPS_LOCK, isDown: false)
        XCTAssertEqual(relay(down, down, up, up), [.capsLockKey(isDown: true), .capsLockKey(isDown: false)])
        XCTAssertEqual(relay(keyboard.flipCapsLock()), [], "锁定翻转不是一次按键")
        guard case .key(_, _, _, let flags) = relay(keyboard.press(8))[0] else { return XCTFail() }
        XCTAssertFalse(flags.contains(.capsLock), "本机的锁定状态不带过去")
        _ = relay(keyboard.release(8), keyboard.systemKey(NX_KEYTYPE_CAPS_LOCK, isDown: true))
        XCTAssertEqual(relay.releaseMissing() + relay.releaseMissing(), [.capsLockKey(isDown: false)], "抬起丢了也要补上")
    }

    // MARK: 归 PeaceDesk 的快捷键

    /// 少按一个就要送过去：⌥⌘⎋ 是那边的「强制退出」。多按了 ⇧ 也一样：有人把大写锁定改成一下按齐四个键，拿它在那台 Mac 上开应用。
    func testOnlyTheWholePrefixKeepsAKeyHere() {
        let (control, option, command, shift) = (FakeKeyboard.control, FakeKeyboard.option, FakeKeyboard.command, FakeKeyboard.shift)
        for held in [[control, option], [option, command], [], [control, option, command, shift], [shift, control, option, command]] {
            held.forEach { _ = relay(keyboard.press($0)) }
            XCTAssertFalse(relay.staysHere(KeySignal(keyboard.press(FakeKeyboard.escape))!), "\(held)")
            _ = keyboard.release(FakeKeyboard.escape)
            held.forEach { _ = relay(keyboard.release($0)) }
        }
        _ = relay(keyboard.press(0x03))
        for code in [control, option, command] { _ = relay(keyboard.press(code)) }
        XCTAssertTrue(relay.staysHere(KeySignal(keyboard.press(FakeKeyboard.escape))!))
        XCTAssertFalse(relay.staysHere(KeySignal(keyboard.press(38))!), "没派用场的归那台 Mac")
        XCTAssertFalse(relay.staysHere(KeySignal(keyboard.hold(0x03))!), "早就在那边按着的键，还归那边")
        XCTAssertFalse(relay.staysHere(KeySignal(keyboard.release(0x03))!))
    }

    /// 锁着大写、按着 fn，都还是那个前缀。
    func testCapsLockAndFnDoNotChangeThePrefix() {
        _ = relay(keyboard.flipCapsLock())
        for code in [UInt16(0x3F), FakeKeyboard.control, FakeKeyboard.option, FakeKeyboard.command] { _ = relay(keyboard.press(code)) }
        XCTAssertTrue(relay.staysHere(KeySignal(keyboard.press(FakeKeyboard.escape))!))
        // 方向键和小键盘的事件自己就带着标志。
        XCTAssertTrue(PeaceDeskShortcut.holdsPrefix([.control, .option, .command, .capsLock, .function, .numericPad]))
    }

    /// ⇧ 的抬起要是丢了，会一直记着它。那样 ⌃⌥⌘⎋ 就不算数，人出不来。
    func testALostShiftReleaseDoesNotDisableTheWayOut() {
        _ = relay(keyboard.press(FakeKeyboard.shift))
        _ = keyboard.release(FakeKeyboard.shift)
        for code in [FakeKeyboard.control, FakeKeyboard.option, FakeKeyboard.command] { _ = relay(keyboard.press(code)) }
        XCTAssertTrue(relay.staysHere(KeySignal(keyboard.press(FakeKeyboard.escape))!))
    }

    func testWhichKeyDoesWhat() {
        let keys: [(UInt16, PeaceDeskShortcut)] = [(0x35, .releaseKeyboard), (0x24, .toggleFullScreen), (0x2E, .toggleMini), (0x03, .toggleFiles), (0x11, .openTerminal), (0x04, .hideApplication),
                                                  (0x08, .copyPicture), (0x01, .toggleSound), (0x32, .showNextMac), (0x1D, .showWholePicture)]
        for (code, shortcut) in keys { XCTAssertEqual(PeaceDeskShortcut(keyCode: code), shortcut) }
        // 数字键的键码不是连着的：5 在 6 后面，7 在 8 前面隔着一个。
        for (index, code) in [0x12, 0x13, 0x14, 0x15, 0x17, 0x16, 0x1A, 0x1C, 0x19].enumerated() { XCTAssertEqual(PeaceDeskShortcut(keyCode: UInt16(code)), .showDisplay(index + 1)) }
    }
}

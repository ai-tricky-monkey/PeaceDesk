import XCTest
@testable import PeaceDeskCore

final class HeldInputsTests: XCTestCase {
    private func key(_ code: UInt16, _ isDown: Bool, isRepeat: Bool = false, flags: ModifierFlags = []) -> InputEvent {
        .key(code: code, isDown: isDown, isRepeat: isRepeat, flags: flags)
    }

    /// 断线时按着 ⌘⇧A 和左键：必须全部抬起，先抬鼠标和字母键，再抬修饰键。
    func testReleaseAllLiftsEverythingInReverseOrder() {
        var held = HeldInputs()
        let position = PointerPosition(sequence: 3, x: 0.1, y: 0.2)
        for event in [key(55, true), key(56, true), key(0, true), .button(0, isDown: true, clickCount: 1, at: position, flags: [])] { _ = held.apply(event) }
        XCTAssertEqual(held.releaseAll(), [
            .button(0, isDown: false, clickCount: 1, at: position, flags: []), key(0, false), key(56, false), key(55, false),
        ])
        XCTAssertEqual(held.releaseAll(), [])
    }

    func testStrayReleaseIsDropped() {
        var held = HeldInputs()
        XCTAssertEqual(held.apply(key(0, false)), [])
        XCTAssertEqual(held.apply(.button(1, isDown: false, clickCount: 1, at: held.position, flags: [])), [])
    }

    /// 断流时这边自己先全部抬起，人可能还按着 ⌘，接着按了 Tab。⌘ 真正松开时也要传过去：⌘Tab 的切换器等到它才收起来，否则一直停在屏幕上。
    func testLettingGoOfAModifierIsPassedOnEvenAfterItWasReleasedHere() {
        var held = HeldInputs()
        _ = held.apply(key(55, true, flags: .command))
        XCTAssertEqual(held.releaseAll(), [key(55, false)])
        for event in [key(48, true, flags: .command), key(48, false, flags: .command), key(55, false)] { XCTAssertEqual(held.apply(event), [event]) }
        XCTAssertEqual(held.keys, [])
    }

    func testSecondDownWithoutUpBecomesARepeat() {
        var held = HeldInputs()
        XCTAssertEqual(held.apply(key(0, true)), [key(0, true)])
        XCTAssertEqual(held.apply(key(0, true)), [key(0, true, isRepeat: true)])
        XCTAssertEqual(held.keys, [0])
    }

    /// 重连后第一次收到的按键可能带着「重复」标记，此时它其实是第一次按下。
    func testRepeatWithoutAPriorDownBecomesAPress() {
        var held = HeldInputs()
        XCTAssertEqual(held.apply(key(0, true, isRepeat: true)), [key(0, true)])
    }

    /// 点击走可靠通道，移动走实时通道，两者会乱序。
    func testMovesOlderThanTheLastClickAreIgnored() {
        var held = HeldInputs()
        XCTAssertTrue(held.accept(PointerPosition(sequence: 0, x: 0, y: 0)))
        XCTAssertTrue(held.accept(PointerPosition(sequence: 5, x: 0, y: 0)))
        _ = held.apply(.button(0, isDown: true, clickCount: 1, at: PointerPosition(sequence: 9, x: 0.9, y: 0.9), flags: []))
        XCTAssertFalse(held.accept(PointerPosition(sequence: 8, x: 0.1, y: 0.1)))
        XCTAssertEqual(held.position.x, 0.9)
        XCTAssertTrue(held.accept(PointerPosition(sequence: 10, x: 0.2, y: 0.2)))
    }

    /// 断线时把大写锁定「抬起」一次，等于替用户又按了一下，状态就反了。
    /// 大写锁定只认专用的事件；断线时还按着就抬起，已经抬起的不再动，否则状态会反过来。
    func testCapsLockIsReleasedOnlyWhileHeld() {
        var held = HeldInputs()
        XCTAssertEqual(held.apply(key(HeldInputs.capsLockKey, true, flags: .capsLock)), [])
        XCTAssertEqual(held.apply(.capsLockKey(isDown: true)), [.capsLockKey(isDown: true)])
        XCTAssertEqual(held.apply(.capsLockKey(isDown: true)), [])
        XCTAssertEqual(held.releaseAll(), [.capsLockKey(isDown: false)])
        XCTAssertEqual(held.apply(.capsLockKey(isDown: false)), [])
        XCTAssertEqual(held.releaseAll(), [])
    }
}

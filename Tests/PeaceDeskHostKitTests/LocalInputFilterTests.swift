import CoreGraphics
import XCTest
@testable import PeaceDeskHostKit

final class LocalInputFilterTests: XCTestCase {
    private static let escape: Int64 = 53, a: Int64 = 0
    private var filter = LocalInputFilter()
    private var now: UInt64 = 1 << 50

    /// 过这么多秒以后，来一个事件。
    private func judge(_ event: LocalInputFilter.Event, after seconds: Double = 0.1) -> LocalInputFilter.Verdict {
        now += UInt64(seconds * 1_000_000)
        return filter.judge(event, at: now)
    }

    /// 按一下，松开的那一下一定也要挡住。
    private func press(_ code: Int64, after seconds: Double = 0.1) -> LocalInputFilter.Verdict {
        let verdict = judge(.keyDown(code, isRepeat: false), after: seconds)
        XCTAssertEqual(judge(.keyUp(code), after: 0), .block)
        return verdict
    }

    private func click(_ button: Int64 = 0, after seconds: Double = 0.1) -> LocalInputFilter.Verdict {
        let verdict = judge(.buttonDown(button), after: seconds)
        XCTAssertEqual(judge(.buttonUp(button), after: 0), .block)
        return verdict
    }

    func testBlocksEverythingDoneInFrontOfTheMac() {
        XCTAssertEqual(press(Self.a), .block)
        XCTAssertEqual(judge(.modifiers(.maskCommand)), .block)
        XCTAssertEqual(press(Self.a), .block)
        XCTAssertEqual(judge(.modifiers([])), .block)
        XCTAssertEqual(click(), .block)
        XCTAssertEqual(click(1), .block)
        XCTAssertEqual(judge(.other), .block)
    }

    // MARK: 开始挡之前就按着的

    /// 松开被挡掉的话，系统会以为它一直按着，远程打出来的字全乱了。
    func testLetsGoOfWhatWasHeldBefore() {
        XCTAssertEqual(judge(.keyDown(Self.a, isRepeat: true)), .block, "按住不放时会一直重复")
        XCTAssertEqual(judge(.keyUp(Self.a)), .pass)
        XCTAssertEqual(judge(.buttonUp(0)), .pass)
        XCTAssertEqual(press(Self.a), .block, "放开过了，再按就是新的")
        XCTAssertEqual(click(), .block)
    }

    func testLetsGoOfModifiersHeldBefore() {
        filter = LocalInputFilter(held: [.maskCommand, .maskShift, .maskAlphaShift])
        XCTAssertEqual(judge(.modifiers([.maskCommand, .maskShift, .maskControl])), .block, "新按下的 Control")
        XCTAssertEqual(judge(.modifiers([.maskCommand, .maskShift])), .block, "松开的是刚才挡掉的那个")
        XCTAssertEqual(judge(.modifiers([.maskShift])), .pass)
        XCTAssertEqual(judge(.modifiers([.maskCommand, .maskShift])), .block, "放开过了，再按就是新的")
        XCTAssertEqual(judge(.modifiers([.maskShift])), .block)
        XCTAssertEqual(judge(.modifiers([])), .pass)
        XCTAssertEqual(judge(.modifiers([.maskAlphaShift])), .block, "大写锁定不是按着的键")
    }

    // MARK: 收回

    func testThreeEscapesTakeTheScreenBack() {
        XCTAssertEqual(press(Self.escape), .block)
        XCTAssertEqual(press(Self.escape, after: 0.9), .block)
        XCTAssertEqual(press(Self.escape, after: 0.9), .takeBack)
        XCTAssertEqual(press(Self.escape), .block, "收回过了，从头数")
        XCTAssertEqual(press(Self.escape), .block)
        XCTAssertEqual(press(Self.escape), .takeBack)
    }

    func testThreeQuickClicksTakeTheScreenBack() {
        XCTAssertEqual(click(), .block)
        XCTAssertEqual(click(after: 0.4), .block)
        XCTAssertEqual(click(after: 0.4), .takeBack)
    }

    func testStrikesTooFarApartDoNotCount() {
        for _ in 0..<10 { XCTAssertEqual(press(Self.escape, after: 1.0), .block) }
        for _ in 0..<10 { XCTAssertEqual(click(after: 0.5), .block) }
        // 前面的太久了，后面三下连着的照样算。
        XCTAssertEqual(click(after: 5), .block)
        XCTAssertEqual(click(), .block)
        XCTAssertEqual(click(), .takeBack)
    }

    /// 桌上压着东西，或者有人乱按一气，都不算要收回。
    func testOnlyUnbrokenStrikesCount() {
        for _ in 0..<5 {
            XCTAssertEqual(press(Self.escape), .block)
            XCTAssertEqual(press(Self.escape), .block)
            XCTAssertEqual(press(Self.a), .block)
        }
        for _ in 0..<5 {
            XCTAssertEqual(press(Self.escape), .block)
            XCTAssertEqual(click(), .block)
        }
        XCTAssertEqual(press(Self.a), .block)
        for _ in 0..<5 {
            XCTAssertEqual(click(), .block)
            XCTAssertEqual(click(), .block)
            XCTAssertEqual(click(1), .block)
        }
        XCTAssertEqual(judge(.keyDown(Self.escape, isRepeat: false)), .block)
        for _ in 0..<20 { XCTAssertEqual(judge(.keyDown(Self.escape, isRepeat: true), after: 0.03), .block, "一直按着 Esc 只算一下") }
    }

    func testMovingTheMouseBetweenClicksIsFine() {
        XCTAssertEqual(click(), .block)
        XCTAssertEqual(judge(.other), .block)
        XCTAssertEqual(click(), .block)
        XCTAssertEqual(judge(.other), .block)
        XCTAssertEqual(click(), .takeBack)
    }

    // MARK: 从系统事件换过来

    /// 只造事件，不投递。
    func testReadsWhatItNeedsFromSystemEvents() throws {
        let source = try XCTUnwrap(CGEventSource(stateID: .privateState))
        func event(_ code: UInt16, isDown: Bool) throws -> LocalInputFilter.Event {
            let event = try XCTUnwrap(CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: isDown))
            return LocalInputFilter.Event(event.type, event)
        }
        XCTAssertEqual(try event(53, isDown: true), .keyDown(53, isRepeat: false))
        XCTAssertEqual(try event(53, isDown: false), .keyUp(53))
        let repeated = try XCTUnwrap(CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true))
        repeated.setIntegerValueField(.keyboardEventAutorepeat, value: 1)
        XCTAssertEqual(LocalInputFilter.Event(repeated.type, repeated), .keyDown(0, isRepeat: true))
        let command = try XCTUnwrap(CGEvent(keyboardEventSource: source, virtualKey: 55, keyDown: true))
        XCTAssertEqual(LocalInputFilter.Event(command.type, command), .modifiers(command.flags))

        for (type, button, expected) in [(.leftMouseDown, 0, .buttonDown(0)), (.leftMouseUp, 0, .buttonUp(0)), (.rightMouseDown, 1, .buttonDown(1)),
                                         (.otherMouseUp, 3, .buttonUp(3)), (.mouseMoved, 0, .other), (.leftMouseDragged, 0, .other)]
                as [(CGEventType, Int64, LocalInputFilter.Event)] {
            let event = try XCTUnwrap(CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: .zero, mouseButton: .left))
            event.setIntegerValueField(.mouseEventButtonNumber, value: button)
            XCTAssertEqual(LocalInputFilter.Event(type, event), expected)
        }
    }
}

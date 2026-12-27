import AppKit
import PeaceDeskCore
@testable import PeaceDeskControlKit
import IOKit.hidsystem
import XCTest

/// 截获线程上的判断。直接把事件交给它，不创建真的截获。
@MainActor
final class InputCaptureTests: XCTestCase {
    private let keyboard = FakeKeyboard()
    private var received: [KeySignal] = []
    private lazy var capture = KeyboardCapture { [unowned self] in received.append($0) }

    /// 依次交给截获，返回每个是不是被吞掉了。
    private func takes(_ events: CGEvent...) -> [Bool] { events.map { capture.takes($0, type: $0.type) } }

    /// 截获只把按键排进主队列，等主线程处理完。
    private func letMainCatchUp() {
        let done = expectation(description: "main")
        DispatchQueue.main.async { done.fulfill() }
        wait(for: [done], timeout: 5)
    }

    func testEverythingGoesToTheOtherMac() {
        // ⌘Tab、⌃← 和单独的字母，按下、重复、抬起都不留给本机。
        XCTAssertEqual(takes(keyboard.press(0x37), keyboard.press(0x30), keyboard.hold(0x30), keyboard.release(0x30), keyboard.release(0x37)), [true, true, true, true, true])
        XCTAssertEqual(takes(keyboard.press(0x3E), keyboard.press(0x7B), keyboard.release(0x3E), keyboard.release(0x7B)), [true, true, true, true])
        XCTAssertTrue(received.isEmpty, "回调只入队，不在截获线程上处理")
        letMainCatchUp()
        XCTAssertEqual(received.map(\.code), [0x37, 0x30, 0x30, 0x30, 0x37, 0x3E, 0x7B, 0x3E, 0x7B])
        XCTAssertEqual(received[2].kind, .press(isRepeat: true))
    }

    /// 真的截获在单独的线程上，在那里碰到输入法接口，进程会被系统终止。
    func testItRunsOffTheMainThread() {
        nonisolated(unsafe) let events = [keyboard.press(0x37), keyboard.systemKey(NX_KEYTYPE_CAPS_LOCK, isDown: true), keyboard.flipCapsLock(),
                                          keyboard.systemKey(NX_KEYTYPE_CAPS_LOCK, isDown: false), keyboard.release(0x37)]
        let capture = capture, done = expectation(description: "thread")
        Thread {
            XCTAssertTrue(events.allSatisfy { capture.takes($0, type: $0.type) })
            done.fulfill()
        }.start()
        wait(for: [done], timeout: 5)
        letMainCatchUp()
        XCTAssertEqual(received.map(\.code), [0x37, 0x39, 0x39, 0x39, 0x37])
    }

    func testKeysPressedBeforehandAreLeftAlone() {
        _ = keyboard.press(0x37)
        _ = keyboard.press(0x30)
        XCTAssertEqual(takes(keyboard.hold(0x30), keyboard.release(0x30), keyboard.release(0x37)), [false, false, false], "本机见过按下，也要见到抬起")
        XCTAssertEqual(takes(keyboard.press(0x30)), [true])
        letMainCatchUp()
        XCTAssertEqual(received.map(\.code), [0x30])
    }

    func testAfterStoppingOnlyTheKeysAlreadyTakenAreFollowed() {
        XCTAssertEqual(takes(keyboard.press(0x3B), keyboard.press(0x35)), [true, true])
        capture.stop()
        XCTAssertEqual(takes(keyboard.hold(0x35), keyboard.press(8), keyboard.release(0x35), keyboard.release(8), keyboard.release(0x3B)),
                       [true, false, true, false, true], "本机没见过按下，也不该见到重复和抬起")
        XCTAssertEqual(takes(keyboard.press(0x3B)), [false])
    }

    /// 停用期间漏掉的抬起，会让它以为这个键还截着。
    func testAModifierWhoseReleaseWasMissedGoesBackToThisMac() {
        XCTAssertEqual(takes(keyboard.press(0x37)), [true])
        _ = keyboard.release(0x37)
        capture.stop()
        XCTAssertEqual(takes(keyboard.press(0x37), keyboard.release(0x37)), [false, false])
    }

    func testCapsLockIsTakenButOtherSystemKeysAreNot() {
        XCTAssertEqual(takes(keyboard.systemKey(NX_KEYTYPE_CAPS_LOCK, isDown: true), keyboard.flipCapsLock(), keyboard.systemKey(NX_KEYTYPE_CAPS_LOCK, isDown: false)), [true, true, true])
        XCTAssertEqual(takes(keyboard.systemKey(NX_KEYTYPE_SOUND_UP, isDown: true), keyboard.systemKey(NX_KEYTYPE_SOUND_UP, isDown: false)), [false, false])
        letMainCatchUp()
        XCTAssertEqual(received.map(\.kind), [.capsLock(isDown: true), .capsLockFlip, .capsLock(isDown: false)])
    }

    func testADisabledTapIsTurnedOnAgain() {
        var enabled = 0
        capture.reenable = { enabled += 1 }
        for type in [CGEventType.tapDisabledByTimeout, .tapDisabledByUserInput] {
            XCTAssertFalse(capture.takes(CGEvent(source: nil)!, type: type))
        }
        XCTAssertEqual(enabled, 2)
        XCTAssertEqual(takes(keyboard.press(8)), [true])
        letMainCatchUp()
        XCTAssertEqual(received.map(\.code), [8])
    }

    /// 主线程卡死时，截下来的按键没人处理。不还给本机的话，整台机器的键盘都用不了，连强制退出都按不出来。
    func testTheKeyboardIsGivenBackWhileTheAppHangs() {
        var now: UInt64 = 1_000_000_000
        capture.now = { now }
        XCTAssertEqual(takes(keyboard.press(0x37)), [true])
        now += 1_000_000_000
        XCTAssertEqual(takes(keyboard.press(8)), [true], "停一下是常事")
        now += 1_000_000_000
        XCTAssertEqual(takes(keyboard.press(9), keyboard.release(8), keyboard.release(0x37)), [false, false, false])
        letMainCatchUp()
        XCTAssertEqual(takes(keyboard.release(9), keyboard.press(9)), [false, true], "缓过来就接着截")
        XCTAssertEqual(received.map(\.code), [0x37, 8])
    }
}

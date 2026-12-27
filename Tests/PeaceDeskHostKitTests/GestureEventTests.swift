import AppKit
import PeaceDeskCore
@testable import PeaceDeskHostKit
import XCTest

/// 手势事件怎么造苹果没有公开，所以在正跑着的系统上核对。哪天系统改了，先红的是这里。
///
/// 只创建和转换，一个也不投递。CGEvent 转成 NSEvent 要在主线程上做。
@MainActor final class GestureEventTests: XCTestCase {
    private static let mainDisplay: UInt32 = 1, leftDisplay: UInt32 = 2, missingDisplay: UInt32 = 3

    /// 只在注入器的队列上写；测试等那边都做完了才读。
    private final class Record: @unchecked Sendable {
        var events: [CGEvent] = []
        let done = DispatchSemaphore(value: 0)
    }

    /// 依次做完 `actions`，返回本来会投递的事件。
    private func posted(isCapsLockOn: Bool = false, _ actions: (InputInjector) -> Void) -> [CGEvent] {
        let record = Record()
        let injector = InputInjector(pressCapsLock: { _ in record.done.signal() }, post: { record.events.append($0) }, displayBounds: { display in
            switch display {
            case Self.missingDisplay: .zero
            case Self.leftDisplay: CGRect(x: -2560, y: -300, width: 2560, height: 1440)
            default: CGRect(x: 0, y: 0, width: 1728, height: 1117)
            }
        }, isCapsLockOn: { isCapsLockOn }, bringForward: { _ in false })
        actions(injector)
        // 队列按顺序做事，这一下到了，前面的就都做完了。
        injector.inject(.capsLockKey(isDown: false))
        XCTAssertEqual(record.done.wait(timeout: .now() + 30), .success)
        return record.events
    }

    private func gesture(_ phase: TrackpadGesture.Phase, _ amount: Float = 0, of kind: TrackpadGesture.Kind = .magnify, at position: PointerPosition? = nil, flags: ModifierFlags = []) -> InputEvent {
        .gesture(TrackpadGesture(kind: kind, phase: phase, amount: amount), at: position ?? at(0.5, 0.5), flags: flags)
    }

    private func at(_ x: Float, _ y: Float, on display: UInt32 = 0) -> PointerPosition { PointerPosition(sequence: 1, x: x, y: y, display: display) }

    private func gestures(in events: [CGEvent]) -> [CGEvent] { events.filter { $0.type.rawValue == 29 } }

    // MARK: 造得对不对

    func testTheSystemReadsTheGesturesWeBuild() throws {
        for (phase, seen) in [(.began, .began), (.changed, .changed), (.ended, .ended), (.cancelled, .cancelled)] as [(TrackpadGesture.Phase, NSEvent.Phase)] {
            let pinch = try XCTUnwrap(NSEvent(cgEvent: XCTUnwrap(.gesture(TrackpadGesture(kind: .magnify, phase: phase, amount: 0.125), from: nil))))
            XCTAssertEqual(pinch.type, .magnify, "\(phase)")
            XCTAssertEqual(pinch.magnification, 0.125, accuracy: 0.0001, "\(phase)")
            XCTAssertEqual(pinch.phase, seen)
            let turn = try XCTUnwrap(NSEvent(cgEvent: XCTUnwrap(.gesture(TrackpadGesture(kind: .rotate, phase: phase, amount: -7.5), from: nil))))
            XCTAssertEqual(turn.type, .rotate, "\(phase)")
            XCTAssertEqual(turn.rotation, -7.5, accuracy: 0.0001, "\(phase)")
            XCTAssertEqual(turn.phase, seen)
        }
        let tap = try XCTUnwrap(NSEvent(cgEvent: XCTUnwrap(.gesture(.smartMagnify, from: nil))))
        XCTAssertEqual(tap.type, .smartMagnify)
        XCTAssertEqual(tap.phase, [], "触控板自己发的没有阶段")
    }

    // MARK: 投递到哪里

    func testAGestureHappensUnderThePointer() throws {
        let events = posted {
            $0.aim(at: Self.leftDisplay)
            $0.inject(gesture(.began, at: at(0.25, 0.5), flags: .option))
            $0.inject(gesture(.changed, 0.1, at: at(0.25, 0.5), flags: .option))
            // 多开的窗口带着是哪块屏，和会话正在看的无关。
            $0.inject(gesture(.began, of: .rotate, at: at(0.5, 0.5, on: Self.mainDisplay)))
        }
        // 应用按鼠标在哪认人。位置要先到，手势才落在它上面。
        XCTAssertEqual(events.map(\.type.rawValue), [CGEventType.mouseMoved.rawValue, 29, 29, CGEventType.mouseMoved.rawValue, 29])
        let left = CGPoint(x: -1920, y: 420), main = CGPoint(x: 864, y: 558.5)
        XCTAssertEqual(events.map(\.location), [left, left, left, main, main])
        XCTAssertEqual(gestures(in: events).map(\.flags), [.maskAlternate, .maskAlternate, []])
        XCTAssertEqual(try gestures(in: events).map { try XCTUnwrap(NSEvent(cgEvent: $0)).type }, [.magnify, .magnify, .rotate])
    }

    func testCapsLockStateComesFromThisMac() {
        let events = posted(isCapsLockOn: true) { $0.inject(.gesture(.smartMagnify, at: at(0.5, 0.5), flags: [.capsLock, .shift])) }
        XCTAssertEqual(gestures(in: events).map(\.flags), [[.maskShift, .maskAlphaShift]])
        XCTAssertEqual(gestures(in: posted { $0.inject(.gesture(.smartMagnify, at: at(0.5, 0.5), flags: .capsLock)) }).map(\.flags), [[]])
    }

    /// 捏到一半，那块屏拔掉了。不收尾的话，应用会一直等着。
    func testAGestureStillEndsWhenItsScreenIsGone() {
        let events = posted {
            $0.aim(at: Self.missingDisplay)
            $0.inject(gesture(.began))
            $0.inject(gesture(.cancelled))
        }
        XCTAssertTrue(events.isEmpty, "从头就不知道在哪")
        let interrupted = posted {
            $0.inject(gesture(.began))
            $0.aim(at: Self.missingDisplay)
            $0.inject(gesture(.changed, 0.1))
            $0.inject(gesture(.cancelled))
        }
        XCTAssertEqual(gestures(in: interrupted).map { NSEvent(cgEvent: $0)?.phase }, [.began, .cancelled])
        XCTAssertEqual(Set(interrupted.map(\.location.x)), [864], "停在原来的地方")
    }

    /// 遮着屏幕时靠进程号放行；从别的源来的一投递，压着本地键盘的时间就按那个源的算。
    func testGesturesComeFromTheSameSourceAsKeys() {
        let events = gestures(in: posted {
            $0.inject(gesture(.began))
            $0.inject(.gesture(.smartMagnify, at: at(0.5, 0.5), flags: []))
        })
        XCTAssertEqual(events.map { $0.getIntegerValueField(.eventSourceStateID) }, Array(repeating: Int64(CGEventSourceStateID.hidSystemState.rawValue), count: 2))
        XCTAssertEqual(events.map { $0.getIntegerValueField(.eventSourceUnixProcessID) }, Array(repeating: Int64(getpid()), count: 2))
    }

    // MARK: 半截的手势

    /// 按着 ⌘ 捏到一半换了屏：只取消手势，⌘ 还按着。
    func testCancellingAGestureKeepsTheModifiersThatAreStillDown() {
        var held = HeldInputs()
        let events = posted { injector in
            let command: UInt16 = 0x37, place = at(0.5, 0.5)
            for event in [.key(code: command, isDown: true, isRepeat: false, flags: .command), gesture(.began, flags: .command), gesture(.changed, 0.2, flags: .command)] {
                held.apply(event).forEach(injector.inject)
            }
            held.cancelGestures().forEach(injector.inject)
            injector.movePointer(to: PointerPosition(sequence: 2, x: 0.75, y: place.y), heldButtons: [])
            held.releaseAll().forEach(injector.inject)
        }
        XCTAssertEqual(gestures(in: events).map { NSEvent(cgEvent: $0)?.phase }, [.began, .changed, .cancelled])
        XCTAssertEqual(gestures(in: events).map(\.flags), [.maskCommand, .maskCommand, .maskCommand])
        XCTAssertEqual(events.suffix(2).map(\.type), [.mouseMoved, .flagsChanged])
        XCTAssertEqual(events.suffix(2).map(\.flags), [.maskCommand, []])
    }
}

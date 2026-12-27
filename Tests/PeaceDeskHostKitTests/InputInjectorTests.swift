import AppKit
import PeaceDeskCore
@testable import PeaceDeskHostKit
import XCTest

/// 事件都用替身接住，只看造得对不对，一个也不投递。
final class InputInjectorTests: XCTestCase {
    private static let mainDisplay: UInt32 = 1, leftDisplay: UInt32 = 2, missingDisplay: UInt32 = 3

    /// 只在注入器的队列上写；测试等那边都做完了才读。
    private final class Record: @unchecked Sendable {
        var events: [CGEvent] = []
        var capsLock: [Bool] = []
        /// 大写锁定的回调发生时，已经投递了几个事件。
        var postedBeforeCapsLock: [Int] = []
        let done = DispatchSemaphore(value: 0)
    }

    /// 依次做完 `actions`，返回本来会投递的事件。
    @discardableResult
    private func record(isCapsLockOn: Bool = false, bringForward: @escaping @Sendable (CGPoint) -> Bool = { _ in false }, _ actions: (InputInjector) -> Void) -> Record {
        let record = Record()
        let injector = InputInjector(
            pressCapsLock: { isDown in
                record.capsLock.append(isDown)
                record.postedBeforeCapsLock.append(record.events.count)
                if record.capsLock.suffix(2) == [false, false] { record.done.signal() }
            },
            post: { record.events.append($0) },
            displayBounds: { display in
                switch display {
                case Self.missingDisplay: .zero
                case Self.leftDisplay: CGRect(x: -2560, y: -300, width: 2560, height: 1440)
                default: CGRect(x: 0, y: 0, width: 1728, height: 1117)
                }
            },
            isCapsLockOn: { isCapsLockOn }, bringForward: bringForward)
        actions(injector)
        // 队列按顺序做事，这两下到了，前面的就都做完了。
        injector.inject(.capsLockKey(isDown: false))
        injector.inject(.capsLockKey(isDown: false))
        XCTAssertEqual(record.done.wait(timeout: .now() + 30), .success)
        return record
    }

    private func at(_ x: Float, _ y: Float) -> PointerPosition { PointerPosition(sequence: 1, x: x, y: y) }

    /// 问「鼠标底下是什么」时，画面上的位置要换成正在看的那块屏上的。
    func testLocatingAPlaceOnTheScreenBeingWatched() async {
        let left = CGRect(x: -2560, y: -300, width: 2560, height: 1440)
        let injector = InputInjector(pressCapsLock: { _ in }, post: { _ in XCTFail("只是问，不能碰鼠标") }, displayBounds: { $0 == Self.leftDisplay ? left : .zero }, isCapsLockOn: { false }, bringForward: { _ in false })
        injector.aim(at: Self.leftDisplay)
        let place = await injector.locate(at(0.25, 0.5))
        XCTAssertEqual(place?.point, CGPoint(x: -1920, y: 420))
        XCTAssertEqual(place?.screen, left)
        injector.aim(at: Self.missingDisplay)
        let gone = await injector.locate(at(0.25, 0.5))
        XCTAssertNil(gone)
    }

    // MARK: 键盘

    func testKeysKeepTheirCodeModifiersAndRepeat() {
        let shortcut: ModifierFlags = [.command, .shift, ModifierFlags(rawValue: 0x8), ModifierFlags(rawValue: 0x2)]
        let events = record {
            $0.inject(.key(code: 0x08, isDown: true, isRepeat: false, flags: shortcut))
            $0.inject(.key(code: 0x08, isDown: true, isRepeat: true, flags: shortcut))
            $0.inject(.key(code: 0x08, isDown: false, isRepeat: false, flags: []))
        }.events
        XCTAssertEqual(events.map(\.type), [.keyDown, .keyDown, .keyUp])
        XCTAssertEqual(events.map { $0.getIntegerValueField(.keyboardEventKeycode) }, [8, 8, 8])
        XCTAssertEqual(events.map { $0.getIntegerValueField(.keyboardEventAutorepeat) }, [0, 1, 0])
        XCTAssertEqual(events.map(\.flags.rawValue), [0x12000A, 0x12000A, 0], "标志原样照搬，左右键之分也要在")
        XCTAssertEqual(events.map { $0.getIntegerValueField(.eventSourceStateID) }, Array(repeating: Int64(CGEventSourceStateID.hidSystemState.rawValue), count: 3))
    }

    func testModifierKeysArriveAsFlagChanges() {
        for code: UInt16 in [0x36, 0x37, 0x38, 0x3A, 0x3B, 0x3C, 0x3D, 0x3E, 0x3F] {
            let events = record {
                $0.inject(.key(code: code, isDown: true, isRepeat: false, flags: .command))
                $0.inject(.key(code: code, isDown: false, isRepeat: false, flags: []))
            }.events
            XCTAssertEqual(events.map(\.type), [.flagsChanged, .flagsChanged], "\(code)")
            XCTAssertEqual(events.map { $0.getIntegerValueField(.keyboardEventKeycode) }, [Int64(code), Int64(code)])
            XCTAssertEqual(events.map(\.flags), [.maskCommand, []], "抬起之后不能剩下任何标志，否则等于一直按着")
        }
    }

    func testArrowAndFunctionKeysAlwaysCarryTheirOwnFlags() {
        let complete: ModifierFlags = [.control, .numericPad, .function]
        let events = record {
            $0.inject(.key(code: 0x7B, isDown: true, isRepeat: false, flags: complete))
            // 断线时补的抬起不带任何标志。
            $0.inject(.key(code: 0x7B, isDown: false, isRepeat: false, flags: []))
            $0.inject(.key(code: 0x63, isDown: true, isRepeat: false, flags: .control))
            $0.inject(.key(code: 0x00, isDown: true, isRepeat: false, flags: []))
        }.events
        XCTAssertEqual(events[0].flags, [.maskControl, .maskNumericPad, .maskSecondaryFn])
        XCTAssertEqual(events[1].flags, [.maskNumericPad, .maskSecondaryFn])
        XCTAssertEqual(events[2].flags, [.maskControl, .maskSecondaryFn])
        XCTAssertEqual(events[3].flags, [], "字母带上 fn 会变成地球键的快捷键")
    }

    func testCapsLockStateComesFromThisMac() {
        let typed = InputEvent.key(code: 0, isDown: true, isRepeat: false, flags: [.capsLock, .shift])
        XCTAssertEqual(record { $0.inject(typed) }.events[0].flags, .maskShift, "主控端开着大写锁定不关被控机的事")
        XCTAssertEqual(record(isCapsLockOn: true) { $0.inject(typed) }.events[0].flags, [.maskShift, .maskAlphaShift])
        let letter = InputEvent.key(code: 0, isDown: true, isRepeat: false, flags: [])
        XCTAssertEqual(record(isCapsLockOn: true) { $0.inject(letter) }.events[0].flags, .maskAlphaShift)
    }

    func testCapsLockKeyIsHandedOverInOrder() {
        let result = record {
            $0.inject(.key(code: 0, isDown: true, isRepeat: false, flags: []))
            $0.inject(.capsLockKey(isDown: true))
            $0.inject(.capsLockKey(isDown: false))
            $0.inject(.key(code: 0, isDown: false, isRepeat: false, flags: []))
            $0.inject(.key(code: HeldInputs.capsLockKey, isDown: true, isRepeat: false, flags: .capsLock))
        }
        XCTAssertEqual(result.capsLock.prefix(2), [true, false])
        XCTAssertEqual(result.postedBeforeCapsLock.prefix(2), [1, 1])
        XCTAssertEqual(result.events.map(\.type), [.keyDown, .keyUp], "大写锁定不能当成普通键投递")
    }

    func testImpossibleKeyCodesAreDropped() {
        let events = record {
            for code: UInt16 in [0x100, 0x137, .max] { $0.inject(.key(code: code, isDown: true, isRepeat: false, flags: [])) }
            $0.inject(.releaseAll)
        }.events
        XCTAssertTrue(events.isEmpty)
    }

    // MARK: 鼠标

    func testPositionsFollowTheAimedDisplay() {
        let events = record {
            $0.aim(at: Self.mainDisplay)
            $0.movePointer(to: at(0.5, 0.5), heldButtons: [])
            $0.aim(at: Self.leftDisplay)
            $0.movePointer(to: at(0.5, 0.5), heldButtons: [])
            $0.movePointer(to: at(0, 0), heldButtons: [])
            $0.movePointer(to: at(1, 1), heldButtons: [])
        }.events
        XCTAssertEqual(events.map(\.type), [.mouseMoved, .mouseMoved, .mouseMoved, .mouseMoved])
        XCTAssertEqual(events.map(\.location), [
            CGPoint(x: 864, y: 558.5), CGPoint(x: -1280, y: 420), CGPoint(x: -2560, y: -300),
            // 再过去一点就是主屏了。
            CGPoint(x: -1, y: 1139),
        ])
    }

    /// 几块屏各开一个窗口时，事件自己带着在哪块屏上。不带的还是会话正在看的那块。
    func testPositionsCanNameTheirOwnDisplay() {
        func at(_ x: Float, _ y: Float, on display: UInt32) -> PointerPosition { PointerPosition(sequence: 1, x: x, y: y, display: display) }
        let events = record {
            $0.aim(at: Self.mainDisplay)
            $0.inject(.button(0, isDown: true, clickCount: 1, at: at(0.5, 0.5, on: 0), flags: []))
            $0.movePointer(to: at(0.5, 0.5, on: Self.leftDisplay), heldButtons: [0])
            $0.inject(.button(0, isDown: false, clickCount: 1, at: at(0.5, 0.5, on: Self.leftDisplay), flags: []))
            $0.inject(.scroll(ScrollDelta(x: 0, y: 5, isPrecise: true, phase: 0, momentumPhase: 0), at: at(0, 0, on: Self.leftDisplay), flags: []))
            $0.inject(.button(0, isDown: true, clickCount: 1, at: at(0.5, 0.5, on: Self.missingDisplay), flags: []))
        }.events
        let main = CGPoint(x: 864, y: 558.5), left = CGPoint(x: -1280, y: 420), corner = CGPoint(x: -2560, y: -300)
        XCTAssertEqual(events.map(\.type), [.mouseMoved, .leftMouseDown, .leftMouseDragged, .leftMouseUp, .mouseMoved, .scrollWheel], "屏幕不见了就不点")
        XCTAssertEqual(events.map(\.location), [main, main, left, left, corner, corner])
    }

    func testMovingWithAButtonHeldIsADrag() {
        let events = record {
            for held: [UInt8] in [[0], [1], [2], [4], [1, 0]] { $0.movePointer(to: at(0.5, 0.5), heldButtons: held) }
        }.events
        XCTAssertEqual(events.map(\.type), [.leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .otherMouseDragged, .leftMouseDragged])
        XCTAssertEqual(events.map { $0.getIntegerValueField(.mouseEventButtonNumber) }, [0, 1, 2, 4, 0])
    }

    func testMovesCarryDistanceAndHeldModifiers() {
        let events = record {
            $0.movePointer(to: at(0, 0), heldButtons: [])
            $0.inject(.key(code: 0x3A, isDown: true, isRepeat: false, flags: .option))
            // 方向键自带的标志不是按着的修饰键。
            $0.inject(.key(code: 0x7B, isDown: true, isRepeat: false, flags: [.option, .numericPad, .function]))
            $0.movePointer(to: at(0.5, 0.25), heldButtons: [0])
            $0.inject(.key(code: 0x3A, isDown: false, isRepeat: false, flags: []))
            $0.movePointer(to: at(0.25, 0.25), heldButtons: [0])
        }.events.filter { $0.type == .mouseMoved || $0.type == .leftMouseDragged }
        XCTAssertEqual(events.map { $0.getIntegerValueField(.mouseEventDeltaX) }, [0, 864, -432])
        XCTAssertEqual(events.map { $0.getIntegerValueField(.mouseEventDeltaY) }, [0, 279, 0])
        XCTAssertEqual(events.map(\.flags), [[], .maskAlternate, []], "按着 ⌥ 拖是复制")
    }

    func testClicksFirstBringThePointerThere() {
        let events = record {
            $0.movePointer(to: at(0, 0), heldButtons: [])
            $0.inject(.button(0, isDown: true, clickCount: 1, at: at(0.5, 0), flags: .command))
            $0.inject(.button(0, isDown: false, clickCount: 1, at: at(0.25, 0), flags: .command))
            $0.inject(.button(1, isDown: true, clickCount: 1, at: at(0.25, 0), flags: []))
        }.events
        XCTAssertEqual(events.map(\.type), [.mouseMoved, .mouseMoved, .leftMouseDown, .leftMouseDragged, .leftMouseUp, .rightMouseDown])
        XCTAssertEqual(events.map(\.location.x), [0, 864, 864, 432, 432, 432])
        XCTAssertEqual(events[2].flags, .maskCommand)
    }

    func testDoubleClicksAndExtraButtons() {
        let events = record {
            $0.movePointer(to: at(0.5, 0.5), heldButtons: [])
            for (button, count) in [(0, 1), (0, 2), (2, 1), (4, 3)] as [(UInt8, UInt8)] {
                $0.inject(.button(button, isDown: true, clickCount: count, at: at(0.5, 0.5), flags: []))
                $0.inject(.button(button, isDown: false, clickCount: count, at: at(0.5, 0.5), flags: []))
            }
        }.events.dropFirst()
        XCTAssertEqual(events.map(\.type), [.leftMouseDown, .leftMouseUp, .leftMouseDown, .leftMouseUp,
                                            .otherMouseDown, .otherMouseUp, .otherMouseDown, .otherMouseUp])
        XCTAssertEqual(events.map { $0.getIntegerValueField(.mouseEventClickState) }, [1, 1, 2, 2, 1, 1, 3, 3])
        XCTAssertEqual(events.map { $0.getIntegerValueField(.mouseEventButtonNumber) }, [0, 0, 0, 0, 2, 2, 4, 4])
    }

    func testDraggingKeepsTheClickCount() {
        let events = record {
            $0.inject(.button(0, isDown: true, clickCount: 2, at: at(0.5, 0.5), flags: []))
            $0.movePointer(to: at(0.6, 0.5), heldButtons: [0])
        }.events
        XCTAssertEqual(events.last?.getIntegerValueField(.mouseEventClickState), 2, "双击后拖动是按词选择")
    }

    func testAButtonIsReleasedEvenAfterItsDisplayIsGone() {
        let events = record {
            $0.inject(.button(0, isDown: true, clickCount: 1, at: at(0.5, 0.5), flags: []))
            $0.aim(at: Self.missingDisplay)
            $0.movePointer(to: at(0.6, 0.6), heldButtons: [0])
            $0.inject(.button(0, isDown: false, clickCount: 1, at: at(0.7, 0.7), flags: []))
            $0.inject(.button(0, isDown: true, clickCount: 1, at: at(0.7, 0.7), flags: []))
            $0.inject(.scroll(ScrollDelta(x: 0, y: 1, isPrecise: true), at: at(0.7, 0.7), flags: []))
        }.events
        XCTAssertEqual(events.map(\.type), [.mouseMoved, .leftMouseDown, .leftMouseUp], "不知道点在哪就不点，但按下去的一定要抬起来")
        XCTAssertEqual(events.last?.location, CGPoint(x: 864, y: 558.5))
    }

    /// 取消拖放：拖着的那个应用在最前面才按 Esc，然后回到按下的地方松手。拖到了哪里都不能在那里放下。
    func testADragIsCancelledWhereItBegan() {
        func events(isFrontmost: Bool) -> [CGEvent] {
            record(bringForward: { point in
                XCTAssertEqual(point, CGPoint(x: 432, y: 558.5), "拖起来的地方是谁的窗口")
                return isFrontmost
            }) {
                $0.aim(at: Self.mainDisplay)
                $0.inject(.button(0, isDown: true, clickCount: 1, at: at(0.25, 0.5), flags: []))
                $0.movePointer(to: at(0.75, 0.5), heldButtons: [0])
                $0.cancelDrag(releasingAt: at(0.25, 0.5))
                $0.cancelDrag(releasingAt: at(0.25, 0.5))
                $0.movePointer(to: at(0.5, 0.5), heldButtons: [])
            }.events
        }
        let begun: [CGEventType] = [.mouseMoved, .leftMouseDown, .leftMouseDragged], ended: [CGEventType] = [.leftMouseDragged, .leftMouseUp, .mouseMoved]
        let cancelled = events(isFrontmost: true)
        XCTAssertEqual(cancelled.map(\.type), begun + [.keyDown, .keyUp] + ended, "只取消一次")
        XCTAssertEqual(cancelled[3...4].map { $0.getIntegerValueField(.keyboardEventKeycode) }, [0x35, 0x35])
        XCTAssertEqual(cancelled[5...6].map(\.location), [CGPoint(x: 432, y: 558.5), CGPoint(x: 432, y: 558.5)])
        XCTAssertEqual(events(isFrontmost: false).map(\.type), begun + ended, "最前面的是别的应用，Esc 会关掉它的东西")
    }

    /// 屏幕拔掉了，不知道当初按在哪：原地松手，也不能一直按着。
    func testADragIsReleasedEvenAfterItsDisplayIsGone() {
        let events = record {
            $0.aim(at: Self.mainDisplay)
            $0.inject(.button(0, isDown: true, clickCount: 1, at: at(0.25, 0.5), flags: []))
            $0.aim(at: Self.missingDisplay)
            $0.cancelDrag(releasingAt: at(0.25, 0.5))
        }.events
        XCTAssertEqual(events.last?.type, .leftMouseUp)
    }

    /// 按下、拖动、松开是同一个编号，下一次按下换新的。有的应用靠它认出是同一次拖动，对不上就不理会。
    func testAPressItsDragsAndItsReleaseShareANumber() {
        func numbers(_ actions: (InputInjector) -> Void) -> [CGEventType: [Int64]] {
            Dictionary(grouping: record(actions).events, by: \.type).mapValues { $0.map { $0.getIntegerValueField(.mouseEventNumber) } }
        }
        func press(_ button: UInt8, _ isDown: Bool) -> InputEvent { .button(button, isDown: isDown, clickCount: 1, at: at(0.5, 0.5), flags: []) }
        let left = numbers {
            for _ in 0..<2 {
                $0.inject(press(0, true))
                $0.movePointer(to: at(0.6, 0.5), heldButtons: [0])
                $0.inject(press(0, false))
            }
        }
        XCTAssertEqual(left[.leftMouseDown], left[.leftMouseUp])
        // 松开之前补的那一步也算拖动。
        XCTAssertEqual(left[.leftMouseDragged], left[.leftMouseDown]?.flatMap { [$0, $0] })
        XCTAssertEqual(Set(left[.leftMouseDown] ?? []).subtracting([0]).count, 2, "\(left)")

        let both = numbers {
            $0.inject(press(1, true))
            $0.inject(press(0, true))
            $0.movePointer(to: at(0.6, 0.5), heldButtons: [1, 0])
            $0.inject(press(0, false))
            $0.movePointer(to: at(0.7, 0.5), heldButtons: [1])
            $0.inject(press(1, false))
        }
        XCTAssertEqual(both[.leftMouseDown], both[.leftMouseUp])
        XCTAssertEqual(both[.rightMouseDown], both[.rightMouseUp])
        XCTAssertNotEqual(both[.leftMouseDown], both[.rightMouseDown], "同时按着两个，各是各的")
        XCTAssertEqual(Set(both[.rightMouseDragged] ?? []), Set(both[.rightMouseDown] ?? []))

        let cancelled = numbers {
            $0.inject(press(0, true))
            $0.movePointer(to: at(0.6, 0.5), heldButtons: [0])
            $0.cancelDrag(releasingAt: at(0.5, 0.5))
        }
        XCTAssertEqual(cancelled[.leftMouseUp], cancelled[.leftMouseDown], "替人取消的也是那一次")
        XCTAssertEqual(Set(cancelled[.leftMouseDragged] ?? []), Set(cancelled[.leftMouseDown] ?? []))
    }

    // MARK: 滚动

    private func scrolls(_ deltas: ScrollDelta..., flags: ModifierFlags = []) -> [CGEvent] {
        record {
            $0.movePointer(to: at(0.5, 0.5), heldButtons: [])
            for delta in deltas { $0.inject(.scroll(delta, at: at(0.5, 0.5), flags: flags)) }
        }.events.filter { $0.type == .scrollWheel }
    }

    func testPixelScrollingFillsEveryField() throws {
        let event = scrolls(ScrollDelta(x: -20, y: 7, isPrecise: true, phase: 2), flags: .shift)[0]
        XCTAssertEqual(event.location, CGPoint(x: 864, y: 558.5))
        XCTAssertEqual(event.flags, .maskShift)
        XCTAssertEqual(event.getIntegerValueField(.scrollWheelEventIsContinuous), 1)
        XCTAssertEqual(event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1), 7)
        XCTAssertEqual(event.getIntegerValueField(.scrollWheelEventPointDeltaAxis2), -20)
        XCTAssertEqual(event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1), 0.7, accuracy: 0.001)
        XCTAssertEqual(event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2), -2, accuracy: 0.001)
        XCTAssertEqual(event.getIntegerValueField(.scrollWheelEventScrollPhase), 2)
        XCTAssertEqual(event.getIntegerValueField(.scrollWheelEventMomentumPhase), 0)
        let seen = try XCTUnwrap(NSEvent(cgEvent: event))
        XCTAssertTrue(seen.hasPreciseScrollingDeltas)
        XCTAssertEqual(seen.scrollingDeltaY, 7)
        XCTAssertEqual(seen.scrollingDeltaX, -20)
        XCTAssertEqual(seen.phase, .changed)
    }

    func testMomentumPhasesSurvive() {
        let events = scrolls(ScrollDelta(x: 0, y: 9, isPrecise: true, momentumPhase: 1), ScrollDelta(x: 0, y: 5, isPrecise: true, momentumPhase: 2),
                             ScrollDelta(x: 0, y: 0, isPrecise: true, momentumPhase: 3))
        XCTAssertEqual(events.map { $0.getIntegerValueField(.scrollWheelEventMomentumPhase) }, [1, 2, 3])
        XCTAssertEqual(events.map { NSEvent(cgEvent: $0)?.momentumPhase }, [.began, .changed, .ended], "结束那次没有位移，也要送到")
    }

    func testWheelScrollingGoesByLine() throws {
        let events = scrolls(ScrollDelta(x: 0, y: -3, isPrecise: false), ScrollDelta(x: 0, y: 0.1, isPrecise: false))
        XCTAssertEqual(events.map { $0.getIntegerValueField(.scrollWheelEventIsContinuous) }, [0, 0])
        XCTAssertEqual(events.map { $0.getIntegerValueField(.scrollWheelEventDeltaAxis1) }, [-3, 1], "慢慢拨一格不到一行，也不能变成没动")
        XCTAssertEqual(events.map { $0.getIntegerValueField(.scrollWheelEventPointDeltaAxis1) }, [-30, 1])
        XCTAssertEqual(try XCTUnwrap(NSEvent(cgEvent: events[1])).scrollingDeltaY, 0.1, accuracy: 0.001)
    }

    func testFractionsOfAPixelAddUp() {
        let quarter = ScrollDelta(x: 0, y: 0.25, isPrecise: true, phase: 2)
        let events = scrolls(quarter, quarter, quarter, quarter, quarter)
        XCTAssertEqual(events.map { $0.getIntegerValueField(.scrollWheelEventPointDeltaAxis1) }, [0, 0, 0, 1, 0])
    }

    func testAbsurdScrollingDoesNotCrash() {
        let huge = Float.greatestFiniteMagnitude
        let events = scrolls(ScrollDelta(x: huge, y: -huge, isPrecise: true, phase: 255, momentumPhase: 255),
                             ScrollDelta(x: -huge, y: huge, isPrecise: false), ScrollDelta(x: 0, y: 1, isPrecise: true))
        XCTAssertEqual(events.count, 3)
        XCTAssertEqual(events[2].getIntegerValueField(.scrollWheelEventPointDeltaAxis1), 1)
    }

    // MARK: 顺序

    func testEverythingStaysInOrder() {
        let events = record { injector in
            for index in 0..<500 {
                injector.movePointer(to: at(Float(index) / 1728, 0), heldButtons: [])
                injector.inject(.key(code: UInt16(index % 50), isDown: true, isRepeat: false, flags: []))
            }
        }.events
        XCTAssertEqual(events.map { $0.type == .mouseMoved ? Int($0.location.x.rounded()) : Int($0.getIntegerValueField(.keyboardEventKeycode)) },
                       (0..<500).flatMap { [$0, $0 % 50] })
    }
}

import CoreGraphics
import PeaceDeskCore
import Synchronization
import XCTest
@testable import PeaceDeskHostKit

/// 遮着屏幕时压住本地键盘。事件都用替身接住，只看事件源上设了什么、该投的投了没有，一个也不投递。
final class LocalKeyboardSuppressionTests: XCTestCase {
    /// 只在注入器的队列上写；测试等那边都做完了才读。
    private final class Record: @unchecked Sendable {
        var events: [CGEvent] = []
        let done = DispatchSemaphore(value: 0)
        /// 大写锁定的回调里要用它。
        weak var injector: InputInjector?
    }

    /// 依次做完 `actions`，返回本来会投递的事件。按下大写锁定时，投递一个别处造好的按键。
    @discardableResult
    private func record(_ actions: (InputInjector) -> Void) -> [CGEvent] {
        let record = Record()
        let injector = InputInjector(pressCapsLock: { isDown in
            guard isDown else { return _ = record.done.signal() }
            record.injector?.postPrepared(CGEvent(keyboardEventSource: CGEventSource(stateID: .privateState), virtualKey: 0x68, keyDown: true)!)
        }, post: { record.events.append($0) }, displayBounds: { _ in CGRect(x: 0, y: 0, width: 1_920, height: 1_080) }, isCapsLockOn: { false }, bringForward: { _ in false })
        record.injector = injector
        actions(injector)
        injector.inject(.capsLockKey(isDown: false))
        XCTAssertEqual(record.done.wait(timeout: .now() + 30), .success)
        return record.events
    }

    private func key(_ code: UInt16, isDown: Bool = true) -> InputEvent { .key(code: code, isDown: isDown, isRepeat: false, flags: []) }

    private func filter(of source: CGEventSource) -> CGEventFilterMask { source.getLocalEventsFilterDuringSuppressionState(.eventSuppressionStateSuppressionInterval) }

    func testHoldsTheKeyboardAndLetsTheMouseThrough() throws {
        let source = try XCTUnwrap(CGEventSource(stateID: .privateState)), queue = DispatchQueue(label: "test"), posted = Mutex<[CGEventType]>([])
        source.localEventsSuppressionInterval = 0
        let original = filter(of: source)
        var suppression: LocalKeyboardSuppression? = queue.sync { LocalKeyboardSuppression(on: source, queue: queue) { event in posted.withLock { $0.append(event.type) } } }
        XCTAssertEqual(source.localEventsSuppressionInterval, 2)
        XCTAssertEqual(filter(of: source), [.permitLocalMouseEvents, .permitSystemDefinedEvents], "鼠标要数那三下点击，不能一起丢掉")
        // 一次管两秒，每秒续一次。
        let deadline = Date.now + 10
        while posted.withLock(\.count) < 2 {
            guard Date.now < deadline else { return XCTFail("没有续上") }
            usleep(5_000)
        }
        let before = posted.withLock(\.count)
        queue.sync { withExtendedLifetime(suppression) { suppression = nil } }
        XCTAssertEqual(posted.withLock(\.self), Array(repeating: .null, count: before + 1), "放开时要再投一个，不然键盘还要过两秒才还给人")
        XCTAssertEqual(source.localEventsSuppressionInterval, 0)
        XCTAssertEqual(filter(of: source), original)
    }

    /// 不遮的时候，投递的事件一个不多、一个不改。
    func testNothingChangesUnlessTheScreenIsCovered() {
        let events = record {
            $0.suppressLocalKeyboard(false)
            $0.inject(key(0))
            $0.inject(.capsLockKey(isDown: true))
            $0.inject(key(0, isDown: false))
        }
        XCTAssertEqual(events.map(\.type), [.keyDown, .keyDown, .keyUp])
        XCTAssertNotEqual(events[1].getIntegerValueField(.eventSourceStateID), Int64(CGEventSourceStateID.hidSystemState.rawValue))
    }

    func testInjectionGoesOnWhileTheScreenIsCovered() {
        let events = record {
            for _ in 0..<2 { $0.suppressLocalKeyboard(true) }
            $0.inject(key(0))
            $0.inject(.capsLockKey(isDown: true))
            for _ in 0..<2 { $0.suppressLocalKeyboard(false) }
            $0.inject(key(0, isDown: false))
        }
        XCTAssertEqual(events.map(\.type).filter { $0 != .null }, [.keyDown, .keyDown, .keyUp])
        XCTAssertEqual(events.map(\.type).suffix(2), [.null, .keyUp], "放开的那一个正好在撤下来的时候")
        // 从别的源来的事件一投递，压着的时间就按那个源的算，等于放开了。
        XCTAssertEqual(Set(events.map { $0.getIntegerValueField(.eventSourceStateID) }), [Int64(CGEventSourceStateID.hidSystemState.rawValue)])
    }

    /// 靠它分清那台 Mac 是远程解的锁，还是坐在前面的人解的。
    func testOnlyReturnAndClicksCountAsConfirming() {
        let position = PointerPosition(sequence: 1, x: 0.5, y: 0.5)
        var injector: InputInjector!
        record {
            injector = $0
            for code: UInt16 in [0, 53, 49] { $0.inject(key(code)) }
            $0.inject(key(36, isDown: false))
            $0.inject(.button(0, isDown: false, clickCount: 1, at: position, flags: []))
            $0.movePointer(to: position, heldButtons: [])
        }
        XCTAssertEqual(injector.confirmedAt, 0)
        for event in [key(36), key(76), .button(0, isDown: true, clickCount: 1, at: position, flags: [])] {
            record {
                injector = $0
                $0.inject(event)
            }
            XCTAssertGreaterThan(injector.confirmedAt, 0, "\(event)")
        }
    }
}

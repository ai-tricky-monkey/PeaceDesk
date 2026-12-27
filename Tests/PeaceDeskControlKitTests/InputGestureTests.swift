import AppKit
@testable import PeaceDeskControlKit
import PeaceDeskCore
@testable import PeaceDeskHostKit
import PeaceDeskTestKit
import XCTest

extension RemoteScreenView {
    /// 手指在画面上做了这一步。从没显示过的窗口不派发手势，所以直接交给视图。
    ///
    /// - Parameters:
    ///   - place: 窗口坐标，原点在左下角。
    ///   - systemPhase: 换成系统的另一个阶段，0 是没有阶段。
    func perform(_ gesture: TrackpadGesture, at place: NSPoint, flags: CGEventFlags = [], systemPhase: Int64? = nil) throws {
        let event = try XCTUnwrap(CGEvent.gesture(gesture, from: nil))
        // 没有窗口的 CGEvent 转过来，位置是翻转后的屏幕坐标，所以先翻一次。
        event.location = CGPoint(x: place.x, y: CGDisplayBounds(CGMainDisplayID()).height - place.y)
        event.flags = flags
        if let systemPhase { event.setIntegerValueField(CGEventField(rawValue: 132)!, value: systemPhase) }
        let seen = try XCTUnwrap(NSEvent(cgEvent: event))
        XCTAssertEqual(seen.locationInWindow, place)
        switch seen.type {
        case .magnify: magnify(with: seen)
        case .rotate: rotate(with: seen)
        case .smartMagnify: smartMagnify(with: seen)
        default: XCTFail("\(seen.type)")
        }
    }
}

extension TrackpadGesture {
    static func pinch(_ phase: Phase, _ amount: Float = 0) -> Self { .init(kind: .magnify, phase: phase, amount: amount) }
    static func turn(_ phase: Phase, _ amount: Float = 0) -> Self { .init(kind: .rotate, phase: phase, amount: amount) }
}

extension InputEvent {
    var gesture: TrackpadGesture? { if case .gesture(let gesture, _, _) = self { gesture } else { nil } }
}

/// 触控板上的捏合、旋转、双指轻点两下，变成送出去的输入，再过一条不好的线路。
@MainActor final class InputGestureTests: XCTestCase {
    /// 没有应用对象时系统光标是空的，一碰就崩。只创建，不激活。
    override func setUp() async throws { _ = NSApplication.shared }

    // MARK: 画面

    /// 一个窗口，画面四周有黑边。
    @MainActor private final class Desk {
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 400, height: 240), styleMask: [.titled], backing: .buffered, defer: true)
        let view = RemoteScreenView(picture: NSView(), pictureRect: { CGRect(x: 50, y: 20, width: 300, height: 200) }, system: .standIn)
        private(set) var inputs: [InputEvent] = [], moves = 0
        let middle = NSPoint(x: 200, y: 120), border = NSPoint(x: 10, y: 120)

        init() {
            window.isReleasedWhenClosed = false
            window.contentView = view
            view.onInput = { [weak self] in self?.inputs.append($0) }
            view.onPointerMove = { [weak self] _, _ in self?.moves += 1 }
        }
    }

    func testGesturesCarryTheirPlaceAndModifiers() throws {
        let desk = Desk(), view = desk.view
        view.isControlling = true
        try view.perform(.pinch(.began), at: desk.middle)
        try view.perform(.pinch(.changed, 0.25), at: NSPoint(x: 125, y: 170), flags: .maskAlternate)
        try view.perform(.turn(.began, -3), at: desk.middle)
        try view.perform(.turn(.cancelled), at: desk.middle)
        try view.perform(.pinch(.ended), at: desk.middle)
        try view.perform(.smartMagnify, at: desk.middle)
        XCTAssertEqual(desk.inputs.map(\.gesture), [.pinch(.began), .pinch(.changed, 0.25), .turn(.began, -3), .turn(.cancelled), .pinch(.ended), .smartMagnify])
        let details = desk.inputs.compactMap { if case .gesture(_, let at, let flags) = $0 { (at, flags) } else { nil } }
        XCTAssertEqual(details.map(\.0.x), [0.5, 0.25, 0.5, 0.5, 0.5, 0.5])
        XCTAssertEqual(details.map(\.0.y), [0.5, 0.25, 0.5, 0.5, 0.5, 0.5])
        XCTAssertEqual(details.map(\.1), [[], .option, [], [], [], []])
        // 编号要一直往前，那边靠它丢掉比手势更早的移动。
        XCTAssertEqual(details.map(\.0.sequence), Array(details[0].0.sequence..<details[0].0.sequence + 6))
        XCTAssertEqual(desk.moves, 0, "位置就在手势里，不用另外送")
    }

    func testAGestureDoesNotTakeOver() throws {
        let desk = Desk(), view = desk.view
        for step in [.pinch(.began), .pinch(.changed, 0.1), .pinch(.ended), .smartMagnify] as [TrackpadGesture] { try view.perform(step, at: desk.middle) }
        XCTAssertFalse(view.isControlling, "点一下画面才接管")
        XCTAssertTrue(desk.inputs.isEmpty)

        // 捏着的时候停下，后面的几步留在这边。
        view.isControlling = true
        try view.perform(.pinch(.began), at: desk.middle)
        view.isControlling = false
        try view.perform(.pinch(.changed, 0.1), at: desk.middle)
        try view.perform(.pinch(.ended), at: desk.middle)
        XCTAssertEqual(desk.inputs.map(\.gesture), [.pinch(.began), nil])
        XCTAssertEqual(desk.inputs.last, .releaseAll, "没捏完的由那边取消")
    }

    func testAGestureBesideThePictureStaysHere() throws {
        let desk = Desk(), view = desk.view
        view.isControlling = true
        for step in [.pinch(.began), .pinch(.changed, 0.1), .smartMagnify] as [TrackpadGesture] { try view.perform(step, at: desk.border) }
        XCTAssertTrue(desk.inputs.isEmpty)

        // 从画面上开始的，在哪里结束都要送到，不然那边会一直等着。
        try view.perform(.pinch(.began), at: desk.middle)
        try view.perform(.pinch(.ended), at: desk.border)
        XCTAssertEqual(desk.inputs.map(\.gesture), [.pinch(.began), .pinch(.ended)])
        XCTAssertEqual(desk.inputs.compactMap { if case .gesture(_, let at, _) = $0 { at.x } else { nil } }, [0.5, 0.5] as [Float], "停在最后一次在画面里的地方")
    }

    /// 手指放上去还没动，和别的软件合成的没有阶段的，都不知道什么时候算完。
    func testOnlyStepsOfAWholeGestureAreSent() throws {
        let desk = Desk(), view = desk.view, mayBegin: Int64 = 128
        view.isControlling = true
        for phase in [0, mayBegin] {
            try view.perform(.pinch(.changed, 0.1), at: desk.middle, systemPhase: phase)
            try view.perform(.turn(.changed, 5), at: desk.middle, systemPhase: phase)
        }
        XCTAssertTrue(desk.inputs.isEmpty)
    }

    // MARK: 线路

    private let place = PointerPosition(sequence: 1, x: 0.5, y: 0.5)
    private func input(_ gesture: TrackpadGesture) -> InputEvent { .gesture(gesture, at: place, flags: []) }
    private func key(_ code: UInt16, _ isDown: Bool) -> InputEvent { .key(code: code, isDown: isDown, isRepeat: false, flags: []) }

    private func wait(for path: InputPathTests.Path, until done: @escaping ([InputEvent]) -> Bool, file: StaticString = #filePath, line: UInt = #line) -> [InputEvent] {
        let deadline = Date(timeIntervalSinceNow: 10)
        while true {
            let events = path.injector.log.withLock { $0.events }
            if done(events) { return events }
            guard Date() < deadline else { XCTFail("没等到，只有 \(events)", file: file, line: line); return events }
            usleep(2_000)
        }
    }

    /// 线路又慢又丢包，手指一刻不停。并过以后，一共放大了多少不能差，按键也不能等到手指停。
    func testABusyPinchAddsUpAndLetsKeysThroughOnABadLine() throws {
        let path = try InputPathTests.Path(.init(roundTrip: 200, jitter: 20, loss: 0.2), seed: 5), steps = 200
        defer { path.stop() }
        path.sender.send(input(.pinch(.began)))
        for _ in 0..<steps { path.sender.send(input(.pinch(.changed, 1 / 256))) }
        path.sender.send(key(13, true))
        for _ in 0..<steps { path.sender.send(input(.pinch(.changed, 1 / 256))) }
        path.sender.send(input(.pinch(.ended)))
        let events = wait(for: path) { $0.last == self.input(.pinch(.ended)) }, gestures = events.compactMap(\.gesture)
        XCTAssertEqual(gestures.reduce(0) { $0 + $1.amount }, Float(2 * steps) / 256)
        XCTAssertEqual(gestures.first, .pinch(.began))
        XCTAssertTrue(gestures.dropFirst().dropLast().allSatisfy { $0.phase == .changed })
        let press = try XCTUnwrap(events.firstIndex(of: key(13, true)))
        XCTAssertEqual(events[..<press].compactMap(\.gesture).reduce(0) { $0 + $1.amount }, Float(steps) / 256, "按下之前捏的都在它前面")
        XCTAssertLessThan(events.count, 60, "并过")
    }

    func testAnUnfinishedGestureIsCancelledHoweverItStops() throws {
        let path = try InputPathTests.Path(.init()), receiver = path.receiver
        defer { path.stop() }
        func steps(_ expected: [InputEvent], line: UInt = #line) { XCTAssertEqual(wait(for: path, until: { $0.count >= expected.count }, line: line), expected, line: line) }
        var expected = [key(13, true), input(.pinch(.began)), input(.pinch(.changed, 0.5))]
        expected.forEach(path.sender.send)
        steps(expected)

        receiver.cancelGestures()
        receiver.cancelGestures()
        expected += [input(.pinch(.cancelled))]
        steps(expected)

        // 手指还没离开：接着来的是新的一次。按着的键一直没松。
        path.sender.send(input(.pinch(.changed, 0.25)))
        expected += [input(.pinch(.began)), input(.pinch(.changed, 0.25))]
        steps(expected)
        XCTAssertTrue(receiver.releaseAll())
        expected += [input(.pinch(.cancelled)), key(13, false)]
        steps(expected)
        XCTAssertFalse(receiver.releaseAll())

        // 那边关了屏幕，什么都不收。
        path.sender.send(input(.turn(.began)))
        expected += [input(.turn(.began))]
        steps(expected)
        receiver.ignoreEverything(true)
        expected += [input(.turn(.cancelled))]
        steps(expected)
        path.sender.send(input(.turn(.changed, 5)))
        path.sender.send(input(.turn(.ended)))

        path.sender.send(input(.turn(.began)))
        receiver.stop()
        usleep(200_000)
        steps(expected)
    }
}

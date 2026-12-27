import XCTest
@testable import PeaceDeskCore

final class TrackpadGestureTests: XCTestCase {
    private func gesture(_ kind: TrackpadGesture.Kind = .magnify, _ phase: TrackpadGesture.Phase = .changed, _ amount: Float = 0) -> TrackpadGesture {
        TrackpadGesture(kind: kind, phase: phase, amount: amount)
    }

    private func at(_ sequence: UInt32, x: Float = 0.5, display: UInt32 = 0) -> PointerPosition { PointerPosition(sequence: sequence, x: x, y: 0.5, display: display) }

    private func event(_ kind: TrackpadGesture.Kind = .magnify, _ phase: TrackpadGesture.Phase = .changed, _ amount: Float = 0, _ sequence: UInt32 = 1, flags: ModifierFlags = []) -> InputEvent {
        .gesture(gesture(kind, phase, amount), at: at(sequence), flags: flags)
    }

    private func key(_ code: UInt16) -> InputEvent { .key(code: code, isDown: true, isRepeat: false, flags: []) }

    // MARK: 在线路上

    func testGesturesSurviveArbitrarySplits() throws {
        var events: [InputEvent] = [.gesture(.smartMagnify, at: at(9), flags: .command)]
        for display in [0, 7] as [UInt32] {
            for (kind, amount) in [(.magnify, 0.125), (.rotate, -2.5)] as [(TrackpadGesture.Kind, Float)] {
                for phase in [.began, .changed, .ended, .cancelled] as [TrackpadGesture.Phase] {
                    events += [.gesture(gesture(kind, phase, amount), at: at(4, display: display), flags: [.option, .shift]), key(3)]
                }
            }
        }
        let stream = events.flatMap { $0.framed() }
        for size in [1, 3, 7, stream.count] {
            var parser = InputEventParser(), parsed: [InputEvent] = []
            for start in stride(from: 0, to: stream.count, by: size) { parsed += try parser.append(stream[start..<min(stream.count, start + size)]) }
            XCTAssertEqual(parsed, events, "size \(size)")
        }
    }

    /// 两台 Mac 不会同时更新，这几个数定下来就不能再变。
    func testTheBytesStayTheSame() {
        var expected = ByteWriter()
        [7, 2, 2].forEach { expected.put($0 as UInt8) }
        expected.put(Float(-2.5))
        expected.put(UInt32(4))
        expected.put(Float(0.5))
        expected.put(Float(0.5))
        expected.put(ModifierFlags.option.rawValue)
        XCTAssertEqual(Array(event(.rotate, .changed, -2.5, 4, flags: .option).framed().dropFirst()), expected.bytes)
        XCTAssertEqual([TrackpadGesture.Kind.magnify, .rotate, .smartMagnify].map(\.rawValue), [1, 2, 3])
        XCTAssertEqual([TrackpadGesture.Phase.began, .changed, .ended, .cancelled].map(\.rawValue), [1, 2, 4, 8])
    }

    func testUnknownAndTruncatedGesturesAreRefused() {
        let body = Array(event().framed().dropFirst())
        for (index, value) in [(1, 0), (1, 9), (2, 0), (2, 3), (2, 128)] as [(Int, UInt8)] {
            var broken = body
            broken[index] = value
            var parser = InputEventParser()
            XCTAssertThrowsError(try parser.append([UInt8(broken.count)] + broken), "\(index) \(value)")
        }
        for count in 1..<body.count {
            var parser = InputEventParser()
            XCTAssertThrowsError(try parser.append([UInt8(count)] + body.prefix(count)), "只有 \(count) 个字节")
        }
    }

    /// 一个包里带着好几条。手势里的坏数要是让整个包都不算数，同一个包里的按键就跟着收不到，对方还会一直重发。
    func testABadAmountDoesNotTakeTheKeysBesideItDown() throws {
        for bad in [Float.nan, .infinity, -.infinity, .signalingNaN] {
            var body = Array(event(.magnify, .changed, 0.5).framed().dropFirst()), amount = ByteWriter()
            amount.put(bad)
            body.replaceSubrange(3..<7, with: amount.bytes)
            var packet = ByteWriter(), receiver = InputLaneReceiver()
            packet.put(RealtimeKind.input.rawValue)
            packet.put(UInt32(0))
            packet.put(raw: key(1).framed() + [UInt8(body.count)] + body + key(2).framed())
            XCTAssertEqual(try receiver.accept(packet.bytes), [key(1), event(.magnify, .changed, 0), key(2)], "\(bad)")
        }
    }

    func testAmountsStayInRange() {
        XCTAssertEqual([0.02, 100, -100, .nan, .infinity].map { gesture(.magnify, .changed, $0).amount }, [0.02, 9, -0.9, 0, 0], "缩到 -1 以下，画面会翻过来")
        XCTAssertEqual([-3.5, 1e9, -1e9, -.infinity].map { gesture(.rotate, .changed, $0).amount }, [-3.5, 180, -180, 0])
        XCTAssertEqual(TrackpadGesture(kind: .smartMagnify, phase: .ended, amount: 5), .smartMagnify, "一次就完的，没有别的写法")
    }

    // MARK: 被控端照着做

    private func applied(_ held: inout HeldInputs, _ events: InputEvent...) -> [InputEvent] { events.flatMap { held.apply($0) } }

    func testAWholeGestureIsPassedOnUntouched() {
        var held = HeldInputs()
        let events = [event(.magnify, .began, 0.01, 1), event(.rotate, .began, 0, 2), event(.magnify, .changed, 0.02, 3, flags: .command), event(.rotate, .changed, 4, 4), event(.magnify, .ended, 0, 5),
                      event(.rotate, .cancelled, 0, 6), .gesture(.smartMagnify, at: at(7), flags: []), .gesture(.smartMagnify, at: at(8), flags: [])]
        for event in events { XCTAssertEqual(held.apply(event), [event]) }
        XCTAssertEqual(held.position, at(8))
        XCTAssertFalse(held.accept(at(7, x: 0.1)), "比手势更早的移动")
        XCTAssertEqual(held.releaseAll(), [], "都结束了")
    }

    /// 断流时这边先取消过一次，手指还捏着就会从半截接着来。应用只在开始的那一刻认定归谁管，没有开始，后面的全都白费。
    func testAChangeWithoutABeginningGetsOne() {
        var held = HeldInputs()
        XCTAssertEqual(applied(&held, event(.magnify, .changed, 0.1, 5, flags: .option), event(.magnify, .changed, 0.2, 6)),
                       [event(.magnify, .began, 0, 5, flags: .option), event(.magnify, .changed, 0.1, 5, flags: .option), event(.magnify, .changed, 0.2, 6)])
        XCTAssertEqual(applied(&held, event(.rotate, .changed, 3, 7)), [event(.rotate, .began, 0, 7), event(.rotate, .changed, 3, 7)], "捏着的同时又转，各算各的")
    }

    func testWhatHasNoEffectIsDropped() {
        var held = HeldInputs()
        XCTAssertEqual(applied(&held, event(.magnify, .ended), event(.rotate, .cancelled), event(.magnify, .changed, .nan), event(.magnify, .changed, 0)), [], "没开始过，也没有变")
        XCTAssertEqual(applied(&held, event(.magnify, .began), event(.magnify, .changed, .infinity), event(.magnify, .ended, .nan)), [event(.magnify, .began), event(.magnify, .ended)],
                       "数坏了，结束还是要结束")
    }

    func testASecondBeginningCancelsTheUnfinishedOne() {
        var held = HeldInputs()
        _ = held.apply(event(.magnify, .began, 0, 1))
        XCTAssertEqual(held.apply(event(.magnify, .began, 0, 2)), [event(.magnify, .cancelled, 0, 2), event(.magnify, .began, 0, 2)])
        XCTAssertEqual(applied(&held, event(.magnify, .ended, 0, 3), event(.magnify, .ended, 0, 4)), [event(.magnify, .ended, 0, 3)])
    }

    /// 断线、放开控制、切到别的应用，手指都可能还捏着。不替它收尾，那边的应用会一直等下去。
    func testReleasingEverythingCancelsOpenGestures() {
        var held = HeldInputs()
        _ = applied(&held, key(55), event(.magnify, .began, 0, 1), event(.rotate, .changed, 3, 2, flags: .command))
        XCTAssertEqual(held.apply(.releaseAll), [event(.magnify, .cancelled, 0, 2), event(.rotate, .cancelled, 0, 2), .key(code: 55, isDown: false, isRepeat: false, flags: [])])
        XCTAssertEqual(held.releaseAll(), [], "只取消一次")
        XCTAssertEqual(applied(&held, event(.magnify, .ended, 0, 3)), [], "取消过了，手指这时才离开")
    }

    /// 换屏时只取消手势：按着的键还按着。
    func testGesturesCanBeCancelledAlone() {
        var held = HeldInputs()
        _ = applied(&held, key(0), event(.rotate, .began, 0, 2))
        XCTAssertEqual(held.cancelGestures(), [event(.rotate, .cancelled, 0, 2)])
        XCTAssertEqual(held.cancelGestures(), [])
        XCTAssertEqual(held.keys, [0])
    }

    // MARK: 来得比线路快

    /// 两边的事件切成一段一段，每段里同一种手势的变化加起来，只剩下该一样的。
    private struct Outline: Equatable {
        struct Segment: Equatable {
            var amounts: [UInt64: Float] = [:]
            var last: [UInt64: PointerPosition] = [:]
            var ending: InputEvent?
        }

        var segments = [Segment()]

        init(_ events: [InputEvent]) {
            for event in events {
                if case .gesture(let gesture, let position, let flags) = event, gesture.phase == .changed {
                    let key = UInt64(gesture.kind.rawValue) << 32 | UInt64(flags.rawValue)
                    segments[segments.count - 1].amounts[key, default: 0] += gesture.amount
                    segments[segments.count - 1].last[key] = position
                } else {
                    segments[segments.count - 1].ending = event
                    segments.append(Segment())
                }
            }
        }
    }

    /// 捏着、转着、按着键，包丢掉将近一半，确认来得又晚：总共放大多少、转多少一点不差，前后也不乱。
    func testNothingIsLostOrDoubledOnABadLine() throws {
        var merged = 0
        for seed in 0..<40 as Range<UInt64> {
            var random = SeededRandom(seed), sender = InputLaneSender(), receiver = InputLaneReceiver(), sent: [InputEvent] = [], got: [InputEvent] = []
            var now: UInt64 = 0, acks: [(at: UInt64, next: UInt32)] = [], sequence: UInt32 = 0
            // 再糟一点，就会有积压超过一秒的，那要整个换成全部抬起。
            let loss = Double(seed % 4) * 0.15, delay = 20_000 + seed * 5_000
            for step in 0..<2_000 {
                now += 4_000
                if step < 1_200, random.chance(0.6) {
                    sequence += 1
                    // 都是二的幂分之几，加起来没有误差。
                    let event: InputEvent = switch Int.random(in: 0..<20, using: &random) {
                    case 0: key(UInt16(sequence % 200))
                    case 1: event(.magnify, .began, 0, sequence)
                    case 2: event(.magnify, .ended, 0, sequence)
                    case 3: .gesture(.smartMagnify, at: at(sequence), flags: [])
                    case 4..<12: event(.magnify, .changed, 1 / 1_024, sequence, flags: step % 200 < 100 ? [] : .option)
                    default: event(.rotate, .changed, -1 / 64, sequence)
                    }
                    sent.append(event)
                    sender.enqueue(event, at: now)
                }
                for ack in acks where ack.at <= now { sender.acknowledge(next: ack.next) }
                acks.removeAll { $0.at <= now }
                guard let packet = sender.packet(at: now) else { continue }
                XCTAssertLessThanOrEqual(packet.count, 1_100)
                guard !random.chance(loss) else { continue }
                got += try receiver.accept(packet)
                if !random.chance(loss) { acks.append((now + delay, receiver.expected)) }
            }
            XCTAssertFalse(sender.hasPending, "seed \(seed)")
            XCTAssertEqual(Outline(got), Outline(sent), "seed \(seed)")
            merged += sent.count - got.count
        }
        XCTAssertGreaterThan(merged, 0, "确认来得这么晚，总有几步并在一起")
    }

    /// 家里的网络来回几毫秒，一步都不能并，也不能扣：并了就一顿一顿的。
    func testEveryStepIsSentAtOnceWhileTheLineKeepsUp() throws {
        var sender = InputLaneSender(), receiver = InputLaneReceiver(), now: UInt64 = 0
        for step in 1...500 as ClosedRange<UInt32> {
            now += 8_000
            let change = event(step % 2 == 0 ? .magnify : .rotate, .changed, 0.25, step)
            sender.enqueue(change, at: now)
            XCTAssertEqual(try receiver.accept(try XCTUnwrap(sender.packet(at: now))), [change])
            sender.acknowledge(next: receiver.expected)
        }
        XCTAssertFalse(sender.hasPending)
    }

    /// 网络卡住半秒，手指还在捏。恢复后的第一个包就要带上刚按的键，不能让它排在上百步后面等下一趟。
    func testAKeyIsNotHeldUpBehindAPinch() throws {
        var sender = InputLaneSender(), receiver = InputLaneReceiver(), now: UInt64 = 0
        for step in 1...100 as ClosedRange<UInt32> {
            now += 5_000
            sender.enqueue(event(.magnify, .changed, 1 / 1_024, step), at: now)
            _ = sender.packet(at: now)
        }
        sender.enqueue(key(1), at: now)
        sender.enqueue(event(.magnify, .ended, 0, 101), at: now)
        let got = try receiver.accept(try XCTUnwrap(sender.packet(at: now)))
        XCTAssertEqual(got.suffix(2), [key(1), event(.magnify, .ended, 0, 101)])
        XCTAssertLessThan(got.count, 25, "一下子补做上百步，那边的应用也跟不上")
        XCTAssertEqual(Outline(got), Outline((1...100).map { event(.magnify, .changed, 1 / 1_024, $0) } + [key(1), event(.magnify, .ended, 0, 101)]))
    }

    /// 扣着的几步，确认一到就走，不等下一次重发。
    func testHeldStepsLeaveAsSoonAsThereIsRoom() throws {
        var sender = InputLaneSender(), receiver = InputLaneReceiver(), got: [InputEvent] = [], latest: [UInt8]?
        for step in 1...40 as ClosedRange<UInt32> {
            sender.enqueue(event(.rotate, .changed, 1, step), at: 0)
            latest = sender.packet(at: 0) ?? latest
        }
        got += try receiver.accept(try XCTUnwrap(latest))
        XCTAssertNil(sender.packet(at: 4_000), "没有新的可发")
        sender.acknowledge(next: receiver.expected)
        got += try receiver.accept(try XCTUnwrap(sender.packet(at: 4_000)))
        sender.acknowledge(next: receiver.expected)
        XCTAssertFalse(sender.hasPending)
        XCTAssertEqual(Outline(got), Outline((1...40).map { event(.rotate, .changed, 1, $0) }))
    }

    /// 断得久了，扣着的和积压的一起作废，换成全部抬起。
    func testHeldStepsAreDroppedAfterAnOutage() throws {
        var sender = InputLaneSender(), receiver = InputLaneReceiver()
        for step in 0..<150 as Range<UInt32> {
            sender.enqueue(event(.magnify, .changed, 1 / 1_024, step), at: UInt64(step) * 6_000)
            _ = sender.packet(at: UInt64(step) * 6_000)
        }
        XCTAssertEqual(try receiver.accept(try XCTUnwrap(sender.packet(at: 1_100_000))), [.releaseAll])
        sender.enqueue(event(.magnify, .changed, 0.5, 200), at: 1_110_000)
        XCTAssertEqual(try receiver.accept(try XCTUnwrap(sender.packet(at: 1_110_000))), [event(.magnify, .changed, 0.5, 200)])
        sender.acknowledge(next: receiver.expected)
        XCTAssertFalse(sender.hasPending)
    }
}

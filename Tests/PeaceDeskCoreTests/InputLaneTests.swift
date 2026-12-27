import XCTest
@testable import PeaceDeskCore

final class InputLaneTests: XCTestCase {
    private func key(_ code: UInt16) -> InputEvent { .key(code: code, isDown: true, isRepeat: false, flags: []) }

    /// 丢掉一半的包，每个按键仍然只执行一次，而且顺序不变。
    func testHalfThePacketsLostStillDeliversEveryKeyOnceInOrder() throws {
        for seed in 0..<10 as Range<UInt64> {
            var random = SeededRandom(seed), sender = InputLaneSender(), receiver = InputLaneReceiver(), got: [InputEvent] = []
            var now: UInt64 = 0
            for i in 0..<300 {
                now += 5_000
                if i < 200 { sender.enqueue(key(UInt16(i)), at: now) }
                guard let packet = sender.packet(at: now), !random.chance(0.5) else { continue }
                got += try receiver.accept(packet)
                if !random.chance(0.5) { sender.acknowledge(next: receiver.expected) }
            }
            XCTAssertEqual(got, (0..<200).map { key($0) }, "seed \(seed)")
            XCTAssertFalse(sender.hasPending)
        }
    }

    func testDelayedOldPacketIsNotReplayed() throws {
        var sender = InputLaneSender(), receiver = InputLaneReceiver()
        sender.enqueue(key(1), at: 0)
        let old = try XCTUnwrap(sender.packet(at: 0))
        XCTAssertEqual(try receiver.accept(old), [key(1)])
        sender.acknowledge(next: receiver.expected)
        sender.enqueue(key(2), at: 1_000)
        XCTAssertEqual(try receiver.accept(try XCTUnwrap(sender.packet(at: 1_000))), [key(2)])
        XCTAssertEqual(try receiver.accept(old), [])
        XCTAssertEqual(receiver.expected, 2)
    }

    /// 断网几秒后恢复，积压的回车和删除不能突然全部执行。
    func testInputQueuedDuringAnOutageIsDroppedNotReplayed() throws {
        var sender = InputLaneSender(), receiver = InputLaneReceiver()
        for i in 0..<5 as Range<UInt16> { sender.enqueue(key(i), at: UInt64(i) * 100_000) }
        let packet = try XCTUnwrap(sender.packet(at: 1_500_000))
        XCTAssertEqual(try receiver.accept(packet), [.releaseAll])
        sender.enqueue(key(9), at: 1_600_000)
        XCTAssertEqual(try receiver.accept(try XCTUnwrap(sender.packet(at: 1_600_000))), [key(9)])
        sender.acknowledge(next: receiver.expected)
        XCTAssertFalse(sender.hasPending)
    }

    /// 主控端一断线就发「全部抬起」，不管断多久都要送到，而且要排在恢复后的新操作前面，否则会把刚按下的键抬起来。
    func testReleasingEverythingOutlastsAnyOutage() throws {
        var sender = InputLaneSender(), receiver = InputLaneReceiver()
        sender.enqueue(key(1), at: 0)
        XCTAssertEqual(try receiver.accept(try XCTUnwrap(sender.packet(at: 0))), [key(1)])
        sender.acknowledge(next: receiver.expected)
        sender.enqueue(.releaseAll, at: 1_000_000)
        for now in stride(from: 1_000_000, to: 9_500_000, by: 4_000) as StrideTo<UInt64> { _ = sender.packet(at: now) }
        sender.enqueue(key(2), at: 9_500_000)
        let packet = try XCTUnwrap(sender.packet(at: 9_500_000))
        XCTAssertEqual(try receiver.accept(packet), [.releaseAll, key(2)])
        XCTAssertEqual(try receiver.accept(packet), [], "重发的不能再执行一次")
        sender.acknowledge(next: receiver.expected)
        XCTAssertFalse(sender.hasPending)
    }

    func testNothingIsResentBeforeItsTime() {
        var sender = InputLaneSender()
        XCTAssertNil(sender.packet(at: 0))
        sender.enqueue(key(1), at: 0)
        XCTAssertNotNil(sender.packet(at: 0))
        XCTAssertNil(sender.packet(at: 5_000))
        XCTAssertNotNil(sender.packet(at: 15_000))
    }

    /// 窄线路上重发的包自己也要排队。还没轮到它就又被要一次，不能再发一份。
    func testPacketsStillWaitingToBeResentAreNotResentAgain() throws {
        var history = SentFrameHistory()
        let frame = OutgoingFrame.sample(1, bytes: [UInt8](repeating: 7, count: 10_000)), request = ResendRequest(frame: frame.id, shards: [2, 5])
        history.remember(try XCTUnwrap(FramePacketizer.packetize(frame, expectedLoss: 0)), for: frame.id)
        XCTAssertEqual(history.packets(for: request, at: 0, roundTrip: 40_000)?.indices, [2, 5])
        history.postpone([2, 5], of: frame.id, until: 200_000)
        for now in [100_000, 199_000, 229_000] as [UInt64] { XCTAssertNil(history.packets(for: request, at: now, roundTrip: 40_000)) }
        XCTAssertEqual(history.packets(for: request, at: 231_000, roundTrip: 40_000)?.indices, [2, 5])
    }

    func testHistoryResendsOnlyWhatIsMissingAndNotTwice() throws {
        var history = SentFrameHistory(maxFrames: 2)
        let frame = OutgoingFrame.sample(1, bytes: [UInt8](repeating: 7, count: 10_000))
        history.remember(try XCTUnwrap(FramePacketizer.packetize(frame, expectedLoss: 0)), for: frame.id)
        XCTAssertEqual(history.packets(for: ResendRequest(frame: frame.id, shards: [2, 5, 999]), at: 0, roundTrip: 40_000)?.indices, [2, 5])
        XCTAssertNil(history.packets(for: ResendRequest(frame: frame.id, shards: [2]), at: 10_000, roundTrip: 40_000))
        XCTAssertEqual(history.packets(for: ResendRequest(frame: frame.id, shards: []), at: 50_000, roundTrip: 40_000)?.indices.count, 9)
        for id in 2...3 as ClosedRange<UInt32> { history.remember(try XCTUnwrap(FramePacketizer.packetize(.sample(id, bytes: [1]), expectedLoss: 0)), for: FrameID(id)) }
        XCTAssertNil(history.packets(for: ResendRequest(frame: frame.id, shards: []), at: 99_000_000, roundTrip: 0), "太旧的已经不留了")
    }

    func testOnlyPrivateSourcesAreAccepted() {
        let allowed: [[UInt8]] = [[10, 0, 0, 1], [172, 16, 0, 1], [172, 31, 255, 1], [192, 168, 1, 5], [100, 64, 0, 9], [100, 127, 1, 1], [127, 0, 0, 1], [169, 254, 1, 1],
                                  [UInt8](repeating: 0, count: 15) + [1], [0xFE, 0x80] + [UInt8](repeating: 1, count: 14), [0xFD, 0x7A] + [UInt8](repeating: 1, count: 14),
                                  [UInt8](repeating: 0, count: 10) + [0xFF, 0xFF, 192, 168, 0, 1]]
        let refused: [[UInt8]] = [[8, 8, 8, 8], [172, 32, 0, 1], [100, 128, 0, 1], [192, 169, 0, 1], [0x24, 0x08] + [UInt8](repeating: 1, count: 14),
                                  [UInt8](repeating: 0, count: 10) + [0xFF, 0xFF, 1, 1, 1, 1], [], [1, 2, 3]]
        for address in allowed { XCTAssertTrue(PeerAddress.isPrivate(address), "\(address)") }
        for address in refused { XCTAssertFalse(PeerAddress.isPrivate(address), "\(address)") }
    }
}

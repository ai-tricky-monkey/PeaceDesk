import XCTest
@testable import PeaceDeskCore

final class FrameAssemblerTests: XCTestCase {
    func testFramesOfAllSizesSurviveTheTrip() {
        var random = SeededRandom(10), assembler = FrameAssembler()
        // 1 字节、刚好整包、跨多个纠错块的关键帧
        for (index, size) in [1, 100, 1_136, 1_137, 60_000, 128 * 1_136, 128 * 1_136 + 1, 700_000].enumerated() {
            let bytes = random.bytes(size)
            let frame = OutgoingFrame.sample(UInt32(index), bytes: bytes, key: index == 0)
            var events: [FrameAssembler.Event] = []
            for packet in frame.packets() { events += assembler.accept(packet, at: 1_000) }
            XCTAssertEqual(events.frames.map(\.bytes), [bytes], "size \(size)")
            XCTAssertTrue(events.losses.isEmpty)
        }
    }

    /// 丢包、乱序、重复一起来：交出去的每一帧都必须一字不差，且按顺序。
    func testLossReorderAndDuplicatesNeverCorruptFrames() {
        for seed in 0..<20 as Range<UInt64> {
            var random = SeededRandom(100 + seed), assembler = FrameAssembler()
            var sent: [FrameID: [UInt8]] = [:], received: [AssembledFrame] = [], lost = 0
            for i in 0..<60 as Range<UInt32> {
                let bytes = random.bytes(Int.random(in: 1...80_000, using: &random))
                let frame = OutgoingFrame.sample(i, bytes: bytes, recovery: i % 20 == 0, key: i == 0)
                sent[frame.id] = bytes
                var packets = frame.packets(expectedLoss: 0.05)
                if i > 0 { packets = packets.filter { _ in !random.chance(0.05) } }
                packets += packets.filter { _ in random.chance(0.03) }
                packets.shuffle(using: &random)
                let start = UInt64(i) * 16_667
                for (n, packet) in packets.enumerated() {
                    let events = assembler.accept(packet, at: start + UInt64(n) * 20)
                    received += events.frames
                    lost += events.losses.count
                }
                let events = assembler.tick(at: start + 16_000)
                received += events.frames
                lost += events.losses.count
            }
            for frame in received { XCTAssertEqual(frame.bytes, sent[frame.id], "seed \(seed) \(frame.id)") }
            XCTAssertEqual(received.map(\.id.raw), received.map(\.id.raw).sorted(), "seed \(seed)")
            XCTAssertGreaterThan(received.count, 55, "seed \(seed) lost \(lost)")
            XCTAssertGreaterThan(assembler.counters.repairedShards, 0)
        }
    }

    func testMissingFrameIsReportedOnceWhenPatienceRunsOut() {
        var assembler = FrameAssembler(patience: 10_000)
        _ = deliver(0, key: true, to: &assembler, at: 0)
        XCTAssertTrue(deliver(2, to: &assembler, at: 20_000).isEmpty, "先等一等，可能只是乱序")
        XCTAssertTrue(assembler.tick(at: 25_000).isEmpty)
        let events = assembler.tick(at: 30_000)
        XCTAssertEqual(events.losses.map(\.raw), [1])
        XCTAssertEqual(events.frames.map(\.id.raw), [2])
        XCTAssertTrue(assembler.tick(at: 60_000).isEmpty)
        XCTAssertTrue(deliver(1, to: &assembler, at: 61_000).isEmpty, "已经放弃的帧晚到了不能再交出去")
    }

    /// 关键帧丢了只能换来另一个同样大的关键帧，值得多等一次重发。
    func testLargeFrameIsGivenMoreTimeThanASmallOne() {
        for (bytes, expected) in [(3_000, 35_000), (200_000, 50_000)] as [(Int, UInt64)] {
            var assembler = FrameAssembler(patience: .init(roundTrip: 5_000, isLocal: true))
            _ = deliver(0, key: true, to: &assembler, at: 0)
            let packets = OutgoingFrame.sample(1, bytes: [UInt8](repeating: 1, count: bytes)).packets(parityPerBlock: 0)
            _ = assembler.accept(packets[0], at: 1_000)
            XCTAssertTrue(assembler.announce(latest: FrameID(1), epoch: 1, at: 1_000).losses.isEmpty)
            XCTAssertTrue(assembler.tick(at: 1_000 + expected - 1).losses.isEmpty, "\(bytes) 字节")
            XCTAssertEqual(assembler.tick(at: 1_000 + expected).losses, [FrameID(1)], "\(bytes) 字节")
        }
        XCTAssertGreaterThan(FrameAssembler.Patience(roundTrip: 100_000, isLocal: false).frame, 200_000, "外出时要等得到一次重发")
    }

    /// 窄线路上重发一张大画面的缺口要走两百毫秒。包还在陆续到就放弃，等于换一张同样大的从头再发。
    func testFrameIsNotGivenUpWhileItsPacketsKeepArriving() {
        for step in [4_000, 9_000] as [UInt64] {
            var assembler = FrameAssembler(patience: 100_000)
            _ = deliver(0, key: true, to: &assembler, at: 0)
            let packets = OutgoingFrame.sample(1, bytes: [UInt8](repeating: 1, count: 100_000)).packets(parityPerBlock: 0)
            XCTAssertGreaterThan(packets.count, 80)
            _ = assembler.accept(packets[0], at: 0)
            _ = assembler.announce(latest: FrameID(1), epoch: 1, at: 0)
            var events: [FrameAssembler.Event] = []
            for (i, packet) in packets.dropFirst().enumerated() where events.isEmpty { events = assembler.accept(packet, at: UInt64(i + 1) * step) }
            if step == 4_000 {
                XCTAssertEqual(events.frames.map(\.id.raw), [1])
            } else {
                XCTAssertEqual(events.losses, [FrameID(1)], "也不能一直等下去")
            }
        }
    }

    func testReorderedFramesComeOutInOrderWithoutLoss() {
        var assembler = FrameAssembler(patience: 10_000)
        _ = deliver(0, key: true, to: &assembler, at: 0)
        XCTAssertTrue(deliver(2, to: &assembler, at: 1_000).isEmpty)
        let events = deliver(1, to: &assembler, at: 5_000)
        XCTAssertEqual(events.frames.map(\.id.raw), [1, 2])
        XCTAssertTrue(events.losses.isEmpty)
    }

    /// 可恢复帧到了就立刻跳过去，不等断档超时。
    func testCompleteRecoveryPointEndsTheWaitImmediately() {
        var assembler = FrameAssembler(patience: 1_000_000)
        _ = deliver(0, key: true, to: &assembler, at: 0)
        _ = deliver(2, to: &assembler, at: 1_000)
        let events = deliver(4, recovery: true, to: &assembler, at: 2_000)
        XCTAssertEqual(events.losses.map(\.raw), [1])
        XCTAssertEqual(events.frames.map(\.id.raw), [4])
    }

    /// 画面静止时没有后续帧，最后一帧丢了只能靠对方声明「我已经发到第几帧」发现。
    func testLastFrameLossIsFoundThroughAnnouncement() {
        var assembler = FrameAssembler(patience: 10_000)
        _ = deliver(0, key: true, to: &assembler, at: 0)
        XCTAssertTrue(assembler.tick(at: 500_000).isEmpty)
        XCTAssertTrue(assembler.announce(latest: FrameID(1), epoch: 1, at: 500_000).isEmpty)
        XCTAssertEqual(assembler.tick(at: 511_000).losses.map(\.raw), [1])
        XCTAssertTrue(assembler.announce(latest: FrameID(1), epoch: 1, at: 520_000).losses.isEmpty, "同一处断档只报一次")
    }

    /// 冗余补不齐时，只要回来刚好够数的包，画面就不必中断。
    func testLostPacketsAreAskedForOnceAndRepairTheFrame() {
        var random = SeededRandom(13), assembler = FrameAssembler(patience: 35_000)
        _ = deliver(0, key: true, to: &assembler, at: 0)
        let bytes = random.bytes(200_000)
        let packets = OutgoingFrame.sample(1, bytes: bytes).packets(parityPerBlock: 0)
        let dropped: Set = [3, 4, 90]
        for (i, packet) in packets.enumerated() where !dropped.contains(i) { _ = assembler.accept(packet, at: 1_000) }
        XCTAssertTrue(assembler.resendRequests(at: 10_000, roundTrip: 3_000).isEmpty, "对方还没说发完，可能只是还在路上")
        _ = assembler.announce(latest: FrameID(1), epoch: 1, at: 11_000)
        XCTAssertTrue(assembler.resendRequests(at: 11_000, roundTrip: 3_000).isEmpty, "先容忍一下乱序")
        XCTAssertEqual(assembler.resendRequests(at: 13_000, roundTrip: 3_000).map(\.shards).map(Set.init), [[3, 4, 90]])
        XCTAssertTrue(assembler.resendRequests(at: 15_000, roundTrip: 3_000).isEmpty, "一个来回之内不重复要")
        XCTAssertFalse(assembler.resendRequests(at: 21_000, roundTrip: 3_000).isEmpty)
        XCTAssertEqual(dropped.flatMap { assembler.accept(packets[$0], at: 22_000) }.frames.first?.bytes, bytes)
        XCTAssertTrue(assembler.resendRequests(at: 40_000, roundTrip: 3_000).isEmpty)
    }

    func testWhollyLostFrameIsAskedForAsAWhole() {
        var assembler = FrameAssembler()
        _ = deliver(0, key: true, to: &assembler, at: 0)
        _ = deliver(2, to: &assembler, at: 1_000)
        _ = assembler.resendRequests(at: 1_000, roundTrip: 3_000)
        XCTAssertEqual(assembler.resendRequests(at: 4_000, roundTrip: 3_000), [ResendRequest(frame: FrameID(1), shards: [])])
        XCTAssertEqual(deliver(1, to: &assembler, at: 8_000).frames.map(\.id.raw), [1, 2])
    }

    /// 断网一秒会缺几十帧。全部要求重发会占满带宽好几秒，新画面一帧都发不出来。
    func testAfterAnOutageItAsksForAFreshPictureInsteadOfEverythingItMissed() {
        var assembler = FrameAssembler(patience: 130_000)
        _ = deliver(0, key: true, to: &assembler, at: 0)
        let events = deliver(60, to: &assembler, at: 1_000_000)
        XCTAssertEqual(events.losses, [FrameID(1)], "不用再等")
        _ = assembler.resendRequests(at: 1_000_000, roundTrip: 40_000)
        XCTAssertTrue(assembler.resendRequests(at: 1_010_000, roundTrip: 40_000).isEmpty)
        // 后面的帧到齐了、只缺中间几帧时，仍然值得重发
        var brief = FrameAssembler(patience: 130_000)
        _ = deliver(0, key: true, to: &brief, at: 0)
        for id in 4...20 as ClosedRange<UInt32> { XCTAssertTrue(deliver(id, to: &brief, at: 1_000).losses.isEmpty) }
        _ = brief.resendRequests(at: 1_000, roundTrip: 40_000)
        XCTAssertEqual(brief.resendRequests(at: 4_000, roundTrip: 40_000).map(\.frame.raw), [1, 2, 3])
    }

    /// 只要每块缺的那几个，不要多要。
    func testOnlyTheShortfallIsRequested() {
        var random = SeededRandom(14), assembler = FrameAssembler()
        _ = deliver(0, key: true, to: &assembler, at: 0)
        let packets = OutgoingFrame.sample(1, bytes: random.bytes(50_000)).packets(parityPerBlock: 5)
        for packet in packets.dropFirst(8) { _ = assembler.accept(packet, at: 1_000) }
        _ = assembler.announce(latest: FrameID(1), epoch: 1, at: 1_000)
        _ = assembler.resendRequests(at: 1_000, roundTrip: 0)
        XCTAssertEqual(assembler.resendRequests(at: 4_000, roundTrip: 0).first?.shards.count, 8 - 5, "丢 8 个，冗余补 5 个")
    }

    func testStreamStartsOnlyAtARecoveryPoint() {
        var assembler = FrameAssembler()
        XCTAssertTrue(deliver(3, to: &assembler, at: 0).frames.isEmpty)
        XCTAssertEqual(deliver(4, key: true, to: &assembler, at: 1_000).frames.map(\.id.raw), [4])
    }

    func testNewEpochDropsOldStateAndOldPackets() {
        var assembler = FrameAssembler()
        _ = deliver(100, key: true, epoch: 1, to: &assembler, at: 0)
        XCTAssertEqual(deliver(0, key: true, epoch: 2, to: &assembler, at: 1_000).frames.map(\.id.raw), [0])
        XCTAssertTrue(deliver(101, epoch: 1, to: &assembler, at: 2_000).isEmpty)
        XCTAssertEqual(deliver(1, epoch: 2, to: &assembler, at: 3_000).frames.map(\.id.raw), [1])
    }

    func testEpochNumbersWrapAround() {
        var assembler = FrameAssembler()
        XCTAssertEqual(deliver(0, key: true, epoch: 255, to: &assembler, at: 0).frames.count, 1)
        XCTAssertEqual(deliver(1, epoch: 255, to: &assembler, at: 1).frames.count, 1)
        XCTAssertEqual(deliver(0, key: true, epoch: 0, to: &assembler, at: 2).frames.count, 1)
        XCTAssertTrue(deliver(2, epoch: 255, to: &assembler, at: 3).frames.isEmpty)
    }

    /// 换代后的第一个关键帧整个丢掉，后面又没有新画面：必须发现得了，还要能请对方重发，否则画面永远停着。
    func testLostFirstFrameOfANewStreamIsNoticed() {
        var assembler = FrameAssembler(patience: 35_000)
        _ = deliver(0, key: true, epoch: 1, to: &assembler, at: 0)
        guard case .restarted(let epoch)? = assembler.announce(latest: FrameID(0), epoch: 2, at: 1_000).first else { return XCTFail("要先告知换代") }
        XCTAssertEqual(epoch, 2)
        _ = assembler.resendRequests(at: 1_000, roundTrip: 3_000)
        XCTAssertEqual(assembler.resendRequests(at: 4_000, roundTrip: 3_000), [ResendRequest(frame: FrameID(0), shards: [])])
        XCTAssertEqual(assembler.tick(at: 36_000).losses, [FrameID(0)])
        XCTAssertEqual(deliver(1, key: true, epoch: 2, to: &assembler, at: 40_000).frames.map(\.id.raw), [1])
    }

    func testMalformedPacketsAreCountedNotTrusted() {
        var random = SeededRandom(11), assembler = FrameAssembler()
        let good = OutgoingFrame.sample(0, bytes: random.bytes(5_000), key: true).packets()[0]
        _ = assembler.accept(good, at: 0)
        var cases: [[UInt8]] = [[], [2], Array(good.prefix(28)), Array(good.dropLast()), good + [0]]
        for (offset, value) in [(8, 0xFF), (9, 0xFF), (12, 0), (13, 0xFF), (15, 0xFF), (17, 0xFF), (1, 2)] as [(Int, UInt8)] {
            var bad = good
            bad[offset] = value
            cases.append(bad)
        }
        for bad in cases { XCTAssertTrue(assembler.accept(bad, at: 1).isEmpty) }
        XCTAssertEqual(assembler.counters.malformed, cases.count)
        for _ in 0..<20_000 {
            var noise = random.bytes(Int.random(in: 0...1_300, using: &random))
            if !noise.isEmpty { noise[0] = RealtimeKind.video.rawValue }
            _ = assembler.accept(noise, at: 2)
        }
    }

    /// 收包线程和定时器各自先看表、再抢同一把锁，时间会倒退几微秒。那不等于已经等了很久，不能因此马上放弃还重发得回来的帧。
    func testClockReadInTheWrongOrderDoesNotGiveUpAFrame() {
        var assembler = FrameAssembler(patience: 10_000)
        _ = deliver(0, key: true, to: &assembler, at: 0)
        XCTAssertTrue(deliver(2, to: &assembler, at: 20_000).isEmpty)
        XCTAssertTrue(assembler.tick(at: 19_990).isEmpty)
        XCTAssertEqual(assembler.tick(at: 30_000).losses, [FrameID(1)])
    }

    /// 编号正好差半圈时，说它更新、更旧都不成立。从手头这一帧一直数过去找缺的，要数二十亿帧，主控端就卡死了。
    func testFrameNumberHalfwayAroundDoesNotStallTheReceiver() {
        let isOver = expectation(description: "要马上返回")
        Thread.detachNewThread {
            var assembler = FrameAssembler(patience: 10_000)
            _ = assembler.announce(latest: FrameID(1 << 31), epoch: 1, at: 0)
            _ = assembler.resendRequests(at: 5_000, roundTrip: 3_000)
            isOver.fulfill()
        }
        wait(for: [isOver], timeout: 2)
    }

    /// 包通过了认证、格式也对，只是内容离谱：编号、世代、时间都随便跳。
    func testLegalButAbsurdPacketsNeverCrashOrStallTheReceiver() {
        var random = SeededRandom(15), assembler = FrameAssembler(), now: UInt64 = 1_000_000
        let ids: [UInt32] = [0, 1, 2, 5, 63, 64, (1 << 31) - 1, 1 << 31, (1 << 31) + 1, .max - 1, .max]
        for _ in 0..<20_000 {
            now = random.chance(0.1) ? now - .random(in: 0...1_000, using: &random) : now + .random(in: 0...20_000, using: &random)
            let id = random.chance(0.7) ? ids.randomElement(using: &random)! : .random(in: 0 ... .max, using: &random)
            let epoch = random.chance(0.05) ? .random(in: 0 ... .max, using: &random) : assembler.epoch ?? 1
            switch Int.random(in: 0..<4, using: &random) {
            case 0:
                let bytes = [UInt8](repeating: 1, count: [1, 1_136, 5_000, 200_000].randomElement(using: &random)!)
                let packets = OutgoingFrame.sample(id, bytes: bytes, recovery: random.chance(0.3), key: random.chance(0.3), epoch: epoch).packets()
                _ = assembler.accept(packets.randomElement(using: &random)!, at: now)
            case 1: _ = assembler.announce(latest: FrameID(id), epoch: epoch, at: now)
            case 2: _ = assembler.tick(at: now)
            default: XCTAssertLessThanOrEqual(assembler.resendRequests(at: now, roundTrip: .random(in: 0...now, using: &random)).count, 32)
            }
        }
    }

    /// 同一帧的后续包如果和第一包说法不一，不能混进去。
    func testPacketDisagreeingWithItsFrameIsIgnored() {
        var random = SeededRandom(12), assembler = FrameAssembler()
        let bytes = random.bytes(5_000)
        let packets = OutgoingFrame.sample(0, bytes: bytes, key: true).packets()
        _ = assembler.accept(packets[0], at: 0)
        _ = assembler.accept(OutgoingFrame.sample(0, bytes: random.bytes(4_990), key: true).packets()[1], at: 0)
        XCTAssertEqual(assembler.counters.malformed, 1)
        XCTAssertEqual(packets.dropFirst().flatMap { assembler.accept($0, at: 0) }.frames.first?.bytes, bytes)
    }

    private func deliver(_ id: UInt32, recovery: Bool = false, key: Bool = false, epoch: UInt8 = 1,
                         to assembler: inout FrameAssembler, at now: UInt64) -> [FrameAssembler.Event] {
        OutgoingFrame.sample(id, bytes: [UInt8](repeating: UInt8(truncatingIfNeeded: id), count: 3_000), recovery: recovery, key: key, epoch: epoch)
            .packets().flatMap { assembler.accept($0, at: now) }
    }
}

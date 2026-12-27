import XCTest
@testable import PeaceDeskCore

final class RecoveryTests: XCTestCase {
    private func header(_ id: UInt32, recovery: Bool = false, key: Bool = false) -> VideoPacketHeader {
        VideoPacketHeader(epoch: 1, frame: FrameID(id), isRecoveryPoint: recovery || key, isKeyFrame: key, frameBytes: 1,
                          dataShards: 1, parityShards: 0, shard: 0, capturedAt: 0)
    }

    /// 2026-12-25 实测：断档后把解不开的帧喂给解码器，会一直报 -12909，之后刷新参考帧也没用。
    func testNothingUndecodableReachesTheDecoderAfterAGap() {
        var gate = RecoveryGate()
        XCTAssertFalse(gate.admit(header(0)), "还没有关键帧")
        XCTAssertTrue(gate.admit(header(1, key: true)))
        XCTAssertTrue(gate.admit(header(2)))
        gate.frameLost(FrameID(3))
        XCTAssertFalse(gate.admit(header(4)))
        XCTAssertFalse(gate.admit(header(5)))
        XCTAssertEqual(gate.need, .refresh(since: FrameID(3)))
        XCTAssertTrue(gate.admit(header(6, recovery: true)))
        XCTAssertEqual(gate.need, .nothing)
        XCTAssertTrue(gate.admit(header(7)))
    }

    func testDecoderFailureNeedsAKeyFrameNotARefresh() {
        var gate = RecoveryGate()
        _ = gate.admit(header(1, key: true))
        gate.decoderFailed(at: FrameID(2))
        XCTAssertFalse(gate.admit(header(3, recovery: true)))
        XCTAssertEqual(gate.need, .keyFrame(since: FrameID(2)))
        XCTAssertTrue(gate.admit(header(4, key: true)))
    }

    func testSecondGapKeepsTheEarliestPosition() {
        var gate = RecoveryGate()
        _ = gate.admit(header(1, key: true))
        gate.frameLost(FrameID(3))
        gate.frameLost(FrameID(9))
        XCTAssertEqual(gate.need, .refresh(since: FrameID(3)))
    }

    /// 2026-12-25 实测第一版的 bug：收到就确认，编码器引用了对方解不开的帧，刷新也救不回来。
    func testOnlyDecodedFramesBecomeReferences() {
        var ledger = ReferenceLedger()
        ledger.record(token: 100, for: FrameID(0))
        ledger.record(token: 101, for: FrameID(10))
        ledger.record(token: 102, for: FrameID(20))
        var decoded = DecodedFrames(latest: FrameID(0))
        decoded.insert(FrameID(20))
        XCTAssertEqual(ledger.confirm(decoded), [100, 102], "第 10 帧没解开，不能当参考")
        XCTAssertEqual(ledger.confirm(decoded), [], "同一个令牌只确认一次")
    }

    func testDecodedFramesBitmap() {
        var decoded = DecodedFrames(latest: FrameID(.max))
        decoded.insert(FrameID(1))
        XCTAssertTrue(decoded.contains(FrameID(.max)))
        XCTAssertFalse(decoded.contains(FrameID(0)))
        XCTAssertTrue(decoded.contains(FrameID(1)))
        XCTAssertFalse(decoded.contains(FrameID(2)))
        decoded.insert(FrameID(0))
        XCTAssertTrue(decoded.contains(FrameID(0)))
        decoded.insert(FrameID(65))
        XCTAssertTrue(decoded.contains(FrameID(1)), "正好 64 帧之前")
        XCTAssertFalse(decoded.contains(FrameID(0)))
        decoded.insert(FrameID(500))
        XCTAssertEqual(decoded.earlier, 0)
    }

    func testRepeatedRequestsProduceOneRecoveryFrameUntilItIsKnownToBeLost() {
        var planner = RecoveryPlanner()
        let need = RecoveryNeed.refresh(since: FrameID(10))
        XCTAssertEqual(planner.plan(for: need, at: 1_000_000, roundTrip: 40_000), .refreshReference)
        planner.sending(recoveryPoint: FrameID(15))
        planner.sent(recoveryPoint: FrameID(15), at: 1_000_000)
        planner.answered(pingSentAt: 999_000, at: 1_020_000)
        XCTAssertEqual(planner.plan(for: need, at: 1_090_000, roundTrip: 40_000), .nothing, "回的是更早的探测包，说明不了什么")
        planner.answered(pingSentAt: 1_000_000, at: 1_040_000)
        for t in stride(from: 1_040_000 as UInt64, to: 1_110_000, by: 10_000) {
            XCTAssertEqual(planner.plan(for: need, at: t, roundTrip: 40_000), .nothing, "可能正在重发其中几个包")
        }
        XCTAssertEqual(planner.plan(for: need, at: 1_110_000, roundTrip: 40_000), .refreshReference, "补发的也丢了")
    }

    /// 窄线路上一张关键帧要走半秒多。对方在等它的时候会一直说「要关键帧」，不能又补一张。
    func testRecoveryFrameStillOnItsWayIsNotSentAgain() {
        var planner = RecoveryPlanner()
        let need = RecoveryNeed.keyFrame(since: FrameID(0))
        planner.sending(recoveryPoint: FrameID(0))
        XCTAssertEqual(planner.plan(for: need, at: 900_000, roundTrip: 40_000), .nothing, "还没发完")
        planner.sent(recoveryPoint: FrameID(0), at: 1_000_000)
        XCTAssertEqual(planner.plan(for: need, at: 1_900_000, roundTrip: 40_000), .nothing, "还堵在路上")
        XCTAssertEqual(planner.plan(for: need, at: 2_000_000, roundTrip: 40_000), .keyFrame, "一直没有回音就是断过网")
    }

    /// 大帧缺的包要补好几轮，每一轮都说明对方没放弃它。别的帧的重发不算。
    func testRecoveryFrameBeingCompletedIsNotSentAgain() {
        var planner = RecoveryPlanner()
        let need = RecoveryNeed.keyFrame(since: FrameID(10))
        planner.sending(recoveryPoint: FrameID(15))
        planner.sent(recoveryPoint: FrameID(15), at: 1_000_000)
        planner.answered(pingSentAt: 1_000_000, at: 1_004_000)
        for now in stride(from: 1_010_000 as UInt64, through: 1_100_000, by: 10_000) {
            planner.resending(recoveryPoint: FrameID(15), at: now)
            XCTAssertEqual(planner.plan(for: need, at: now + 9_000, roundTrip: 4_000), .nothing)
        }
        planner.resending(recoveryPoint: FrameID(16), at: 1_130_000)
        XCTAssertEqual(planner.plan(for: need, at: 1_134_000, roundTrip: 4_000), .keyFrame, "不再要它缺的包，就是放弃了")
    }

    func testNewGapAfterTheRecoveryFrameIsHandledAtOnce() {
        var planner = RecoveryPlanner()
        _ = planner.plan(for: .refresh(since: FrameID(10)), at: 0, roundTrip: 40_000)
        planner.sending(recoveryPoint: FrameID(15))
        XCTAssertEqual(planner.plan(for: .refresh(since: FrameID(16)), at: 5_000, roundTrip: 40_000), .refreshReference)
    }

    func testRepeatedRefreshFailureEscalatesToKeyFrame() {
        var planner = RecoveryPlanner(), now: UInt64 = 0
        let need = RecoveryNeed.refresh(since: FrameID(10))
        var actions: [RecoveryPlanner.Action] = []
        for i in 0..<4 as Range<UInt32> {
            actions.append(planner.plan(for: need, at: now, roundTrip: 10_000))
            planner.sending(recoveryPoint: FrameID(20 + i))
            planner.sent(recoveryPoint: FrameID(20 + i), at: now)
            planner.answered(pingSentAt: now, at: now + 10_000)
            now += 100_000
        }
        XCTAssertEqual(actions, [.refreshReference, .refreshReference, .refreshReference, .keyFrame])
        XCTAssertEqual(planner.plan(for: .nothing, at: now, roundTrip: 10_000), .nothing)
        XCTAssertEqual(planner.plan(for: .refresh(since: FrameID(40)), at: now + 1, roundTrip: 10_000), .refreshReference)
    }
}

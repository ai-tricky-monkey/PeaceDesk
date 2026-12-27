import XCTest
@testable import PeaceDeskCore

/// 固定种子的随机数，失败时能重现。
struct SeededRandom: RandomNumberGenerator {
    private var state: UInt64
    init(_ seed: UInt64) { state = seed &+ 0x9E37_79B9_7F4A_7C15 }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func bytes(_ count: Int) -> [UInt8] { (0..<count).map { _ in UInt8.random(in: 0...255, using: &self) } }
    mutating func chance(_ probability: Double) -> Bool { Double.random(in: 0..<1, using: &self) < probability }
}

extension OutgoingFrame {
    static func sample(_ id: UInt32, bytes: [UInt8], recovery: Bool = false, key: Bool = false, epoch: UInt8 = 1) -> OutgoingFrame {
        OutgoingFrame(epoch: epoch, id: FrameID(id), isRecoveryPoint: recovery || key, isKeyFrame: key, capturedAt: UInt64(id) * 16_667, bytes: bytes)
    }

    func packets(parityPerBlock: Int = 2) -> [[UInt8]] { packets(ShardLayout(frameBytes: bytes.count, parityPerBlock: parityPerBlock)) }
    func packets(expectedLoss: Double) -> [[UInt8]] { packets(ShardLayout(frameBytes: bytes.count, expectedLoss: expectedLoss)) }

    private func packets(_ layout: ShardLayout?) -> [[UInt8]] {
        guard let layout else { return [] }
        let burst = FramePacketizer.packetize(self, layout: layout)
        return (0..<burst.count).map { burst.withPacket($0) { Array($0) } }
    }
}

extension FrameAssembler {
    init(patience: UInt64) { self.init(patience: Patience(frame: patience, largeFrame: patience)) }
    mutating func accept(_ packet: [UInt8], at now: UInt64) -> [Event] { packet.withUnsafeBytes { accept($0, at: now) } }
}

extension [FrameAssembler.Event] {
    var frames: [AssembledFrame] { compactMap { if case .frame(let frame) = $0 { frame } else { nil } } }
    var losses: [FrameID] { compactMap { if case .lost(let frame) = $0 { frame } else { nil } } }
}

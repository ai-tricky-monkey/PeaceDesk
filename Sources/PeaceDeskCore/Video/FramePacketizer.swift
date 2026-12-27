/// 编码后的一帧，准备上网。
public struct OutgoingFrame: Sendable {
    public var epoch: UInt8
    public var id: FrameID
    public var isRecoveryPoint: Bool
    public var isKeyFrame: Bool
    public var capturedAt: UInt64
    public var bytes: [UInt8]

    public init(epoch: UInt8, id: FrameID, isRecoveryPoint: Bool, isKeyFrame: Bool, capturedAt: UInt64, bytes: [UInt8]) {
        self.epoch = epoch
        self.id = id
        self.isRecoveryPoint = isRecoveryPoint
        self.isKeyFrame = isKeyFrame
        self.capturedAt = capturedAt
        self.bytes = bytes
    }
}

/// 一帧切出来的所有包，连续存放，逐个取出发送。
public struct PacketBurst: Sendable {
    public let count: Int
    public let packetSize: Int
    private let storage: [UInt8]

    init(count: Int, packetSize: Int, storage: [UInt8]) {
        self.count = count
        self.packetSize = packetSize
        self.storage = storage
    }

    public func withPacket<R>(_ index: Int, _ body: (UnsafeRawBufferPointer) throws -> R) rethrows -> R {
        try storage.withUnsafeBytes { try body(UnsafeRawBufferPointer(rebasing: $0[index * packetSize..<(index + 1) * packetSize])) }
    }
}

public enum FramePacketizer {
    /// 切包并算冗余。空帧或超大帧返回 nil。
    public static func packetize(_ frame: OutgoingFrame, expectedLoss: Double) -> PacketBurst? {
        ShardLayout(frameBytes: frame.bytes.count, expectedLoss: expectedLoss).map { packetize(frame, layout: $0) }
    }

    static func packetize(_ frame: OutgoingFrame, layout: ShardLayout) -> PacketBurst {
        let head = VideoPacketHeader.size, packet = head + layout.shardSize
        var header = VideoPacketHeader(
            epoch: frame.epoch, frame: frame.id, isRecoveryPoint: frame.isRecoveryPoint, isKeyFrame: frame.isKeyFrame,
            frameBytes: UInt32(layout.frameBytes), dataShards: UInt16(layout.dataShards), parityShards: UInt16(layout.parityShards),
            shard: 0, capturedAt: frame.capturedAt)
        let storage = [UInt8](unsafeUninitializedCapacity: layout.totalShards * packet) { buffer, initialized in
            let base = UnsafeMutableRawPointer(buffer.baseAddress!)
            base.initializeMemory(as: UInt8.self, repeating: 0, count: layout.totalShards * packet)
            for shard in 0..<layout.totalShards {
                header.shard = UInt16(shard)
                header.write(to: base + shard * packet)
            }
            frame.bytes.withUnsafeBytes { source in
                for shard in 0..<layout.dataShards {
                    let from = shard * layout.shardSize
                    let count = min(layout.shardSize, layout.frameBytes - from)
                    if count > 0 { (base + shard * packet + head).copyMemory(from: source.baseAddress! + from, byteCount: count) }
                }
            }
            for block in 0..<layout.blocks {
                let columns = layout.dataShards(inBlock: block)
                for (row, parity) in layout.parityShards(inBlock: block).enumerated() {
                    ErasureCode.makeParity(
                        index: row, dataCount: columns.count, shardSize: layout.shardSize,
                        data: { UnsafeRawPointer(base + columns[$0] * packet + head) },
                        output: base + (layout.dataShards + parity) * packet + head)
                }
            }
            initialized = layout.totalShards * packet
        }
        return PacketBurst(count: layout.totalShards, packetSize: packet, storage: storage)
    }
}

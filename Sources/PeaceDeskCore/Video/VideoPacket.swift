/// 实时通道里一个包的类型，永远是明文的第一个字节。
public enum RealtimeKind: UInt8, Sendable {
    case hello = 1, video, audio, pointer, feedback, ping, pong, resend, input, inputAck
}

/// 视频包头，28 字节，后面跟一个分片。
public struct VideoPacketHeader: Equatable, Sendable {
    public static let size = 28
    /// 加上包头和 28 字节加密开销，整个 UDP 载荷是 1192 字节：能过 MTU 1280 的隧道，也不超过 QUIC 要求各条路径都能通过的 1200。
    public static let maxShardSize = 1_136

    /// 编码器每重建一次加一（改分辨率、换模式），接收端据此丢掉旧状态。
    public var epoch: UInt8
    public var frame: FrameID
    /// 不依赖任何可能丢失的帧：关键帧，或只参考了对方已确认解码的帧。
    public var isRecoveryPoint: Bool
    public var isKeyFrame: Bool
    public var frameBytes: UInt32
    public var dataShards: UInt16
    public var parityShards: UInt16
    public var shard: UInt16
    /// 被控端时钟，微秒。
    public var capturedAt: UInt64

    public init(epoch: UInt8, frame: FrameID, isRecoveryPoint: Bool, isKeyFrame: Bool, frameBytes: UInt32,
                dataShards: UInt16, parityShards: UInt16, shard: UInt16, capturedAt: UInt64) {
        self.epoch = epoch
        self.frame = frame
        self.isRecoveryPoint = isRecoveryPoint
        self.isKeyFrame = isKeyFrame
        self.frameBytes = frameBytes
        self.dataShards = dataShards
        self.parityShards = parityShards
        self.shard = shard
        self.capturedAt = capturedAt
    }

    public var layout: ShardLayout? {
        ShardLayout(frameBytes: Int(frameBytes), dataShards: Int(dataShards), parityShards: Int(parityShards))
    }

    func write(to pointer: UnsafeMutableRawPointer) {
        pointer.storeBytes(of: RealtimeKind.video.rawValue, toByteOffset: 0, as: UInt8.self)
        pointer.storeBytes(of: (isRecoveryPoint ? 1 : 0) | (isKeyFrame ? 2 : 0), toByteOffset: 1, as: UInt8.self)
        pointer.storeBytes(of: epoch, toByteOffset: 2, as: UInt8.self)
        pointer.storeBytes(of: 0, toByteOffset: 3, as: UInt8.self)
        pointer.storeBytes(of: frame.raw.littleEndian, toByteOffset: 4, as: UInt32.self)
        pointer.storeBytes(of: frameBytes.littleEndian, toByteOffset: 8, as: UInt32.self)
        pointer.storeBytes(of: dataShards.littleEndian, toByteOffset: 12, as: UInt16.self)
        pointer.storeBytes(of: parityShards.littleEndian, toByteOffset: 14, as: UInt16.self)
        pointer.storeBytes(of: shard.littleEndian, toByteOffset: 16, as: UInt16.self)
        pointer.storeBytes(of: 0, toByteOffset: 18, as: UInt16.self)
        pointer.storeBytes(of: capturedAt.littleEndian, toByteOffset: 20, as: UInt64.self)
    }

    /// 网络输入。字段互相矛盾就返回 nil。
    public init?(_ bytes: UnsafeRawBufferPointer) {
        guard bytes.count > Self.size, bytes[0] == RealtimeKind.video.rawValue else { return nil }
        let flags = bytes[1]
        isRecoveryPoint = flags & 1 != 0
        isKeyFrame = flags & 2 != 0
        epoch = bytes[2]
        frame = FrameID(UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: 4, as: UInt32.self)))
        frameBytes = UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: 8, as: UInt32.self))
        dataShards = UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: 12, as: UInt16.self))
        parityShards = UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: 14, as: UInt16.self))
        shard = UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: 16, as: UInt16.self))
        capturedAt = UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: 20, as: UInt64.self))
        guard let layout, bytes.count == Self.size + layout.shardSize, Int(shard) < layout.totalShards else { return nil }
        if isKeyFrame && !isRecoveryPoint { return nil }
    }
}

/// 一帧怎么切：数据分片、冗余分片、分成几个纠错块。收发两端用同样的公式各自算出。
public struct ShardLayout: Equatable, Sendable {
    public static let maxFrameBytes = 8 << 20

    public let frameBytes: Int
    public let dataShards: Int
    public let parityShards: Int
    public let shardSize: Int
    public let blocks: Int

    public var totalShards: Int { dataShards + parityShards }

    public init?(frameBytes: Int, dataShards: Int, parityShards: Int) {
        guard frameBytes > 0, frameBytes <= Self.maxFrameBytes, dataShards > 0,
              dataShards == (frameBytes + VideoPacketHeader.maxShardSize - 1) / VideoPacketHeader.maxShardSize else { return nil }
        let blocks = (dataShards + ErasureCode.maxDataShards - 1) / ErasureCode.maxDataShards
        guard parityShards >= 0, parityShards % blocks == 0, parityShards / blocks <= ErasureCode.maxParityShards else { return nil }
        self.frameBytes = frameBytes
        self.dataShards = dataShards
        self.parityShards = parityShards
        self.blocks = blocks
        shardSize = ((frameBytes + dataShards - 1) / dataShards + 15) & ~15
    }

    /// - Parameter expectedLoss: 预计的丢包比例。0 表示不带冗余，丢了就重发。
    public init?(frameBytes: Int, expectedLoss: Double) {
        guard let (data, blocks) = Self.split(frameBytes) else { return nil }
        let parity = ErasureCode.parityShards(forData: (data + blocks - 1) / blocks, loss: expectedLoss, risk: 0.001 / Double(blocks))
        self.init(frameBytes: frameBytes, dataShards: data, parityShards: parity * blocks)
    }

    init?(frameBytes: Int, parityPerBlock: Int) {
        guard let (data, blocks) = Self.split(frameBytes) else { return nil }
        self.init(frameBytes: frameBytes, dataShards: data, parityShards: parityPerBlock * blocks)
    }

    private static func split(_ frameBytes: Int) -> (data: Int, blocks: Int)? {
        guard frameBytes > 0, frameBytes <= maxFrameBytes else { return nil }
        let data = (frameBytes + VideoPacketHeader.maxShardSize - 1) / VideoPacketHeader.maxShardSize
        return (data, (data + ErasureCode.maxDataShards - 1) / ErasureCode.maxDataShards)
    }

    /// 相邻的包分到不同的块，一小段连续丢包就不会集中打在同一块上。
    func dataShards(inBlock block: Int) -> [Int] { Array(stride(from: block, to: dataShards, by: blocks)) }
    func parityShards(inBlock block: Int) -> [Int] { Array(stride(from: block, to: parityShards, by: blocks)) }
}

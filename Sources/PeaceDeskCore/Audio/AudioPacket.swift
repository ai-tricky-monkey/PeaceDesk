/// 实时通道里的一个声音包：最新一帧，加上前两帧的原样副本。
///
/// 等声音丢了再要求重发，往往已经过了该放的时候，所以每帧干脆发三遍，连丢两个包也补得回来。
public struct AudioPacket: Equatable, Sendable {
    /// 48 kHz 下 10 ms 的采样点数。
    public static let samplesPerFrame = 480
    public static let maxFrames = 3
    /// 和画面包一样大，加上加密开销后能通过 MTU 1280 的隧道。
    public static let maxSize = VideoPacketHeader.size + VideoPacketHeader.maxShardSize
    /// 单独一帧最多这么长，编码端必须保证。
    public static let maxFrameSize = maxSize - headerSize - 2
    private static let headerSize = 14

    /// 最新一帧的编号，每 10 ms 加一，会回绕。
    public var sequence: UInt32
    /// 最新一帧的采集时刻，被控端时钟，微秒。
    public var capturedAt: UInt64
    /// 新的在前。空数组表示那一帧是静音。
    public var frames: [[UInt8]]

    public init(sequence: UInt32, capturedAt: UInt64, frames: [[UInt8]]) {
        self.sequence = sequence
        self.capturedAt = capturedAt
        self.frames = frames
    }

    /// 旧帧只是备份，放不下就少带几帧。
    public func encoded() -> [UInt8] {
        var room = Self.maxSize - Self.headerSize
        let kept = frames.prefix(Self.maxFrames).prefix {
            room -= $0.count + 2
            return room >= 0
        }
        var writer = ByteWriter(capacity: Self.maxSize)
        writer.put(RealtimeKind.audio.rawValue)
        writer.put(UInt8(kept.count))
        writer.put(sequence)
        writer.put(capturedAt)
        for frame in kept {
            writer.put(UInt16(frame.count))
            writer.put(raw: frame)
        }
        return writer.bytes
    }

    /// 网络输入，格式不对就抛错。
    public init(_ bytes: some Collection<UInt8>) throws {
        guard bytes.count <= Self.maxSize else { throw WireError.tooLarge }
        var reader = ByteReader(bytes)
        guard try reader.get(UInt8.self) == RealtimeKind.audio.rawValue else { throw WireError.malformed("audio") }
        let count: UInt8 = try reader.get()
        guard (1...Self.maxFrames).contains(Int(count)) else { throw WireError.malformed("audio frames") }
        sequence = try reader.get()
        capturedAt = try reader.get()
        frames = try (0..<count).map { _ in try reader.getRaw(Int(try reader.get(UInt16.self))) }
        guard reader.remaining == 0 else { throw WireError.malformed("audio length") }
    }
}

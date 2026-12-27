/// 被控端留着最近发过的帧，供对方要求重发。
public struct SentFrameHistory: Sendable {
    private struct Sent: Sendable {
        var burst: PacketBurst
        var resentAt: [UInt16: UInt64] = [:]
    }

    private var frames: [FrameID: Sent] = [:]
    private var order: [FrameID] = []
    private var bytes = 0
    private let maxFrames: Int
    private let maxBytes: Int

    public init(maxFrames: Int = 64, maxBytes: Int = 24 << 20) {
        self.maxFrames = maxFrames
        self.maxBytes = maxBytes
    }

    public mutating func remember(_ burst: PacketBurst, for frame: FrameID) {
        frames[frame] = Sent(burst: burst)
        order.append(frame)
        bytes += burst.count * burst.packetSize
        while order.count > maxFrames || (bytes > maxBytes && order.count > 1) {
            guard let old = frames.removeValue(forKey: order.removeFirst()) else { continue }
            bytes -= old.burst.count * old.burst.packetSize
        }
    }

    /// 返回要重发的包。同一个包在一个来回之内只重发一次。
    public mutating func packets(for request: ResendRequest, at now: UInt64, roundTrip: UInt64) -> (burst: PacketBurst, indices: [Int])? {
        guard var sent = frames[request.frame] else { return nil }
        let wanted = request.shards.isEmpty ? (0..<sent.burst.count).map { UInt16($0) } : request.shards
        var indices: [Int] = []
        for shard in wanted where Int(shard) < sent.burst.count {
            if let last = sent.resentAt[shard], now < last + roundTrip * 3 / 4 { continue }
            sent.resentAt[shard] = now
            indices.append(Int(shard))
        }
        frames[request.frame] = sent
        return indices.isEmpty ? nil : (sent.burst, indices)
    }

    /// 这些重发的包前面还排着别的，到 `time` 才发得完。
    public mutating func postpone(_ indices: [Int], of frame: FrameID, until time: UInt64) {
        for index in indices { frames[frame]?.resentAt[UInt16(index)] = time }
    }

    public mutating func removeAll() {
        frames.removeAll()
        order.removeAll()
        bytes = 0
    }
}

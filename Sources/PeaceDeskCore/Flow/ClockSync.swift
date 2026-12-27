/// 估算对方时钟和往返延迟。取最近一段时间里往返最短的那次，排队造成的误差最小。
public struct ClockSync: Sendable {
    private var samples: [(at: UInt64, roundTrip: UInt64, offset: Int64)] = []

    public init() {}

    /// - Parameters:
    ///   - sent: 本机发出的时刻
    ///   - remoteReceived: 对方收到的时刻（对方时钟）
    ///   - remoteSent: 对方回复的时刻（对方时钟）
    ///   - received: 本机收到回复的时刻
    public mutating func record(sent: UInt64, remoteReceived: UInt64, remoteSent: UInt64, received: UInt64) {
        guard received >= sent, remoteSent >= remoteReceived else { return }
        let total = received - sent, held = remoteSent - remoteReceived
        guard total >= held else { return }
        let offset = (Int64(bitPattern: remoteReceived &- sent) &+ Int64(bitPattern: remoteSent &- received)) / 2
        samples.append((received, total - held, offset))
        samples.removeAll { $0.at + 30_000_000 < received }
    }

    /// 最近的往返延迟，微秒。
    public var roundTrip: UInt64? { samples.suffix(5).map(\.roundTrip).min() }

    /// 对方时钟减本机时钟。
    public var offset: Int64? { samples.min { $0.roundTrip < $1.roundTrip }?.offset }

    public func local(fromRemote time: UInt64) -> UInt64? {
        offset.map { UInt64(bitPattern: Int64(bitPattern: time) &- $0) }
    }
}

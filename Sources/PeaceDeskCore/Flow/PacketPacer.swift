/// 匀速发送。关键帧有几百个包，一口气发出去会塞满路由器缓冲而丢掉大半，链路本身并不需要有损。
public struct PacketPacer: Sendable {
    public var bitsPerSecond: Double
    public var burstBytes: Double
    private var credit: Double
    private var last: UInt64?

    public init(bitsPerSecond: Double, burstBytes: Double) {
        self.bitsPerSecond = bitsPerSecond
        self.burstBytes = burstBytes
        credit = burstBytes
    }

    /// 现在能发就扣掉额度并返回 nil，否则返回还要等多少微秒。
    public mutating func take(_ bytes: Int, at now: UInt64) -> UInt64? {
        if let last, now > last { credit = min(burstBytes, credit + Double(now - last) * bitsPerSecond / 8_000_000) }
        last = max(last ?? now, now)
        // 允许透支一个包，否则比额度还大的包永远发不出去。
        guard credit <= 0 else {
            credit -= Double(bytes)
            return nil
        }
        return UInt64((1 - credit) * 8_000_000 / bitsPerSecond) + 1
    }
}

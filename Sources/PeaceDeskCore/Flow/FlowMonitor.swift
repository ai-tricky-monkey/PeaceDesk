/// 主控端每隔一小段时间回报的网络状况。
public struct FlowReport: Equatable, Sendable {
    public var received: UInt32
    public var lost: UInt32
    /// 相对最近最低延迟多出来的部分，也就是在路上排队的时间，微秒。
    public var queueDelay: UInt32
    public var deliveredBitsPerSecond: UInt32

    public init(received: UInt32, lost: UInt32, queueDelay: UInt32, deliveredBitsPerSecond: UInt32) {
        self.received = received
        self.lost = lost
        self.queueDelay = queueDelay
        self.deliveredBitsPerSecond = deliveredBitsPerSecond
    }

    public var lossRatio: Double {
        let total = Double(received) + Double(lost)
        return total == 0 ? 0 : Double(lost) / total
    }
}

/// 接收端统计丢包和排队延迟。两台 Mac 的时钟不用对齐：只看同一方向延迟的变化。
public struct FlowMonitor: Sendable {
    private var highest: UInt64?
    private var highestAtLastReport: UInt64?
    private var received: UInt32 = 0
    private var bytes = 0
    private var delay: Int32?
    private var recentDelays: [Int32] = []
    private var lastReport: UInt64?
    private var previousSpan: (bytes: Int, elapsed: UInt64) = (0, 0)
    /// 每秒一个最低值，保留最近 10 秒。时钟漂移和换路由都会在这个窗口里被忘掉。
    private var floors: [(second: UInt64, value: Int32)] = []

    /// 看最近几次回报里的最小延迟，每次约 50 ms。
    private static let delayWindow = 4
    private static let shortestSpan: UInt64 = 30_000

    public init() {}

    /// - Parameters:
    ///   - counter: 发送端给每个包的递增编号。
    ///   - sentAt: 发送端时钟的低 32 位，微秒。
    public mutating func received(counter: UInt64, sentAt: UInt32, bytes count: Int, at now: UInt64) {
        received += 1
        bytes += count
        if highest.map({ counter > $0 }) ?? true { highest = counter }
        if highestAtLastReport == nil { highestAtLastReport = counter &- 1 }
        let delay = Int32(bitPattern: UInt32(truncatingIfNeeded: now) &- sentAt)
        self.delay = self.delay.map { delay &- $0 < 0 ? delay : $0 } ?? delay
        let second = now / 1_000_000
        if let last = floors.last, last.second == second {
            if delay &- last.value < 0 { floors[floors.count - 1].value = delay }
        } else {
            floors.append((second, delay))
            floors.removeAll { $0.second + 10 <= second }
        }
    }

    public mutating func report(at now: UInt64) -> FlowReport {
        let expected = (highest ?? 0) &- (highestAtLastReport ?? highest ?? 0)
        let lost = expected > UInt64(received) ? UInt32(truncatingIfNeeded: expected - UInt64(received)) : 0
        if let delay {
            recentDelays.append(delay)
            if recentDelays.count > Self.delayWindow { recentDelays.removeFirst() }
        }
        var queue: UInt32 = 0
        if let reference = floors.first?.value, let recent = recentDelays.first {
            let floor = floors.reduce(reference) { $1.value &- $0 < 0 ? $1.value : $0 }
            // 取最小值而不是中位数：Wi-Fi 每隔半秒会离开信道近 0.1 秒，只拖慢一部分包；真正的排队会拖慢每一个包。
            queue = UInt32(max(0, recentDelays.reduce(recent) { $1 &- $0 < 0 ? $1 : $0 } &- floor))
        }
        // 几个线程各自先看表、再抢锁，时间可能倒退几微秒。
        var span = (bytes: bytes, elapsed: lastReport.map { now > $0 ? now - $0 : 0 } ?? 0)
        let current = span
        // 出事时会临时插一份回报。隔得太近，差几个包速度就差出好几成，连上一段一起算。
        if span.elapsed < Self.shortestSpan { span = (span.bytes + previousSpan.bytes, span.elapsed + previousSpan.elapsed) }
        previousSpan = current
        let rate = span.elapsed == 0 ? 0 : UInt32(clamping: Int(Double(span.bytes) * 8_000_000 / Double(span.elapsed)))
        let report = FlowReport(received: received, lost: lost, queueDelay: queue, deliveredBitsPerSecond: rate)
        lastReport = now
        highestAtLastReport = highest
        received = 0
        bytes = 0
        delay = nil
        return report
    }
}

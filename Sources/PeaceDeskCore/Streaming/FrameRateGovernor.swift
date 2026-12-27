/// 编码器跟不上高刷新率时退回 60 帧，过一阵再试。退不下来就会每隔几帧丢一帧，比稳定的 60 帧更难受。
public struct FrameRateGovernor: Sendable {
    private static let fallback = 60
    private static let window: UInt64 = 1_000_000

    public let target: Int
    public private(set) var framesPerSecond: Int

    private var windowStart: UInt64?
    private var captured = 0
    private var encoded = 0
    private var badWindows = 0
    private var retryAt: UInt64 = 0
    private var hold: UInt64 = 60_000_000

    public init(target: Int) {
        self.target = target
        framesPerSecond = target
    }

    /// 该编的帧来了。
    public mutating func frameDue(at now: UInt64) {
        captured += 1
        closeWindow(at: now)
    }

    public mutating func frameEncoded() { encoded += 1 }

    private mutating func closeWindow(at now: UInt64) {
        guard let start = windowStart else {
            windowStart = now
            return
        }
        guard now &- start >= Self.window else { return }
        defer { (windowStart, captured, encoded) = (now, 0, 0) }
        if framesPerSecond < target {
            if now >= retryAt { framesPerSecond = target }
            return
        }
        guard target > Self.fallback, captured >= target / 2 else { return }
        badWindows = Double(encoded) < Double(captured) * 0.95 ? badWindows + 1 : 0
        guard badWindows >= 2 else { return }
        badWindows = 0
        framesPerSecond = Self.fallback
        retryAt = now + hold
        // 每次重试失败就把下一次推迟一倍，免得画面每分钟抖一下。
        hold = min(hold * 2, 600_000_000)
    }
}

/// 什么时候换一个新的编码会话。
///
/// 默认码控的会话编满十几万帧后单帧耗时会永久翻倍，要赶在那之前换。别的原因让它变慢时也靠换会话恢复，
/// 但换几次都没用就说明不是会话的问题，不再折腾。
public struct EncoderRotation: Sendable {
    private static let slowFactor = 1.8
    private static let slowFor: UInt64 = 3_000_000
    private static let apart: UInt64 = 10_000_000
    private static let maxFruitless = 3

    private let maxFrames: Int
    private var frames = 0
    private var average: Double?
    /// 见过的最好水平，换会话后仍然保留。
    private var best: Double?
    private var slowSince: UInt64?
    private var renewedAt: UInt64?
    private var fruitless = 0

    public init(maxFrames: Int) { self.maxFrames = maxFrames }

    /// 记下一帧的编码耗时（微秒），返回是否该换会话。
    public mutating func record(encodeTime: UInt64, at now: UInt64) -> Bool {
        let start = renewedAt ?? now
        renewedAt = start
        frames += 1
        if frames >= maxFrames { return true }
        let average = average.map { $0 + (Double(encodeTime) - $0) * 0.05 } ?? Double(encodeTime)
        self.average = average
        // 头几十帧含有建立会话的开销，不能当基准。
        guard frames > 60 else { return false }
        best = min(best ?? average, average)
        guard average > best! * Self.slowFactor else {
            slowSince = nil
            if now &- start >= Self.apart { fruitless = 0 }
            return false
        }
        let since = slowSince ?? now
        slowSince = since
        return now &- since >= Self.slowFor && now &- start >= Self.apart && fruitless < Self.maxFruitless
    }

    public mutating func renewed(at now: UInt64) {
        if slowSince != nil { fruitless += 1 }
        frames = 0
        average = nil
        slowSince = nil
        renewedAt = now
    }
}

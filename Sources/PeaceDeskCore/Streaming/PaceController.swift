/// 一帧的包以多快的速度送上网。只影响大帧拖多久，不影响码率。
public struct PaceController: Sendable {
    private static let localStart = 240_000_000.0, localFloor = 60_000_000.0, localCeiling = 600_000_000.0
    private static let hold: UInt64 = 5_000_000

    public private(set) var bitsPerSecond: Double
    /// 走中继时对方只替每个客户端排 32 个包，一口气最多发一半。几路画面一起发时，加起来也不能超过这么多。
    public var burstBytes: Double { (isLocal ? 128 * 1_024 : 16 * 1_200) * share }
    private let isLocal: Bool
    private var share: Double
    private var lastCut: UInt64?
    private var lastUpdate: UInt64?

    /// - Parameter share: 几路画面走同一条线路时，这一路占几成。
    public init(isLocal: Bool, targetBitsPerSecond: Int, share: Double = 1) {
        self.isLocal = isLocal
        self.share = share
        bitsPerSecond = isLocal ? Self.localStart * share : Self.awayPace(targetBitsPerSecond)
    }

    /// 线路还是那条，量出来的节奏照比例变，不从头试。
    public mutating func changeShare(to new: Double, targetBitsPerSecond: Int) {
        bitsPerSecond = isLocal ? bitsPerSecond * new / share : Self.awayPace(targetBitsPerSecond)
        share = new
    }

    public mutating func update(_ report: FlowReport, targetBitsPerSecond: Int, at now: UInt64) {
        let elapsed = min(1, Double(now &- (lastUpdate ?? now)) / 1_000_000)
        lastUpdate = now
        guard isLocal else {
            // 路上已经在排队时不能再赶：大帧会把缓冲塞满，丢掉的还得重发。
            let isCrowded = report.queueDelay > 30_000 || report.lossRatio > 0.25
            return bitsPerSecond = isCrowded ? Double(targetBitsPerSecond) : Self.awayPace(targetBitsPerSecond)
        }
        guard UInt64(report.received) + UInt64(report.lost) >= 20 else { return }
        if report.lossRatio > 0.02 {
            // 一次突发会连着几份回报都显示丢包，半秒内只降一次。
            if let lastCut, now &- lastCut < 500_000 { return }
            lastCut = now
            bitsPerSecond = max(Self.localFloor * share, Double(targetBitsPerSecond) * 1.5, bitsPerSecond * 0.6)
        } else if lastCut.map({ now &- $0 > Self.hold }) ?? true {
            bitsPerSecond = min(Self.localCeiling * share, bitsPerSecond * (1 + 0.05 * elapsed))
        }
    }

    private static func awayPace(_ target: Int) -> Double { Double(target) * 1.6 }
}

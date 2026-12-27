/// 画面按什么样子编。任何一项变了都要换编码会话，所以不能频繁变。
public struct StreamShape: Equatable, Sendable {
    /// 用能补救丢帧的码控。编得慢一些、同样码率下糊一些。
    public var toleratesLoss: Bool
    /// 画面最宽多少像素，nil 表示不缩小。
    public var maxWidth: Int?
    public var maxFramesPerSecond: Int?

    public init(toleratesLoss: Bool, maxWidth: Int? = nil, maxFramesPerSecond: Int? = nil) {
        self.toleratesLoss = toleratesLoss
        self.maxWidth = maxWidth
        self.maxFramesPerSecond = maxFramesPerSecond
    }
}

/// 往好了换之前要稳定多久。换完很快又退回来，说明线路撑不住，下次多等一倍。
///
/// 每换一次都要发一张关键帧，撑不住的线路上要卡两三秒。不记着上次的教训，就会每隔半分钟自己卡一次。
private struct Patience: Sendable {
    /// 换完撑过这么久才算站住了。
    private static let settled: UInt64 = 120_000_000, longest: UInt64 = 120_000_000

    private let first: UInt64
    private(set) var needed: UInt64
    private var improvedAt: UInt64?

    init(_ first: UInt64) { (self.first, needed) = (first, first) }

    mutating func improved(at now: UInt64) { improvedAt = now }

    mutating func fellBack(at now: UInt64) {
        guard let improvedAt else { return }
        needed = now &- improvedAt < Self.settled ? min(needed * 2, Self.longest) : first
        self.improvedAt = nil
    }
}

/// 根据网络状况决定画面的样子。变差时两秒内让步，变好要稳定一段时间才恢复。
public struct StreamShapePlanner: Sendable {
    private struct Step {
        var below: Int
        var maxWidth: Int?
        var maxFramesPerSecond: Int?
    }

    /// 抗丢包的码控编得慢，外出的带宽也撑不起整块 5K 屏。
    private static let tolerantMaxWidth = 2_560
    /// 码率不够还硬撑原尺寸，画面会糊到字都认不出，不如缩小。
    private static let steps = [Step(below: .max), Step(below: 4_000_000, maxWidth: 1_920), Step(below: 2_000_000, maxWidth: 1_600, maxFramesPerSecond: 30)]
    private static let badFor: UInt64 = 2_000_000, farBadFor: UInt64 = 500_000
    /// 清晰至少要这么宽的线路。不够还换，那张两三 MB 的关键帧当场就堵死，过几秒又得换走。
    private static let widthForSharp = 20_000_000.0

    public private(set) var shape: StreamShape
    /// 人选定了抗丢包的码控，网络再好也不换。
    public var staysTolerant = false
    private var level = 0
    private var patienceToSharpen = Patience(30_000_000), patienceToGrow = Patience(10_000_000)
    private var roundTrips: [(at: UInt64, value: UInt64)] = []
    private var badSince: UInt64?
    private var goodSince: UInt64?
    private var tightSince: UInt64?
    private var roomySince: UInt64?

    public init(isLocal: Bool) { shape = StreamShape(toleratesLoss: !isLocal, maxWidth: isLocal ? nil : Self.tolerantMaxWidth) }

    /// - Parameters:
    ///   - isIdle: 画面几乎没动。这时码率低说明不了线路窄。
    ///   - loss: 眼下丢几成。
    ///   - recentLoss: 最近十来秒丢了几成。
    ///   - recentWidth: 刚堵过的话，那时量到线路有多宽。
    public mutating func update(bitsPerSecond: Int, isIdle: Bool, roundTrip: UInt64, loss: Double, recentLoss: Double, recentWidth: Double? = nil, at now: UInt64) -> StreamShape {
        roundTrips.append((now, roundTrip))
        roundTrips.removeAll { $0.at + 5_000_000 < now }
        chooseRateControl(loss: loss, recentLoss: recentLoss, recentWidth: recentWidth, at: now)
        chooseSize(bitsPerSecond, isIdle: isIdle, at: now)
        shape.maxWidth = Self.steps[level].maxWidth ?? (shape.toleratesLoss ? Self.tolerantMaxWidth : nil)
        shape.maxFramesPerSecond = Self.steps[level].maxFramesPerSecond
        return shape
    }

    private mutating func chooseRateControl(loss: Double, recentLoss: Double, recentWidth: Double?, at now: UInt64) {
        guard !staysTolerant else {
            shape.toleratesLoss = true
            (goodSince, badSince) = (nil, nil)
            return
        }
        let sorted = roundTrips.map(\.value).sorted()
        let slowest = sorted[sorted.count * 9 / 10]
        // 让步要快，看眼下；恢复要稳，看最近十来秒。恢复也看眼下的话，十几秒丢一个包就永远等不满。
        // 清晰的一帧有一百多 KB，在百兆线路上要走十几毫秒，量到的来回时间里就有它，所以已经是清晰时放宽。
        let isClean = shape.toleratesLoss
            ? sorted[0] <= 10_000 && slowest <= 20_000 && recentLoss <= 0.005 && recentWidth ?? .infinity >= Self.widthForSharp
            : slowest < 40_000 && loss <= 0.005
        if isClean {
            badSince = nil
            let since = goodSince ?? now
            goodSince = since
            if shape.toleratesLoss, now &- since >= patienceToSharpen.needed {
                shape.toleratesLoss = false
                patienceToSharpen.improved(at: now)
            }
        } else {
            goodSince = nil
            let since = badSince ?? now
            badSince = since
            if !shape.toleratesLoss, now &- since >= Self.badFor {
                shape.toleratesLoss = true
                patienceToSharpen.fellBack(at: now)
            }
        }
    }

    private mutating func chooseSize(_ bitsPerSecond: Int, isIdle: Bool, at now: UInt64) {
        if level + 1 < Self.steps.count, bitsPerSecond < Self.steps[level + 1].below {
            roomySince = nil
            guard !isIdle else { return tightSince = nil }
            let since = tightSince ?? now
            tightSince = since
            // 每换一次尺寸都要发一张关键帧，所以一步到位。差得很远时不用再观望。
            let patience = bitsPerSecond * 2 < Self.steps[level + 1].below ? Self.farBadFor : Self.badFor
            if now &- since >= patience {
                move(to: Self.steps.lastIndex { bitsPerSecond < $0.below } ?? level + 1)
                patienceToGrow.fellBack(at: now)
            }
        } else if level > 0, Double(bitsPerSecond) > Double(Self.steps[level].below) * 1.5 {
            tightSince = nil
            let since = roomySince ?? now
            roomySince = since
            if now &- since >= patienceToGrow.needed {
                move(to: level - 1)
                patienceToGrow.improved(at: now)
            }
        } else {
            tightSince = nil
            roomySince = nil
        }
    }

    private mutating func move(to new: Int) {
        level = new
        tightSince = nil
        roomySince = nil
    }
}

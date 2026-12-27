/// 决定要提前解好多少声音：少了声卡来取时会断，多了白白增加延迟。
///
/// 声卡一次要多少、隔多久来一次，每种设备都不一样，解码线程也可能醒得晚。所以不去猜，只看结果：取完最少还剩多少。
public struct AudioPlaybackCushion: Sendable {
    /// 取完至少该剩 5 ms。
    private static let margin = 240
    private static let patience: UInt64 = 2_000_000

    /// 每次补到至少这么多采样点。
    public private(set) var size = 512 + margin
    private var spare = Int.max
    private var since: UInt64?

    public init() {}

    /// 每次声卡来取过之后调用。`lowest` 是这期间最少还剩多少个采样点，负数是没给够。
    public mutating func adjust(lowest: Int, at now: UInt64) {
        let start = since ?? now
        since = start
        if lowest < Self.margin {
            size = min(size + Self.margin - lowest, AudioPlaybackRing.capacity - 2 * AudioPacket.samplesPerFrame)
            (spare, since) = (.max, now)
        } else {
            spare = min(spare, lowest - Self.margin)
            // 收得慢一点：收过头又断一次，比多等几毫秒难受。
            if now - start >= Self.patience {
                size -= spare / 4
                (spare, since) = (.max, now)
            }
        }
    }
}

/// 把采集来的帧限到目标帧率。
///
/// 系统的「最小帧间隔」设成目标值时实际只出目标的七八成，所以采集端按两倍取，由这里挑出间隔均匀的那些。
public struct FrameThrottle: Sendable {
    public var interval: UInt64
    private var due: UInt64?

    public init(framesPerSecond: Int) { interval = 1_000_000 / UInt64(framesPerSecond) }

    /// 现在能送去编码就记账并返回 nil，否则返回还要等多少微秒。
    public mutating func take(at now: UInt64) -> UInt64? {
        guard let due else {
            self.due = now + interval
            return nil
        }
        // 采集和这里的时钟总有一点相位差，早到四分之一个间隔以内都放行，否则会隔一帧丢一帧。
        guard now + interval / 4 >= due else { return due + interval / 4 - now }
        self.due = max(due + interval, now + interval * 3 / 4)
        return nil
    }
}

import PeaceDeskCore

/// 有人连着的时候顺手留意：这台 Mac 锁了屏，从外面还看不看得到画面。不为它多采一会儿，也不多亮一会儿屏幕。时刻都由调用方传入，微秒。
struct LockedPictureWatch {
    private let untilCertain: UInt64
    private let untilBlank: UInt64

    private var screen: ScreenState?
    /// 从这时起，来的一定是锁屏的画面。
    private var certainFrom: UInt64 = 0
    private var seenAt: UInt64?
    private var waitingSince: UInt64?
    private var isBlank: Bool?

    /// 正锁着，而且已经试出来：锁着就没有画面。
    var isOutOfSight: Bool { screen == .locked && isBlank == true }

    /// - Parameters:
    ///   - untilCertain: 锁屏、解锁的消息可能晚到这么久。
    ///   - untilBlank: 这么久一张都没有，才算看不到。
    init(untilCertain: UInt64, untilBlank: UInt64) { (self.untilCertain, self.untilBlank) = (untilCertain, untilBlank) }

    mutating func screenChanged(to new: ScreenState, at now: UInt64) {
        guard new != screen else { return }
        // 连上时就锁着的，没有桌面的画面会混进来。
        certainFrom = screen == nil ? 0 : now + untilCertain
        (screen, seenAt, waitingSince) = (new, nil, nil)
    }

    /// 有了新的结论才返回：true 是一直没有画面，false 是看得到。看到过一次，这一次连接里就不再改口。
    /// - Parameters:
    ///   - frameAt: 最近一张画面是什么时候来的。
    ///   - isWaiting: 正在取画面，还没有取到。锁屏界面自己不动，采集好好的也不来新画面，所以不能只看有没有新的。
    mutating func conclusion(at now: UInt64, frameAt: UInt64, isWaiting: Bool) -> Bool? {
        guard screen == .locked, isBlank != false else { return nil }
        if seenAt == nil, frameAt > certainFrom { seenAt = frameAt }
        // 看不到画面，照样能摸黑把密码打对，桌面的画面可能比「解锁了」先到。过一会儿还锁着，那一张才是锁屏的。
        if let seenAt, now >= seenAt + untilCertain {
            isBlank = false
            return false
        }
        waitingSince = isWaiting ? waitingSince ?? now : nil
        guard isBlank == nil, let waitingSince, now >= max(waitingSince, frameAt) + untilBlank else { return nil }
        isBlank = true
        return true
    }
}

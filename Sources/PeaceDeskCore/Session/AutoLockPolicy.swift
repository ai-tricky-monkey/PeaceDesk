/// 远程会话结束后要不要替你锁屏。时间由调用方传入，微秒。
///
/// 只报当前这个会话的事件。被顶替的旧会话收尾时不要再报断线，否则会把正在用的桌面锁掉。
public struct AutoLockPolicy: Sendable {
    public enum Event: Equatable, Sendable {
        /// 主控端连上，包括断线后重连。
        case connected
        /// 主控端主动断开。
        case controllerLeft
        /// 不用再等它回来了：被控端结束了会话、不再接受连接，或者来的是另一台。
        case controllerWillNotReturn
        /// 连接中断，不知道还会不会回来。
        case connectionLost
        /// 同一把钥匙从别处连进来，新的主控端已经在用。
        case takenOver
        /// 那台 Mac 已经锁上了，不管是谁锁的。
        case screenLocked
        /// 启动时发现上次会话没有正常结束。
        case previousSessionUnfinished
    }

    public struct Decision: Equatable, Sendable {
        /// 现在就锁屏。每次断开只会给一次 true。
        public var locksScreen: Bool
        /// 到这个时刻再调一次 `check`；nil 表示没有要等的。
        public var nextCheck: UInt64?
    }

    /// 断线后留给主控端自己连回来的时间。
    public static let reconnectGrace: UInt64 = 30_000_000
    /// 主动断开后多久锁屏，秒，只有这几种。没有「不锁」。
    public static let delayChoices = [0, 60, 300]

    private let grace: UInt64
    /// 主动断开后等多久，微秒。断线不看它。
    public var delay: UInt64 = 0

    /// 被控端菜单里的开关。等待期间关掉就放弃这一次，之后再打开也不补锁。
    public var isEnabled: Bool {
        didSet { if !isEnabled, phase != .connected { phase = .idle } }
    }

    private enum Phase: Equatable { case idle, connected, lost(lockAt: UInt64), left(lockAt: UInt64) }
    private var phase = Phase.idle
    public var isConnected: Bool { phase == .connected }
    /// 主动断开了，屏还没锁，等着看他回不回来。
    public var hasControllerLeft: Bool { if case .left = phase { true } else { false } }

    public init(isEnabled: Bool = true, grace: UInt64 = reconnectGrace) {
        self.isEnabled = isEnabled
        self.grace = grace
    }

    public mutating func handle(_ event: Event, at now: UInt64) -> Decision {
        switch event {
        case .connected, .takenOver:
            phase = .connected
        case .controllerLeft:
            // 锁过之后人可能已经回到机器前解了锁，迟到的消息不能再锁一遍；还在等的，也不能因为又报一次就往后推。
            guard phase != .idle, !hasControllerLeft else { break }
            guard isEnabled, delay > 0 else { return lockNow() }
            phase = .left(lockAt: now &+ delay)
        case .controllerWillNotReturn:
            guard phase != .idle else { break }
            return lockNow()
        case .connectionLost:
            // 实时通道和 TLS 通道会先后发现断线，只从第一次算起。
            guard phase == .connected else { break }
            // 不用锁，也不能还算连着：遮着屏幕时，撤掉之前要锁，那边靠 `isConnected` 看桌面归不归新的会话管。
            phase = isEnabled ? .lost(lockAt: now &+ grace) : .idle
        case .screenLocked:
            // 断线后等的三十秒不归它管。
            if hasControllerLeft { phase = .idle }
        case .previousSessionUnfinished:
            guard phase == .idle else { break }
            return lockNow()
        }
        return check(at: now)
    }

    private mutating func lockNow() -> Decision {
        phase = .idle
        return Decision(locksScreen: isEnabled, nextCheck: nil)
    }

    public mutating func check(at now: UInt64) -> Decision {
        switch phase {
        case .idle, .connected:
            return Decision(locksScreen: false, nextCheck: nil)
        case .lost(let lockAt), .left(let lockAt):
            return now >= lockAt ? lockNow() : Decision(locksScreen: false, nextCheck: lockAt)
        }
    }
}

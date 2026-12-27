import PeaceDeskCore

/// 小进程什么时候撤、怎么撤。时刻都由调用方传入，微秒。
///
/// 先锁屏，再还键鼠，等锁屏界面画出来才撤黑幕，反过来桌面就露出来了。可也不能让人一直对着黑屏：不管卡在哪一步，八秒后都撤。
struct ScreenCoverGuard {
    enum Step: Equatable {
        case reply(ScreenCoverReply)
        /// 每块屏都盖上，先盖新的再拆不要的。
        case placeWindows
        /// 黑下来。做完了调 `showed`。
        case show
        /// 挡住本地的键盘鼠标，或者还给人。
        case blockInput(Bool)
        /// 锁完了调 `lockFinished`。
        case lock
        /// 被控端卡死了，没有人会来收拾它。结束掉，系统会再拉起一份。
        case killHost
        case exit
    }

    /// 要看的几样，用到才看：最后一样要翻一遍系统里的窗口。
    struct Sight {
        var isLocked: () -> Bool
        var isInputBlocked: () -> Bool
        var isLockScreenDrawn: () -> Bool
    }

    /// 被控端每秒来一次话，这么久没有就是卡死了。
    static let longestSilence: UInt64 = 10_000_000
    /// 从决定要撤算起。
    static let longestLeaving: UInt64 = 8_000_000
    private static let checkInterval: UInt64 = 500_000
    private static let drawingCheckInterval: UInt64 = 20_000
    /// 锁屏界面是淡入的，画出来以后再等这么久。
    private static let fadeIn: UInt64 = 500_000
    /// 认不出锁屏界面时，锁上这么久就当它画好了。
    private static let longestDrawing: UInt64 = 2_000_000

    private enum Phase: Equatable {
        /// 窗口建好了，还看不见。
        case unseen
        case covering
        case locking
        case waitingForLockScreen(since: UInt64, drawnSince: UInt64?)
        case gone
    }

    private var phase = Phase.unseen
    private var heardAt: UInt64
    private var checkAt: UInt64
    private var leaveBy = UInt64.max
    private var isBlockingInput = false
    private var isHostStuck = false

    init(at now: UInt64) { (heardAt, checkAt) = (now, now + Self.checkInterval) }

    /// 已经决定要撤，不会再回头。
    var isLeaving: Bool { phase != .unseen && phase != .covering }

    /// 到这时要调一次 `tick`。
    var wakeAt: UInt64? {
        switch phase {
        case .gone: nil
        case .unseen, .covering: min(checkAt, heardAt + Self.longestSilence)
        case .locking, .waitingForLockScreen: min(checkAt, leaveBy)
        }
    }

    mutating func handle(_ command: ScreenCoverCommand, isLocked: () -> Bool, at now: UInt64) -> [Step] {
        heardAt = now
        switch command {
        case .beat: return phase == .gone ? [] : [.reply(.beat)]
        case .show: return phase == .unseen ? [.show] : []
        case .leave(locksFirst: true): return lockThenLeave(at: now)
        case .leave(locksFirst: false):
            guard phase == .covering else { return phase == .unseen ? leave() : [] }
            leaveBy = now + Self.longestLeaving
            return isLocked() ? waitForLockScreen(at: now) : leave()
        }
    }

    /// 黑下来了没有。`problem` 是没成的原因。
    mutating func showed(_ problem: ScreenCoverFailure?, isLocked: Bool, at now: UInt64) -> [Step] {
        guard phase == .unseen else { return [] }
        if let problem { return [.reply(.failed(problem))] + leave() }
        (phase, checkAt) = (.covering, now + Self.checkInterval)
        // 锁着屏的时候不挡，人要输密码。
        return blockInput(!isLocked) + [.reply(.shown)]
    }

    /// 有人比划着要收回。先锁屏：按 Esc 的不一定是机主。
    mutating func takeBack(at now: UInt64) -> [Step] { phase == .covering ? [.reply(.takenBack)] + lockThenLeave(at: now) : [] }

    /// 被控端没了，或者这台 Mac 要睡了。
    mutating func lockThenLeave(at now: UInt64) -> [Step] {
        switch phase {
        case .unseen: return leave()
        case .covering:
            (phase, checkAt, leaveBy) = (.locking, .max, now + Self.longestLeaving)
            return [.lock]
        case .locking, .waitingForLockScreen, .gone: return []
        }
    }

    mutating func lockFinished(_ isLocked: Bool, at now: UInt64) -> [Step] {
        guard phase == .locking else { return [] }
        // 锁不上也撤：宁可露出桌面，也不能把人关在外面。
        return isLocked ? waitForLockScreen(at: now) : leave()
    }

    mutating func screensChanged() -> [Step] { phase == .unseen || phase == .covering ? [.placeWindows] : [] }

    mutating func tick(at now: UInt64, _ sight: Sight) -> [Step] {
        guard phase != .gone, now < leaveBy else { return phase == .gone ? [] : leave() }
        if now &- heardAt >= Self.longestSilence, phase == .unseen || phase == .covering {
            isHostStuck = phase == .covering
            return lockThenLeave(at: now)
        }
        guard now >= checkAt else { return [] }
        switch phase {
        case .gone, .locking: break
        case .unseen:
            checkAt = now + Self.checkInterval
            return [.placeWindows]
        case .covering:
            checkAt = now + Self.checkInterval
            let isLocked = sight.isLocked()
            if isLocked == isBlockingInput { return blockInput(!isLocked) + [.placeWindows] }
            if isBlockingInput, !sight.isInputBlocked() { return [.reply(.failed(.inputNotBlocked))] + lockThenLeave(at: now) }
            return [.placeWindows]
        case .waitingForLockScreen(let since, let drawnSince):
            // 有人已经解了锁，没有什么要等的了。
            guard sight.isLocked() else { return leave() }
            let drawn = sight.isLockScreenDrawn() ? drawnSince ?? now : nil
            guard now - since < Self.longestDrawing, drawn.map({ now - $0 < Self.fadeIn }) ?? true else { return leave() }
            (phase, checkAt) = (.waitingForLockScreen(since: since, drawnSince: drawn), now + Self.drawingCheckInterval)
        }
        return []
    }

    private mutating func waitForLockScreen(at now: UInt64) -> [Step] {
        (phase, checkAt) = (.waitingForLockScreen(since: now, drawnSince: nil), now)
        return blockInput(false)
    }

    private mutating func blockInput(_ blocks: Bool) -> [Step] {
        guard blocks != isBlockingInput else { return [] }
        isBlockingInput = blocks
        return [.blockInput(blocks)]
    }

    private mutating func leave() -> [Step] {
        phase = .gone
        return (isHostStuck ? [.killHost] : []) + [.exit]
    }
}

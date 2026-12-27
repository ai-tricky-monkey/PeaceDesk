import CoreGraphics
import PeaceDeskCore

/// 遮住屏幕的次序，被控端这一侧。时刻都由调用方传入，微秒。
///
/// 先把黑窗口从画面里去掉，才让它们黑下来。哪一步没成都整个退回去，不留半截。
/// 撤的时候先锁屏，按 Esc 收回去的不一定是机主。控制的人自己关掉的、那边的人自己解了锁的、正在注销的，不锁。
/// 主控端一直在才一直遮着：十秒没有它的动静，不管是断线还是哪里卡住了，都锁屏撤掉。
struct ScreenCoverSequence {
    enum Step: Equatable {
        /// 查锁屏后多久要密码。查到了调 `passwordChecked`。
        case checkPassword
        case launchHelper
        case send(ScreenCoverCommand)
        /// 不管小进程在做什么，马上结束它。
        case killHelper
        /// 画面里不要这些窗口。换好了、没换成，都调 `excluded`。
        case exclude(Set<CGWindowID>)
        /// 安全输入开着时，小进程看不到键盘，从注入那边补上。
        case suppressLocalKeyboard(Bool)
        /// 锁完了调 `lockFinished`。
        case lock
        case report(ScreenCoverState, lockFailed: Bool)
    }

    private enum Phase: Equatable {
        case idle
        case checkingPassword
        /// 等小进程把窗口建好。
        case placing
        case excluding
        /// 名单换好以后再等一会儿，按旧名单拼的那几帧才不会带着黑屏送出去。
        case settling
        /// 等它黑下来。
        case showing
        case covering
        /// 小进程正在收尾。`locks` 是说它走了以后屏幕应该锁着。
        case leaving(ScreenCoverState, locks: Bool)
        /// 小进程没了、卡死了，或者它没锁上，由被控端来锁。
        case locking(ScreenCoverState)

        /// 这一步最多等多久。
        var limit: UInt64 {
            switch self {
            case .idle, .covering: .max
            case .checkingPassword: 5_000_000
            // 刚连上时屏幕可能还熄着，点亮、出第一帧都要等。这时黑窗口还看不见，等久一点不碍事。
            case .placing, .excluding: 10_000_000
            case .settling: 100_000
            case .showing: 3_000_000
            case .leaving, .locking: ScreenCoverGuard.longestLeaving
            }
        }
    }

    /// 小进程或者主控端这么久没有动静，就当它没了。
    static let longestSilence: UInt64 = 10_000_000
    /// 被收回以后，这么久不能再遮。
    static let pauseAfterTakingBack: UInt64 = 600_000_000
    /// 解锁之前这么久里，远程按过回车或者点过鼠标，就算是远程解的锁。
    ///
    /// 和断开时等密码验证的一样久，不然慢的那几次会当成是坐在它前面的人解的，黑幕先撤了，屏还没锁。
    private static let unlockingTakes = HostSession.Patience().untilPasswordChecked + checkInterval
    private static let beatInterval: UInt64 = 1_000_000
    private static let checkInterval: UInt64 = 500_000

    private var phase = Phase.idle
    private var phaseEnds = UInt64.max
    /// 没有小进程时是 `.max`。
    private var beatAt = UInt64.max
    private var checkAt = UInt64.max
    private var windows: Set<CGWindowID> = []
    private var helperSeenAt: UInt64 = 0
    private var controllerSeenAt: UInt64 = 0
    private var isLocked = false
    private var isSuppressing = false
    /// 正在撤的时候又有人要遮，撤完再来一遍。
    private var isWantedAgain = false
    private var pausedUntil: UInt64 = 0

    var isIdle: Bool { phase == .idle }
    var isCovering: Bool { phase == .covering }

    /// 遮着，或者正要遮上。
    var isWanted: Bool { phase == .checkingPassword || isStarting || phase == .covering || isWantedAgain }

    /// 小进程起来了，还没黑下来。
    private var isStarting: Bool {
        switch phase {
        case .placing, .excluding, .settling, .showing: true
        case .idle, .checkingPassword, .covering, .leaving, .locking: false
        }
    }

    /// 到这时要调一次 `tick`。
    var wakeAt: UInt64? { isIdle ? nil : min(phaseEnds, beatAt, checkAt, isCovering ? min(helperSeenAt, controllerSeenAt) + Self.longestSilence : .max) }

    // MARK: 要遮、要撤

    mutating func cover(at now: UInt64) -> [Step] {
        switch phase {
        case .checkingPassword, .placing, .excluding, .settling, .showing: return []
        case .covering: return [.report(.on, lockFailed: false)]
        case .leaving, .locking:
            isWantedAgain = true
            return []
        case .idle:
            guard now >= pausedUntil else { return [.report(.failed(.takenBackRecently), lockFailed: false)] }
            enter(.checkingPassword, at: now)
            return [.checkPassword]
        }
    }

    /// 撤掉，不锁屏。已经锁着的，等锁屏界面画出来再撤。
    mutating func uncover(at now: UInt64) -> [Step] {
        isWantedAgain = false
        return switch phase {
        case .leaving, .locking: []
        case .covering: leave(.off, locksFirst: false, at: now)
        case .idle, .checkingPassword, .placing, .excluding, .settling, .showing: end(.off, at: now)
        }
    }

    /// 主控端最后一次有动静是什么时候。
    mutating func controllerSpoke(at time: UInt64) { controllerSeenAt = time }

    // MARK: 一步步遮上

    mutating func passwordChecked(_ password: PasswordAfterLock, at now: UInt64) -> [Step] {
        guard phase == .checkingPassword else { return [] }
        switch password {
        case .later: return end(.failed(.passwordNotImmediate), at: now)
        case .unknown: return end(.failed(.passwordUnknown), at: now)
        case .immediately:
            enter(.placing, at: now)
            beatAt = now + Self.beatInterval
            return [.launchHelper]
        }
    }

    mutating func heard(_ reply: ScreenCoverReply, at now: UInt64) -> [Step] {
        switch reply {
        case .beat: helperSeenAt = now
        case .placed(let ids):
            switch phase {
            case .placing, .excluding, .settling: enter(.excluding, at: now)
            // 屏幕增减过，黑窗口已经换好了，画面里要跟着换。
            case .showing, .covering: break
            case .idle, .checkingPassword, .leaving, .locking: return []
            }
            windows = Set(ids)
            return [.exclude(windows)]
        case .shown:
            guard phase == .showing else { break }
            enter(.covering, at: now)
            (helperSeenAt, controllerSeenAt, checkAt, isLocked) = (now, now, now, false)
            return [.report(.on, lockFailed: false)]
        case .takenBack:
            guard phase == .covering else { break }
            pausedUntil = now + Self.pauseAfterTakingBack
            return finish(.leaving(.takenBack, locks: true), at: now)
        case .loggingOut:
            // 桌面马上就没了。这时再锁屏帮不上忙，还可能拖住重启。
            if phase == .covering { return finish(.leaving(.failed(.interrupted), locks: false), at: now) }
        case .failed(let reason):
            if isStarting { return end(.failed(reason), at: now) }
            if phase == .covering { return finish(.leaving(.failed(reason), locks: true), at: now) }
        }
        return []
    }

    /// - Parameter windows: 是哪一份名单的结果。中途屏幕又变过的话，前一份的不算。
    mutating func excluded(_ windows: Set<CGWindowID>, isDone: Bool, at now: UInt64) -> [Step] {
        guard windows == self.windows else { return [] }
        guard isDone else { return captureLostWindows(at: now) }
        if phase == .excluding { enter(.settling, at: now) }
        return []
    }

    /// 黑窗口去不掉，远程只看得到全黑。
    mutating func captureLostWindows(at now: UInt64) -> [Step] {
        switch phase {
        case .excluding, .settling, .showing: end(.failed(.pictureNotExcluded), at: now)
        case .covering: leave(.failed(.pictureNotExcluded), locksFirst: true, at: now)
        case .idle, .checkingPassword, .placing, .leaving, .locking: []
        }
    }

    // MARK: 撤

    /// 小进程没了，黑幕和对键鼠的拦截也跟着没了。
    mutating func helperExited(at now: UInt64) -> [Step] {
        beatAt = .max
        return switch phase {
        case .idle, .checkingPassword, .locking: []
        case .placing, .excluding, .settling, .showing: end(.failed(.interrupted), at: now)
        case .covering: finish(.locking(.failed(.interrupted)), at: now) + [.lock]
        case .leaving(let state, let locks): helperIsGone(state, locks: locks, at: now)
        }
    }

    mutating func lockFinished(_ isLocked: Bool, at now: UInt64) -> [Step] {
        guard case .locking(let state) = phase else { return [] }
        return end(state, lockFailed: !isLocked, at: now)
    }

    /// - Parameters:
    ///   - isLocked: 现在锁着没有。
    ///   - confirmedAt: 远程最近一次按回车或点鼠标的时刻，锁屏界面上的密码就是这样交上去的。
    mutating func tick(at now: UInt64, isLocked: () -> Bool, confirmedAt: () -> UInt64) -> [Step] {
        guard now < phaseEnds else { return ranOutOfTime(at: now) }
        var steps: [Step] = []
        if now >= beatAt {
            beatAt = now + Self.beatInterval
            steps.append(.send(.beat))
        }
        guard isCovering else { return steps }
        // 它卡死了，自己撤不了：先锁屏，再结束它。
        if now >= helperSeenAt + Self.longestSilence { return finish(.locking(.failed(.interrupted)), at: now) + [.lock] }
        // 没出错，是用的人不在了。他要是还回来，会看到已经撤了，要不要再遮由那边定。
        if now >= controllerSeenAt + Self.longestSilence { return leave(.off, locksFirst: true, at: now) }
        guard now >= checkAt else { return steps }
        checkAt = now + Self.checkInterval

        let wasLocked = self.isLocked
        self.isLocked = isLocked()
        if wasLocked, !self.isLocked, now &- confirmedAt() >= Self.unlockingTakes {
            // 坐在它前面的人自己解了锁，那就是他要用。
            pausedUntil = now + Self.pauseAfterTakingBack
            return leave(.takenBack, locksFirst: false, at: now)
        }
        // 锁着屏的时候，人要用键盘输密码。
        return steps + suppressLocalKeyboard(!self.isLocked)
    }

    private mutating func ranOutOfTime(at now: UInt64) -> [Step] {
        switch phase {
        case .idle, .covering: return []
        case .checkingPassword: return end(.failed(.passwordUnknown), at: now)
        case .placing, .showing: return end(.failed(.interrupted), at: now)
        case .excluding: return end(.failed(.pictureNotExcluded), at: now)
        case .settling:
            enter(.showing, at: now)
            return [.send(.show)]
        case .leaving(let state, let locks): return killHelper() + helperIsGone(state, locks: locks, at: now)
        case .locking(let state): return end(state, lockFailed: true, at: now)
        }
    }

    private mutating func enter(_ new: Phase, at now: UInt64) {
        phase = new
        phaseEnds = new.limit == .max ? .max : now + new.limit
        checkAt = .max
    }

    private mutating func finish(_ new: Phase, at now: UInt64) -> [Step] {
        enter(new, at: now)
        return suppressLocalKeyboard(false)
    }

    private mutating func leave(_ state: ScreenCoverState, locksFirst: Bool, at now: UInt64) -> [Step] {
        finish(.leaving(state, locks: locksFirst), at: now) + [.send(.leave(locksFirst: locksFirst))]
    }

    /// 它本来该先锁好屏再走。自己再锁一遍才放心，已经锁着的话马上就有结果。
    private mutating func helperIsGone(_ state: ScreenCoverState, locks: Bool, at now: UInt64) -> [Step] {
        guard locks else { return end(state, at: now) }
        enter(.locking(state), at: now)
        return [.lock]
    }

    private mutating func end(_ state: ScreenCoverState, lockFailed: Bool = false, at now: UInt64) -> [Step] {
        var steps = suppressLocalKeyboard(false) + killHelper()
        if !windows.isEmpty { steps.append(.exclude([])) }
        steps.append(.report(state, lockFailed: lockFailed))
        enter(.idle, at: now)
        windows = []
        guard isWantedAgain else { return steps }
        isWantedAgain = false
        return steps + cover(at: now)
    }

    private mutating func killHelper() -> [Step] {
        guard beatAt != .max else { return [] }
        beatAt = .max
        return [.killHelper]
    }

    private mutating func suppressLocalKeyboard(_ suppresses: Bool) -> [Step] {
        guard suppresses != isSuppressing else { return [] }
        isSuppressing = suppresses
        return [.suppressLocalKeyboard(suppresses)]
    }
}

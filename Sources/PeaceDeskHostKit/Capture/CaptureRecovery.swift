import ScreenCaptureKit

/// 采集为什么断了，决定能不能自己重试。
enum CaptureFailure: Equatable, Sendable {
    /// 没有授权。
    case denied
    /// 授权还在，有人在菜单栏点了停止。
    case stoppedByPerson
    case noDisplay
    /// 画面里不要的窗口没找齐。
    case windowsMissing
    case other

    /// - Parameter isDisplayGone: 被采集的屏已经不在了。这时系统给什么错的都有，甚至说是「人停的」，当真的话拔一次线就再也没有画面。
    init(_ error: any Error, isDisplayGone: Bool) {
        switch (error as? SCStreamError)?.code {
        case .userDeclined, .missingEntitlements: self = .denied
        case _ where isDisplayGone: self = .noDisplay
        case .userStopped: self = .stoppedByPerson
        default: self = .other
        }
    }
}

/// 连着失败时越等越久。
struct RetryBackoff {
    private static let steps: [UInt64] = [250_000, 1_000_000, 2_000_000, 4_000_000, 8_000_000, 15_000_000]
    /// 连着失败这么多次，就不说「正在恢复」了：这个进程多半好不了了。
    static let maxFailures = steps.count
    private var used = 0

    mutating func next() -> UInt64 {
        defer { used += 1 }
        return Self.steps[min(used, Self.steps.count - 1)]
    }
}

/// 画面采集断了怎么恢复：什么时候重建、等多久、什么时候停手。时刻都由调用方传入，微秒。
///
/// 锁屏、换屏之后流可能不报错，却一直停在旧画面上，所以环境一变就重建，不等它出错。
struct CaptureRecovery {
    enum Step: Equatable {
        /// 丢掉手上的流和画面。它以后再来什么都不认。
        case discard
        /// 重新列出显示器，开一条新的流。
        case open
        case wakeDisplay
        /// 单独截一张图，和手上最后一帧比。
        case compare
        case report(CaptureState)
    }

    private enum Phase {
        case idle
        case waiting(until: UInt64)
        /// 等第一帧，到时候还没来就算失败。
        case opening(until: UInt64)
        case running(since: UInt64)
        case refused
    }

    /// 锁屏、熄屏、换布局的通知会接连来几条，等它们过去再建。
    private static let settling: UInt64 = 250_000
    private static let openLimit: UInt64 = 5_000_000
    /// 跑满这么久才算真的好了。
    private static let stable: UInt64 = 10_000_000
    private static let searchLimit: UInt64 = 3_000_000
    private static let checkInterval: UInt64 = 5_000_000
    private static let maxCheckInterval: UInt64 = 320_000_000
    private static let screenshotLimit: UInt64 = 1_500_000
    private static let doubtLimit: UInt64 = 500_000
    private static let updateLimit: UInt64 = 3_000_000

    private var phase = Phase.idle
    private var reported: CaptureState?
    private var backoff = RetryBackoff()
    private var failedRebuilds = 0
    /// 从什么时候起找不到要采集的屏。
    private var searchingSince: UInt64?

    /// 从什么时候起画面没有变过，核对过一次就重新算。
    private var stillSince: UInt64 = 0
    private var checkInterval = Self.checkInterval
    /// 正在核对：到这时还没有新画面，就是无声停住了。
    private var doubtedUntil: UInt64?
    private var updatingUntil: UInt64?

    var isRefused: Bool { if case .refused = phase { true } else { false } }
    var isRunning: Bool { if case .running = phase { true } else { false } }

    /// 到这时要调一次 `tick`。
    var wakeAt: UInt64? {
        switch phase {
        case .idle, .refused: nil
        case .waiting(let until), .opening(let until): until
        case .running: min(doubtedUntil ?? stillSince + checkInterval, updatingUntil ?? .max)
        }
    }

    /// 有人要求开始或重建。以前失败过多少次、是不是被拒绝过，都重新来。
    mutating func restart(at now: UInt64) -> [Step] {
        forgetFailures()
        searchingSince = nil
        checkInterval = Self.checkInterval
        phase = .opening(until: now + Self.openLimit)
        return [.discard] + report(.recovering) + [.open]
    }

    /// 锁屏、解锁、显示器睡眠唤醒或增减。
    mutating func environmentChanged(at now: UInt64) -> [Step] {
        var until = now + Self.settling
        switch phase {
        case .idle, .refused: return []
        // 已经在等了就不往后推，不然通知一直来就一直不建。
        case .waiting(let earlier): until = min(until, earlier)
        case .opening, .running: break
        }
        forgetFailures()
        checkInterval = Self.checkInterval
        phase = .waiting(until: until)
        // 正在找屏时接着找，不从头等：有的 Mac 一点亮就反复说醒了、睡了，那样永远报不出没有屏。
        return [.discard] + (searchingSince == nil ? report(.recovering) : [])
    }

    mutating func stop() -> [Step] {
        phase = .idle
        reported = nil
        return [.discard]
    }

    mutating func gotFrame(at now: UInt64) -> [Step] {
        stillSince = now
        doubtedUntil = nil
        guard case .opening = phase else { return [] }
        phase = .running(since: now)
        updatingUntil = nil
        searchingSince = nil
        return report(.running)
    }

    mutating func failed(_ failure: CaptureFailure, at now: UInt64) -> [Step] {
        var wasStable = false
        if case .running(let since) = phase { wasStable = now - since >= Self.stable }
        switch failure {
        case .denied:
            phase = .refused
            return [.discard] + report(.failed(.screenRecordingDenied))
        case .stoppedByPerson:
            phase = .refused
            return [.discard] + report(.stoppedByPerson)
        case .noDisplay:
            let since = searchingSince ?? now, isLost = now - since >= Self.searchLimit
            defer { searchingSince = since }
            phase = .waiting(until: now + (isLost ? 1_000_000 : 250_000))
            return [.discard] + (searchingSince == nil ? [.wakeDisplay] : []) + report(isLost ? .failed(.noDisplay) : .recovering)
        case .windowsMissing, .other:
            if wasStable { forgetFailures() } else { failedRebuilds += 1 }
            searchingSince = nil
            phase = .waiting(until: now + backoff.next())
            return [.discard] + report(failedRebuilds >= RetryBackoff.maxFailures ? .failed(.captureFailed) : .recovering)
        }
    }

    mutating func startedUpdate(at now: UInt64) { updatingUntil = now + Self.updateLimit }
    mutating func finishedUpdate() { updatingUntil = nil }

    /// 截图和最后一帧比完了。不一样时再等一会儿：时钟走字之类的变化，截图可能比流先看到。
    mutating func compared(isSame: Bool, at now: UInt64) {
        guard doubtedUntil != nil else { return }
        stillSince = now
        doubtedUntil = isSame ? nil : now + Self.doubtLimit
    }

    /// 以为停住了，重建后却还是原来那张画面。截图和流天生有差别时会这样，少查几次，别反复打断好好的画面。
    mutating func wasFalseAlarm() {
        forgetFailures()
        checkInterval = min(checkInterval * 2, Self.maxCheckInterval)
    }

    mutating func tick(at now: UInt64) -> [Step] {
        guard let wakeAt, now >= wakeAt else { return [] }
        switch phase {
        case .idle, .refused: return []
        case .waiting:
            phase = .opening(until: now + Self.openLimit)
            return [.open]
        case .opening: return failed(.other, at: now)
        case .running:
            guard doubtedUntil == nil, now < updatingUntil ?? .max else { return failed(.other, at: now) }
            doubtedUntil = now + Self.screenshotLimit
            return [.compare]
        }
    }

    private mutating func forgetFailures() {
        failedRebuilds = 0
        backoff = RetryBackoff()
    }

    private mutating func report(_ state: CaptureState) -> [Step] {
        guard state != reported else { return [] }
        reported = state
        return [.report(state)]
    }
}

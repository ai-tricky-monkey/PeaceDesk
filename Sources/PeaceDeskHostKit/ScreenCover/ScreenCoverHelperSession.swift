import CoreGraphics
import PeaceDeskCore
import PeaceDeskLink
import Foundation

/// 小进程里，把 `ScreenCoverGuard` 定下的每一步做出来。
///
/// `@unchecked Sendable`：`system` 之外的都只在 `queue` 上读写。
final class ScreenCoverHelperSession: @unchecked Sendable {
    struct System: Sendable {
        var now: @Sendable () -> UInt64 = LinkClock.now
        var onMain: @Sendable (_ work: @escaping @MainActor @Sendable () -> Void) -> Void = { MainRunLoop.perform($0) }
        /// 每块屏都盖上。换过窗口就返回现在用的这些。
        var placeWindows: @MainActor @Sendable () -> [CGWindowID]?
        /// 黑下来。返回是不是每块屏都盖着。
        var showWindows: @MainActor @Sendable () -> Bool
        /// 准备好拦截，还不挡。返回系统让不让拦。
        var prepareInputBlock: @Sendable (_ onTakeBack: @escaping @Sendable () -> Void) -> Bool
        var blockInput: @Sendable (Bool) -> Void
        var isInputBlocked: @Sendable () -> Bool
        /// 返回是否真的锁上了。
        var lockScreen: @Sendable () async -> Bool
        var isScreenLocked: @Sendable () -> Bool
        var isLockScreenDrawn: @Sendable () -> Bool
        /// 从现在起，这个进程最多再活这么久，微秒。
        var limitLife: @Sendable (UInt64) -> Void
        var reply: @Sendable (ScreenCoverReply) -> Void
        var killHost: @Sendable () -> Void
        var exit: @Sendable () -> Void
    }

    /// 决定要撤以后的硬上限。平时 `ScreenCoverGuard` 自己会按时撤，比它早一点。
    static let longestLeaving = ScreenCoverGuard.longestLeaving + 500_000
    /// `queue` 卡住了，什么都轮不到的时候，最多撑这么久。
    static let longestStuck = ScreenCoverGuard.longestSilence + ScreenCoverGuard.longestLeaving

    let queue = DispatchQueue(label: "peacedesk.cover.guard", qos: .userInteractive)
    private let system: System
    private var state: ScreenCoverGuard
    private(set) var alarm: CaptureAlarm?
    private var isLeaving = false

    init(system: System) {
        self.system = system
        state = ScreenCoverGuard(at: system.now())
        alarm = CaptureAlarm(queue: queue) { [weak self] in
            self?.step { $0.tick(at: $1, .init(isLocked: system.isScreenLocked, isInputBlocked: system.isInputBlocked, isLockScreenDrawn: system.isLockScreenDrawn)) }
        }
        screensChanged()
    }

    func handle(_ command: ScreenCoverCommand) { queue.async { [self] in step { $0.handle(command, isLocked: system.isScreenLocked, at: $1) } } }

    func screensChanged() { queue.async { [self] in step { state, _ in state.screensChanged() } } }

    /// 被控端没了，或者这台 Mac 要睡了。
    func lockThenLeave() {
        // `queue` 可能正卡着。
        system.limitLife(Self.longestLeaving)
        queue.async { [self] in step { $0.lockThenLeave(at: $1) } }
    }

    private func step(_ advance: (inout ScreenCoverGuard, _ now: UInt64) -> [ScreenCoverGuard.Step]) {
        for step in advance(&state, system.now()) { carryOut(step) }
        if !state.isLeaving {
            system.limitLife(Self.longestStuck)
        } else if !isLeaving {
            isLeaving = true
            system.limitLife(Self.longestLeaving)
        }
        alarm?.set(state.wakeAt, now: system.now())
    }

    private func carryOut(_ step: ScreenCoverGuard.Step) {
        switch step {
        // 主线程卡死的话窗口就管不了了。那样答不出来，被控端会来收拾。
        case .reply(.beat): system.onMain { [system] in system.reply(.beat) }
        case .reply(let reply): system.reply(reply)
        case .placeWindows: system.onMain { [self] in placeWindows() }
        case .show: show()
        case .blockInput(let blocks): system.blockInput(blocks)
        case .lock:
            Task { [self] in
                let isLocked = await system.lockScreen()
                queue.async { [self] in self.step { $0.lockFinished(isLocked, at: $1) } }
            }
        case .killHost: system.killHost()
        case .exit: system.exit()
        }
    }

    @MainActor private func placeWindows() {
        if let windows = system.placeWindows() { system.reply(.placed(windows)) }
    }

    /// 键鼠挡不住就别黑：那样人看不见，却还能乱按。
    private func show() {
        guard system.prepareInputBlock({ [self] in queue.async { [self] in step { $0.takeBack(at: $1) } } }) else { return showed(.inputNotBlocked) }
        system.onMain { [self] in
            placeWindows()
            showed(system.showWindows() ? nil : .interrupted)
        }
    }

    private func showed(_ problem: ScreenCoverFailure?) {
        queue.async { [self] in step { $0.showed(problem, isLocked: system.isScreenLocked(), at: $1) } }
    }
}

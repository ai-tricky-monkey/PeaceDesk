import CoreGraphics
import PeaceDeskCore
import PeaceDeskLink
import Foundation
import os

/// 遮住这台 Mac 的屏幕、挡住它的键盘鼠标，远程照常看、照常用。
///
/// 黑窗口和拦截都在单独的小进程里（`ScreenCoverHelper`），这里管它的起止，次序在 `ScreenCoverSequence`。
/// 整个应用只有一份，不跟着某一次会话走：换一台主控端来接替，黑幕接着用，桌面不会露出来。
///
/// `@unchecked Sendable`：`system` 之外的都只在 `queue` 上读写。
public final class ScreenCoverKeeper: @unchecked Sendable {
    struct System: Sendable {
        var now: @Sendable () -> UInt64 = LinkClock.now
        var readPasswordSetting: @Sendable () async -> PasswordAfterLock
        var launchHelper: @Sendable (_ onEvent: @escaping @Sendable (ScreenCoverChildEvent) -> Void) throws -> ScreenCoverChild
        /// 画面里不要这些窗口，可能很久才有结果。
        var exclude: @Sendable (_ windows: Set<CGWindowID>, _ completion: @escaping @Sendable (_ isDone: Bool) -> Void) -> Void
        var suppressLocalKeyboard: @Sendable (Bool) -> Void
        /// 返回是否真的锁上了。
        var lockScreen: @Sendable () async -> Bool
        var isScreenLocked: @Sendable () -> Bool
        /// 远程最近一次按回车或点鼠标的时刻。
        var confirmedAt: @Sendable () -> UInt64
    }

    private static let log = Logger(subsystem: "peacedesk", category: "cover")

    let queue = DispatchQueue(label: "peacedesk.cover.keeper", qos: .userInitiated)
    private let system: System
    private var sequence = ScreenCoverSequence()
    private(set) var alarm: CaptureAlarm?
    private var child: ScreenCoverChild?
    /// 每启动一个小进程就加一，前一个迟到的话不算数。
    private var round = 0
    private var reporter: @Sendable (ScreenCoverState, _ lockFailed: Bool) -> Void = { _, _ in }
    /// 断线以后会话不在了，这里还要准时。
    private var lowLatency: LowLatencyActivity?

    public convenience init(exclusion: CaptureExclusion, injector: InputInjector, screenLock: ScreenLock) {
        self.init(system: System(
            readPasswordSetting: { await PasswordAfterLock.read() },
            launchHelper: { onEvent in
                guard let executable = Bundle.main.executableURL else { throw CocoaError(.executableNotLoadable) }
                return try ScreenCoverProcess.launch(executable: executable, arguments: [ScreenCoverHelper.argument], onEvent: onEvent)
            },
            exclude: { exclusion.exclude($0, $1) }, suppressLocalKeyboard: { injector.suppressLocalKeyboard($0) },
            lockScreen: { if case .failed = await screenLock.lock() { false } else { true } }, isScreenLocked: { screenLock.isLocked },
            confirmedAt: { injector.confirmedAt }))
        exclusion.onLost { [weak self] in self?.captureLostWindows() }
    }

    init(system: System) {
        self.system = system
        alarm = CaptureAlarm(queue: queue) { [weak self] in
            guard let self else { return }
            step { $0.tick(at: $1, isLocked: system.isScreenLocked, confirmedAt: system.confirmedAt) }
        }
    }

    /// 从现在起，屏幕遮没遮住都告诉它，先说一次现在的。正在遮、正在撤的，有了结果再说。
    ///
    /// `lockFailed`：黑幕自己撤了，屏却没锁上，桌面敞着。
    public func report(to reporter: @escaping @Sendable (_ state: ScreenCoverState, _ lockFailed: Bool) -> Void) {
        queue.async { [self] in
            self.reporter = reporter
            if sequence.isCovering { reporter(.on, false) } else if sequence.isIdle { reporter(.off, false) }
        }
    }

    /// 遮上要一秒左右，成没成都从 `report` 里说。
    public func cover() { queue.async { [self] in step { $0.cover(at: $1) } } }

    /// 撤掉，不锁屏。要锁的话先锁好再调，锁屏界面画出来以后才会撤。
    public func uncover() { queue.async { [self] in step { $0.uncover(at: $1) } } }

    /// 主控端多久没有动静了，微秒。遮着的时候要一直说：满十秒就锁屏撤掉，一直没人来说也一样。
    public func controllerHasBeenSilent(for silence: UInt64) {
        queue.async { [self] in
            step {
                $0.controllerSpoke(at: $1 - min(silence, $1))
                return []
            }
        }
    }

    /// 遮着，或者正要遮上。
    public var isWanted: Bool {
        get async { await withCheckedContinuation { answer in queue.async { [self] in answer.resume(returning: sequence.isWanted) } } }
    }

    /// 重新开始采集时找不到黑窗口，画面里只剩一片黑。
    func captureLostWindows() { queue.async { [self] in step { $0.captureLostWindows(at: $1) } } }

    private func step(_ advance: (inout ScreenCoverSequence, _ now: UInt64) -> [ScreenCoverSequence.Step]) {
        for step in advance(&sequence, system.now()) { carryOut(step) }
        if sequence.isIdle { lowLatency = nil } else if lowLatency == nil { lowLatency = LowLatencyActivity(reason: String(localized: "遮着屏幕")) }
        alarm?.set(sequence.wakeAt, now: system.now())
    }

    private func carryOut(_ step: ScreenCoverSequence.Step) {
        if step != .send(.beat) { Self.log.notice("\(String(describing: step), privacy: .public)") }
        switch step {
        case .checkPassword:
            Task { [self] in
                let password = await system.readPasswordSetting()
                queue.async { [self] in self.step { $0.passwordChecked(password, at: $1) } }
            }
        case .launchHelper: launchHelper()
        case .send(let command): child?.send(command)
        case .killHelper:
            child?.kill()
            child = nil
        case .exclude(let windows):
            system.exclude(windows) { [weak self] isDone in
                self?.queue.async { [weak self] in self?.step { $0.excluded(windows, isDone: isDone, at: $1) } }
            }
        case .suppressLocalKeyboard(let suppresses): system.suppressLocalKeyboard(suppresses)
        case .lock:
            Task { [self] in
                let isLocked = await system.lockScreen()
                queue.async { [self] in self.step { $0.lockFinished(isLocked, at: $1) } }
            }
        case .report(let state, let lockFailed): reporter(state, lockFailed)
        }
    }

    private func launchHelper() {
        round += 1
        child = try? system.launchHelper { [weak self, round] event in
            self?.queue.async { [weak self] in
                guard let self, round == self.round else { return }
                switch event {
                case .reply(let reply): step { $0.heard(reply, at: $1) }
                case .exited:
                    child = nil
                    step { $0.helperExited(at: $1) }
                }
            }
        }
        if child == nil { queue.async { [self] in step { $0.helperExited(at: $1) } } }
    }
}

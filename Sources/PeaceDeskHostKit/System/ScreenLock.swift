import CoreGraphics
import PeaceDeskCore
import Foundation
import IOKit
import Synchronization

/// 锁屏，并核对真的锁上了。
///
/// 没找到公开的锁屏接口，只能几种办法轮着来；哪种都不看它自己报没报成功，只看系统最后的状态。
public final class ScreenLock: Sendable {
    /// 按这个顺序试。
    public enum Method: CaseIterable, Equatable, Sendable {
        /// login.framework 的私有接口。
        case systemCall
        /// 合成 ⌃⌘Q。前台应用卡死或自己占用了这个快捷键时不管用。
        case shortcut
        /// 让显示器睡眠。只有系统设置里要求立即输密码时才会跟着锁。
        case displaySleep
    }

    public enum Outcome: Equatable, Sendable {
        case alreadyLocked
        case locked(by: Method)
        /// 都没锁上，桌面还敞着，要让人看见。
        ///
        /// `isAwaitingPasswordDelay`：系统已经开始锁，但「屏幕保护程序启动或显示器关闭后需要密码」没有设成「立即」，还得再等。
        case failed(isAwaitingPasswordDelay: Bool)
    }

    public enum State: Equatable, Sendable {
        case unlocked, locked
        /// 切到了登录窗口或别的用户，这个会话不在屏幕上，回来要输密码。
        case loginWindow
    }

    struct Console: Equatable, Sendable {
        /// IORegistry 根节点的 IOConsoleLocked，唯一可信的一个。读不到是 nil，不能当成锁上了。
        var isLocked: Bool?
        /// 会话字典的 CGSSessionScreenIsLocked。设了延迟要密码时会提前变真，只用来解释为什么没锁上。
        var isMarkedLocked: Bool
        var isOnScreen: Bool
    }

    struct System: Sendable {
        var readConsole: @Sendable () -> Console
        /// 这个系统版本里没有这个接口时是 nil。
        var lockImmediately: (@Sendable () -> Void)?
        var sleepDisplay: @Sendable () async -> Void
        /// 返回用来停止的闭包。
        var observeChanges: @Sendable (_ onChange: @escaping @Sendable () -> Void) -> @Sendable () -> Void
    }

    private let system: System
    /// 一种办法给它多久、隔多久核对一次。
    private let verifyWithin: Duration
    private let pollInterval: Duration
    /// 常驻期间隔多久看一眼状态，系统通知漏掉时靠它。
    private let watchInterval: Duration
    private let press: @Sendable (InputEvent) -> Void
    private let running = Mutex<Task<Outcome, Never>?>(nil)

    /// `press` 把一次按键投递给系统，只在需要合成 ⌃⌘Q 时用到，可能在任何线程上调用。
    public convenience init(press: @escaping @Sendable (InputEvent) -> Void) {
        self.init(system: .live, verifyWithin: .seconds(2), pollInterval: .milliseconds(50), watchInterval: .seconds(1), press: press)
    }

    init(system: System, verifyWithin: Duration, pollInterval: Duration, watchInterval: Duration, press: @escaping @Sendable (InputEvent) -> Void) {
        self.system = system
        self.verifyWithin = verifyWithin
        self.pollInterval = pollInterval
        self.watchInterval = watchInterval
        self.press = press
    }

    public var state: State {
        let console = system.readConsole()
        guard console.isOnScreen else { return .loginWindow }
        return console.isLocked == true ? .locked : .unlocked
    }

    /// 不输密码就看不到桌面。
    public var isLocked: Bool { state != .unlocked }

    /// 私有接口还在不在，自检用。
    public static var isSystemCallAvailable: Bool { System.lockScreenImmediate != nil }

    /// 最多约 6 秒。调用方被取消也会做完；几处同时要求锁屏时只做一次。
    public func lock() async -> Outcome {
        let task = running.withLock { running in
            if let running { return running }
            let task = Task {
                let outcome = await lockByEveryMeans()
                self.running.withLock { $0 = nil }
                return outcome
            }
            running = task
            return task
        }
        return await task.value
    }

    private func lockByEveryMeans() async -> Outcome {
        guard !isLocked else { return .alreadyLocked }
        for method in Method.allCases {
            guard attempt(method) else { continue }
            if await becomesLocked() { return .locked(by: method) }
        }
        return .failed(isAwaitingPasswordDelay: system.readConsole().isMarkedLocked)
    }

    /// 放到别的线程上做，不等它返回：私有接口万一卡住，照样能换下一种。
    private func attempt(_ method: Method) -> Bool {
        switch method {
        case .systemCall:
            guard let lockImmediately = system.lockImmediately else { return false }
            DispatchQueue.global(qos: .userInitiated).async(execute: lockImmediately)
        case .shortcut:
            DispatchQueue.global(qos: .userInitiated).async { [press] in SystemShortcut.lockScreen.events.forEach(press) }
        case .displaySleep:
            Task { [system] in await system.sleepDisplay() }
        }
        return true
    }

    private func becomesLocked() async -> Bool {
        let deadline = ContinuousClock.now + verifyWithin
        while !isLocked {
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: pollInterval)
        }
        return true
    }

    /// 先给出当前状态，之后变一次给一次。系统通知只用来提醒早点去看，状态一律自己读。
    public func stateChanges() -> AsyncStream<State> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let last = Mutex<State?>(nil)
            let check: @Sendable () -> Void = { [self] in
                // 读和报都在锁里：两个线程同时来看，也不会把旧状态报在新状态后面。
                last.withLock {
                    let current = state
                    guard $0 != current else { return }
                    $0 = current
                    continuation.yield(current)
                }
            }
            let stopObserving = system.observeChanges(check)
            let polling = Task { [watchInterval] in
                while !Task.isCancelled {
                    check()
                    try? await Task.sleep(for: watchInterval)
                }
            }
            continuation.onTermination = { _ in
                polling.cancel()
                stopObserving()
            }
        }
    }
}

extension ScreenLock.System {
    static let live = Self(
        readConsole: readConsole,
        lockImmediately: lockScreenImmediate.map { lock in { @Sendable in _ = lock() } },
        sleepDisplay: { _ = await SystemCommand.run("/usr/bin/pmset", ["displaysleepnow"]) },
        observeChanges: { observeDistributed([Notification.Name("com.apple.screenIsLocked"), Notification.Name("com.apple.screenIsUnlocked")], $0) }
    )

    /// 运行时查找：哪天系统升级把它删了，应用照样能启动，换别的办法锁。
    static let lockScreenImmediate: (@Sendable @convention(c) () -> Int32)? = {
        guard let library = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login", RTLD_LAZY),
              let symbol = dlsym(library, "SACLockScreenImmediate") else { return nil }
        return unsafeBitCast(symbol, to: (@Sendable @convention(c) () -> Int32).self)
    }()

    static func isConsoleLocked() -> Bool? {
        let root = IORegistryGetRootEntry(kIOMainPortDefault)
        defer { IOObjectRelease(root) }
        return IORegistryEntryCreateCFProperty(root, "IOConsoleLocked" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Bool
    }

    private static func readConsole() -> ScreenLock.Console {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any] ?? [:]
        // 会话字典拿不到时按「在屏幕上」算：宁可多锁一次，也不能漏掉。
        return ScreenLock.Console(isLocked: isConsoleLocked(), isMarkedLocked: session["CGSSessionScreenIsLocked"] as? Bool ?? false,
                                  isOnScreen: session["kCGSSessionOnConsoleKey"] as? Bool ?? true)
    }

    private final class DistributedObserver: NSObject, Sendable {
        let onChange: @Sendable () -> Void
        init(_ onChange: @escaping @Sendable () -> Void) { self.onChange = onChange }
        @objc func changed(_ notification: Notification) { onChange() }
    }

    /// 系统在主线程的 RunLoop 上投递。
    static func observeDistributed(_ names: [Notification.Name], _ onChange: @escaping @Sendable () -> Void) -> @Sendable () -> Void {
        let observer = DistributedObserver(onChange), center = DistributedNotificationCenter.default()
        for name in names {
            // 菜单栏应用从不在前台，默认的投递方式会把通知压到切回前台才给。
            center.addObserver(observer, selector: #selector(DistributedObserver.changed), name: name, object: nil, suspensionBehavior: .deliverImmediately)
        }
        return { DistributedNotificationCenter.default().removeObserver(observer) }
    }
}

import AppKit
import Synchronization

/// 会让画面作废的系统通知。都要靠主线程的 RunLoop 投递。
enum ScreenChanges {
    private static let displayObservers = Mutex<[UUID: @Sendable () -> Void]>([:])
    /// 整个进程只注册一次，也不注销：回调里没有办法安全地持有对象。
    private static let registration = CGDisplayRegisterReconfigurationCallback({ _, flags, _ in ScreenChanges.displaysChanged(flags) }, nil)

    static func displaysChanged(_ flags: CGDisplayChangeSummaryFlags) {
        // 真正改变之前也会来一次，那时看到的还是旧的。
        guard !flags.contains(.beginConfigurationFlag) else { return }
        displayObservers.withLock { Array($0.values) }.forEach { $0() }
    }

    /// 显示器增减、换分辨率、睡眠唤醒。返回用来停止的闭包。
    static func observeDisplays(_ onChange: @escaping @Sendable () -> Void) -> @Sendable () -> Void {
        // 回调送到处理事件的那个线程，在主线程上注册最稳妥。
        DispatchQueue.main.async { _ = registration }
        let id = UUID()
        displayObservers.withLock { $0[id] = onChange }
        let stopWorkspace = observeWorkspace([NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification], onChange)
        return {
            displayObservers.withLock { $0[id] = nil }
            stopWorkspace()
        }
    }

    /// 再加上锁屏、解锁和切换用户。
    static func observe(_ onChange: @escaping @Sendable () -> Void) -> @Sendable () -> Void {
        let stops = [observeDisplays(onChange), observeLock(onChange),
                     observeWorkspace([NSWorkspace.sessionDidBecomeActiveNotification, NSWorkspace.sessionDidResignActiveNotification], onChange)]
        return { stops.forEach { $0() } }
    }

    private static func observeWorkspace(_ names: [Notification.Name], _ onChange: @escaping @Sendable () -> Void) -> @Sendable () -> Void {
        let center = NSWorkspace.shared.notificationCenter
        // 令牌只用来注销，不会被别的线程改。
        nonisolated(unsafe) let tokens = names.map { center.addObserver(forName: $0, object: nil, queue: nil) { _ in onChange() } }
        return { tokens.forEach(NSWorkspace.shared.notificationCenter.removeObserver) }
    }

    private final class LockObserver: NSObject, Sendable {
        private let onChange: @Sendable () -> Void
        init(_ onChange: @escaping @Sendable () -> Void) { self.onChange = onChange }
        @objc func changed(_ notification: Notification) { onChange() }
    }

    private static func observeLock(_ onChange: @escaping @Sendable () -> Void) -> @Sendable () -> Void {
        let observer = LockObserver(onChange)
        for name in ["com.apple.screenIsLocked", "com.apple.screenIsUnlocked"] {
            // 菜单栏应用从不在前台，默认的投递方式会把通知压到切回前台才给。
            DistributedNotificationCenter.default().addObserver(observer, selector: #selector(LockObserver.changed), name: Notification.Name(name), object: nil,
                                                                suspensionBehavior: .deliverImmediately)
        }
        return { DistributedNotificationCenter.default().removeObserver(observer) }
    }
}

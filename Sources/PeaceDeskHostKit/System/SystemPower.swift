import PeaceDeskCore
import Foundation
import IOKit.pwr_mgt
import Synchronization

/// 关屏、睡眠、重启、关机。
///
/// 重启和关机走 login.framework 的私有接口，和锁屏用的是同一个框架：不要 root，也不弹授权。它总说自己成功了，走到哪一步只看系统的通知。
struct SystemPower: Sendable {
    struct System: Sendable {
        /// 请 loginwindow 开始重启或关机。可能卡住，要在后台线程上调用。
        var startLogout: @Sendable (_ type: Int32) -> Void
        /// 返回用来停止的闭包。
        var observeLogout: @Sendable (_ onProgress: @escaping @Sendable (PowerProgress) -> Void) -> @Sendable () -> Void
        /// 返回系统答没答应。
        var sleep: @Sendable () -> Bool
        var sleepDisplay: @Sendable () async -> Bool
    }

    let system: System
    /// 过这么久系统还一点动静都没有，就当没成功。
    var untilFailed = Duration.seconds(5)
    /// 睡下去网就断了，先留点时间让主控端听到。
    var untilHeard = Duration.milliseconds(500)

    /// 边做边报。不听了就不再报，但已经开始的不会停。
    func carryOut(_ command: PowerCommand) -> AsyncStream<PowerProgress> {
        let (progress, report) = AsyncStream<PowerProgress>.makeStream()
        switch command {
        case .sleepDisplay:
            Task {
                report.yield(await system.sleepDisplay() ? .started : .failed)
                report.finish()
            }
        case .sleep:
            Task {
                report.yield(.committed)
                try? await Task.sleep(for: untilHeard)
                if !system.sleep() { report.yield(.failed) }
                report.finish()
            }
        // loginwindow 自己的编号。1 是注销，不做：注销以后 PeaceDeskHost 也退了，就再也连不上。
        case .restart: logOut(type: 2, report)
        case .shutDown: logOut(type: 3, report)
        }
        return progress
    }

    private func logOut(type: Int32, _ report: AsyncStream<PowerProgress>.Continuation) {
        let isSilent = Mutex(true)
        let stopObserving = system.observeLogout { progress in
            isSilent.withLock { $0 = false }
            report.yield(progress)
            // 取消了，或者停不下来了，后面都没有可报的。
            if progress == .cancelled || progress == .committed { report.finish() }
        }
        let waiting = Task {
            try await Task.sleep(for: untilFailed)
            // 还接着听：只是慢的话，之后的「开始了」会把它纠正过来。
            if isSilent.withLock({ $0 }) { report.yield(.failed) }
        }
        report.onTermination = { _ in
            waiting.cancel()
            stopObserving()
        }
        DispatchQueue.global(qos: .userInitiated).async { system.startLogout(type) }
    }
}

extension SystemPower {
    /// 运行时查找。哪天系统升级把这个接口删了就是 nil，主控端也就看不到这些按钮。
    static let live: SystemPower? = {
        typealias StartLogout = @Sendable @convention(c) (_ type: Int32, _ subType: Int32, _ asksFirst: CBool, _ reopensWindows: Int32) -> Int32
        guard let library = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login", RTLD_LAZY),
              let symbol = dlsym(library, "SACLOStartLogout") else { return nil }
        let startLogout = unsafeBitCast(symbol, to: StartLogout.self)
        return SystemPower(system: System(
            // 主控端已经问过了，不再弹系统的确认框。重新登录后开不开原来的窗口，照那台 Mac 自己的设置。
            startLogout: { _ = startLogout($0, 0, false, 0) },
            observeLogout: { onProgress in
                let stops = signals.map { signal in ScreenLock.System.observeDistributed([Notification.Name("com.apple.\(signal.name)")]) { onProgress(signal.progress) } }
                return { stops.forEach { $0() } }
            },
            sleep: {
                let port = IOPMFindPowerManagement(mach_port_t(MACH_PORT_NULL))
                guard port != 0 else { return false }
                defer { IOServiceClose(port) }
                return IOPMSleepSystem(port) == kIOReturnSuccess
            },
            sleepDisplay: { await SystemCommand.run("/usr/bin/pmset", ["displaysleepnow"]).exitCode == 0 }
        ))
    }()

    private static let signals: [(name: String, progress: PowerProgress)] = [
        ("logoutInitiated", .started), ("restartInitiated", .started), ("shutdownInitiated", .started), ("logoutContinued", .started),
        // 有应用拦下来了，多半在问要不要保存。
        ("logoutInterrupted", .waitingForApps), ("logoutCancelled", .cancelled), ("pointOfNoReturn", .committed),
    ]
}

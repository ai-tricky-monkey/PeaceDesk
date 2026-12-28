import AppKit
import PeaceDeskCore
import PeaceDeskLink

/// 被控端把自己放进「应用程序」时，怎么停下旧的、怎么打开新的。
enum HostMover {
    /// - Parameter folder: 被控端放数据的地方。单实例锁在里面，有没有人占着就是跑没跑起来。
    static func live(folder: URL) -> AppMover {
        let lock = folder.appending(path: "lock")
        return AppMover(
            to: URL(filePath: InstallLocation.bundlePath),
            stop: {
                try await HostLaunchAgent().stop()
                // 直接打开的那一份不归 launchd 管，要单独请它退出。
                NSRunningApplication.runningApplications(withBundleIdentifier: HostLaunchAgent.label).filter { $0.bundleURL?.path == InstallLocation.bundlePath }.forEach { $0.terminate() }
                guard try await SingleInstance.acquire(at: lock, waitingUpTo: .seconds(10)) != nil else { throw AppMover.Failure(String(localized: "正在运行的那一份停不下来。")) }
            },
            open: {
                WindowRequest.post(in: folder)
                try await AgentStarter.live.start()
                for _ in 0..<150 {
                    if try SingleInstance.acquire(at: lock) == nil { return }
                    try await Task.sleep(for: .milliseconds(200))
                }
                throw AppMover.Failure(String(localized: "放好了，但是打不开它。"))
            })
    }
}

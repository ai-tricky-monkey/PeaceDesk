import IOKit.pwr_mgt
import PeaceDeskCore
import Synchronization

/// 让被控端一直连得上，会话期间屏幕不熄。
///
/// 挡不住合盖、低电量和手动睡眠。进程退出或崩溃时系统会自己收回这些声明，不会有残留。
public final class PowerKeeper: Sendable {
    /// 点亮屏幕时报哪种活动。先用 remote；真机上点不亮再换 local（uulan 和 airhand 用的都是它），代价是系统会以为有人坐在机器前。
    public enum UserPresence: Sendable { case remote, local }

    struct System: Sendable {
        var hold: @Sendable (_ type: String, _ reason: String) -> IOPMAssertionID?
        var declareUserActivity: @Sendable (_ type: IOPMUserActiveType, _ previous: IOPMAssertionID?) -> IOPMAssertionID?
        var release: @Sendable (IOPMAssertionID) -> Void
    }

    private struct Held {
        var systemAwake: IOPMAssertionID?
        var displayAwake: IOPMAssertionID?
        var remoteClient: IOPMAssertionID?
        var userActivity: IOPMAssertionID?
    }

    private let system: System
    private let held = Mutex(Held())

    public convenience init() { self.init(system: .live) }

    init(system: System) { self.system = system }

    deinit { releaseAll() }

    /// 接受连接期间一直持有：系统闲置睡眠后就连不上了。不管屏幕，让它照常熄灭和锁屏。
    @discardableResult
    public func keepSystemAwake() -> Bool {
        held.withLock {
            $0.systemAwake = $0.systemAwake ?? system.hold(kIOPMAssertPreventUserIdleSystemSleep, String(localized: "PeaceDeskHost 等待远程连接"))
            return $0.systemAwake != nil
        }
    }

    public func allowSystemSleep() { held.withLock { release(&$0.systemAwake) } }

    /// 只防止屏幕熄灭，点不亮已经熄掉的屏幕，那要再调 `wakeDisplay`。
    @discardableResult
    public func sessionStarted() -> Bool {
        held.withLock {
            $0.displayAwake = $0.displayAwake ?? system.hold(kIOPMAssertPreventUserIdleDisplaySleep, String(localized: "PeaceDeskHost 远程会话进行中"))
            // 主控端可能是趁机器暗醒的几十秒连进来的。那时防闲置睡眠的声明不起作用，没有这一条，刚连上就又睡过去了。
            $0.remoteClient = $0.remoteClient ?? system.hold(kIOPMAssertNetworkClientActive, String(localized: "PeaceDeskHost 有主控端连着"))
            return $0.displayAwake != nil
        }
    }

    public func sessionEnded() {
        held.withLock {
            release(&$0.displayAwake)
            release(&$0.remoteClient)
            // 显示器设成「永不关闭」时，用户活动这条声明不会自己过期。
            release(&$0.userActivity)
        }
    }

    /// 点亮屏幕，锁屏界面也一样。每次都要问一趟系统服务，别放进每个键鼠事件里。
    @discardableResult
    public func wakeDisplay(as presence: UserPresence = .remote) -> Bool {
        held.withLock {
            let type = presence == .remote ? kIOPMUserActiveRemote : kIOPMUserActiveLocal
            guard let id = system.declareUserActivity(type, $0.userActivity) else { return false }
            $0.userActivity = id
            return true
        }
    }

    public func releaseAll() {
        held.withLock {
            release(&$0.systemAwake)
            release(&$0.displayAwake)
            release(&$0.remoteClient)
            release(&$0.userActivity)
        }
    }

    private func release(_ id: inout IOPMAssertionID?) {
        if let held = id { system.release(held) }
        id = nil
    }
}

extension PowerKeeper.System {
    static let live = Self(
        hold: { type, reason in
            var id = IOPMAssertionID(kIOPMNullAssertionID)
            let status = IOPMAssertionCreateWithName(type as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn), reason as CFString, &id)
            return status == kIOReturnSuccess ? id : nil
        },
        declareUserActivity: { type, previous in
            var id = previous ?? IOPMAssertionID(kIOPMNullAssertionID)
            return IOPMAssertionDeclareUserActivity(String(localized: "PeaceDeskHost 点亮屏幕") as CFString, type, &id) == kIOReturnSuccess ? id : nil
        },
        release: { IOPMAssertionRelease($0) }
    )
}

import PeaceDeskCore
import Observation

/// 替人解锁走到了哪一步，要不要问人什么。界面照着它画，密码本身绝不放在这里。
@MainActor @Observable final class UnlockModel {
    enum Stage: Equatable {
        /// 什么都没做，或者指纹框开着、等人按。
        case idle
        /// 密码发过去了，等那台 Mac 说结果。
        case unlocking
        case failed(Failure)
    }

    enum Failure: Hashable {
        /// 不对。以前用它解开过，多半是那台 Mac 的密码改了。
        case rejected
        /// 不对，也从来没解开过，多半是存的时候就打错了。
        case neverWorked
        case notReady
        case interrupted
        /// 那台 Mac 一直没说结果。
        case noAnswer
        /// 封着的密码打不开。
        case unreadable
    }

    /// 人自己输密码解开以后，问他一句。
    enum Question: Hashable { case remember, update }

    /// 「记住密码」的小窗走到了哪一步。
    enum Entry: Equatable {
        /// 等人输。上次没存成的话，`problem` 说为什么。
        case typing(problem: String? = nil)
        /// 正在用它解一次锁。
        case checking
        /// 这次锁屏不能再试了，只能关掉。
        case stopped(String)
    }

    /// 那台 Mac 上是哪个账号。还不知道就没法记。
    var userName: String?
    /// 存着这个账号的密码。
    var hasPassword = false
    /// 那台 Mac 说它不对，先停用。
    var wasRejected = false
    var stage = Stage.idle
    var question: Question?
    /// 小窗没开着时是 nil。
    var entry: Entry?
    var perform: (UnlockAction) -> Void = { _ in }
}

extension RemoteSessionModel {
    /// 那台 Mac 现在能不能替人打密码。「辅助功能」授权会中途被收走。
    var hostCanTypePassword: Bool { phase == .connected && abilities.contains(.unlock) && !problems.contains(.accessibilityDenied) }
}

/// 人在界面上点的。
enum UnlockAction {
    case unlock
    /// 打开「记住密码」的小窗。
    case startRemembering
    case remember(HostPassword)
    case stopRemembering
    case forget
    /// 问要不要记住、要不要更新，他说不要。
    case declineQuestion
    /// 问的那一句摆出来，够他读完一遍了。
    case questionWasRead
}

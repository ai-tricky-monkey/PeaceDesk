import PeaceDeskCore
import PeaceDeskLink
import Foundation
import Observation

/// 被控端界面看到的一切。只有状态，没有逻辑：真正的动作由 `perform` 接到应用里，截图和测试时可以为空。
@MainActor @Observable public final class HostModel {
    public var hostName: String
    /// `hw.model`，画这台 Mac 的样子用。
    public var macModel = MacModel.current
    public var version: String?
    /// 有没有新版。直接编出来就跑的没有版本号，没法比，是 nil。
    public var updates: UpdateWatch?
    /// 别的 Mac 可以照着填的本机地址，局域网在前。
    public var addresses: [String] = []
    /// 正在监听。人点过「停止接受连接」后为 false，只能在本机恢复。
    public var isAccepting = true
    /// 想监听却没成功的原因，会一直重试。
    public var listeningFailure: String?
    public var controller: ActiveController?
    public var pairing: HostPairing = .closed
    public var devices: [PairedDevice] = []
    /// 它们开的、还在这台 Mac 上跑着的终端。
    public var terminals: [RunningTerminal] = []
    /// 现在存在的问题，和另一台 Mac 上看到的一样。
    public var problems: [HostProblem] = []
    /// 控制键鼠的授权给了，但只放行了几个应用。`problems` 里照样有它。
    public var controlsOnlyChosenApps = false
    /// 授权在每个版本里叫什么、怎么给，都不一样。
    public var systemVersion = ProcessInfo.processInfo.operatingSystemVersion

    public var locksWhenDisconnected = true
    /// 这台 Mac 锁屏以后，从外面看不看得到画面。还没试过是 nil。
    public var isBlankWhenLocked: Bool?
    public var startsAtLogin = true
    public var installation: HostInstallation = .ready
    public var move = HostMove()

    /// 从来没有配对成功过，窗口里只有第一次设置。
    public var isFirstSetup = false
    public var pictureTrial = PictureTrial.notTried
    /// 没查出来，或者还没问过，是 nil。
    public var isLocalNetworkAllowed: Bool?
    public var folderAccess = FolderAccess.notAsked

    public var checks: [HostCheck] = []
    public var probe: ProbeProgress = .notRun
    /// 打开那一页时才读，没读过是 nil。
    var connectionHistory: ConnectionHistory?

    public var perform: (HostAction) -> Void

    public init(hostName: String, perform: @escaping (HostAction) -> Void = { _ in }) {
        self.hostName = hostName
        self.perform = perform
    }
}

public enum HostAction: Equatable, Sendable {
    case openPairing
    case answerPairing(matches: Bool)
    case closePairing
    /// 断开当前这一次。那边的人还能再连，但要重新点「连接」。
    case disconnectController
    /// 断开并停止监听，只能在本机恢复。
    case stopAccepting
    case resumeAccepting
    /// 取消配对：同时断开、删掉它的终端公钥、结束它开的终端。
    case removeDevice(DeviceID)
    /// 看看那些 Mac 开的终端还有哪些在跑。
    case lookForTerminals
    /// 把那台 Mac 开的终端接到这台的「终端」里。
    case continueTerminal(RunningTerminal)
    case setLocksWhenDisconnected(Bool)
    /// 知道锁屏后看不到画面，还是要锁。
    case keepLocking
    case setStartsAtLogin(Bool)
    /// 触发系统授权框，并打开对应的设置页。
    case requestPermission(HostPermission)
    /// 只触发系统的提问，不打开设置页。系统只问第一次。
    case askForLocalNetwork
    /// 桌面、文稿、下载，系统各问一次。
    case askForFolders
    /// 真的取一帧。
    case takePicture
    case openSettings(SystemSettingsPage)
    case openWebPage(WebPage)
    /// 这一页要在另一台 Mac 上打开。
    case sendAddressByAirDrop(WebPage)
    case copy(String)
    case lockScreen
    case refreshChecks
    case runProbe
    case cancelProbe
    case exportReport
    case refreshConnectionHistory
    case clearConnectionHistory
    case moveToApplications
    case showApplicationsFolder
    /// 退出再打开。
    case reopen
    /// 取消所有配对，把自己放的东西都删掉，应用进废纸篓。
    case uninstall
    case quit
}

public enum HostPermission: CaseIterable, Equatable, Sendable { case screenRecording, accessibility, localNetwork }

/// 正在控制这台 Mac 的那一台。
public struct ActiveController: Equatable, Sendable {
    public var name: String
    public var address: String
    public var since: Date
    public init(name: String, address: String, since: Date) {
        self.name = name
        self.address = address
        self.since = since
    }
}

public enum HostPairing: Equatable, Sendable {
    case closed
    /// 窗口开着，等另一台 Mac 连进来。
    case waiting(until: Date)
    /// 等满两分钟，没有 Mac 连进来。什么都没坏，再等一次就行，所以不算在「没有配对成功」里。
    case nobodyCame
    /// 两台屏幕上应该是同一个数字。
    case comparing(code: String, deviceName: String)
    /// 本机点了一致，等那边也点。
    case waitingForOther(deviceName: String)
    case paired(deviceName: String)
    case failed(reason: String)

    /// 配到一半，打断了要从头来。结果出来以后，那一页可能没人关，一直摆着。
    var isUnderway: Bool {
        switch self {
        case .waiting, .comparing, .waitingForOther: true
        case .closed, .nobodyCame, .paired, .failed: false
        }
    }
}

public struct PairedDevice: Equatable, Identifiable, Sendable {
    public var id: DeviceID
    public var name: String
    public var pairedAt: Date
    public var lastConnectedAt: Date?
    /// 它的钥匙可以免密码登录远程终端。
    public var hasTerminalKey: Bool
    public init(id: DeviceID, name: String, pairedAt: Date, lastConnectedAt: Date? = nil, hasTerminalKey: Bool = false) {
        self.id = id
        self.name = name
        self.pairedAt = pairedAt
        self.lastConnectedAt = lastConnectedAt
        self.hasTerminalKey = hasTerminalKey
    }
}

public enum HostInstallation: Equatable, Sendable {
    /// 在「应用程序」里，并且由系统自启动拉起。
    case ready
    /// 没放进「应用程序」。授权跟着路径走，这时不能申请授权。
    case notInApplications
    /// 还没登记登录时自动运行。
    case notStartedAtLogin
}

/// 不在「应用程序」里的那一份，把自己移过去。
public struct HostMove: Equatable, Sendable {
    public enum Progress: Equatable, Sendable {
        case ready, moving
        case failed(reason: String)
    }

    /// 「应用程序」里已经有的那一份的版本。
    public var installedVersion: String?
    /// 那一份正在被控制，换掉它会断开一会儿。
    public var interruptsControl = false
    public var progress = Progress.ready
    public init() {}
}

/// 录屏授权给了以后，第一次真的取画面时系统还要再问一次。取到过一帧才算数。
public enum PictureTrial: Equatable, Sendable { case notTried, trying, succeeded, failed }

public enum FolderAccess: Equatable, Sendable { case notAsked, asking, asked }

/// 查过的一件事。
public struct HostCheck: Equatable, Identifiable, Sendable {
    public enum Status: Equatable, Sendable {
        case good, needsAttention
        /// 应用查不出来，要人自己看一眼。
        case lookYourself
        /// 没问出来，或者还没试过。首页只提没试过的锁屏；出门前实测里没试出来的都要说，免得人以为没事。
        case unknown
    }

    public var id: String { title }
    public var title: String
    public var status: Status
    public var detail: String
    /// 怎么处理，给人看的一句话。
    public var fix: String?
    /// 点一下就能去处理的。要动手的事（接电源、开盖子）没有按钮。
    public var buttons: [HostButton]
    /// 现在连得上，但它会让连接断掉。写进窗口最上面那句结论。
    public var caveat: String?
    /// 会让人连不上、看不到画面。首页、圆点、菜单和菜单栏图标只说这些，别的出门前再说。
    public var isUrgent: Bool

    public init(title: String, status: Status, detail: String, fix: String? = nil, buttons: [HostButton] = [], caveat: String? = nil, isUrgent: Bool = false) {
        self.title = title
        self.status = status
        self.detail = detail
        self.fix = fix
        self.buttons = buttons
        self.caveat = caveat
        self.isUrgent = isUrgent || caveat != nil
    }
}

public struct HostButton: Equatable, Sendable {
    public var title: String
    public var action: HostAction
    public init(_ title: String, _ action: HostAction) {
        self.title = title
        self.action = action
    }
}

/// 出门前实测：不需要另一台 Mac，在这台上把最没把握的几件事各试一遍。
public enum ProbeProgress: Equatable, Sendable {
    case notRun
    case running(step: String, finished: [HostCheck])
    case finished([HostCheck])
}

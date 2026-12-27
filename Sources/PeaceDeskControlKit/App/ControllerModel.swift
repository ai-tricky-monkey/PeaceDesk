import PeaceDeskCore
import PeaceDeskLink
import Foundation
import Observation

/// 主控端主窗口看到的一切。只有状态，没有逻辑：真正的动作由 `perform` 接到应用里，截图和测试时可以为空。
@MainActor @Observable public final class ControllerModel {
    public var hosts: [SavedHost] = []
    /// 局域网里正在线的被控机，包括还没配对的。
    public var nearby: [NearbyHost] = []
    /// 打开着的远程窗口。
    public var sessions: [DeviceID: RemoteSessionModel] = [:]
    public var pairing: ControllerPairing = .notStarted
    /// 没有「辅助功能」授权时，⌘Tab 这类系统快捷键留在本机。
    public var isAccessibilityGranted = false
    /// 给了，但只放行了几个 App：⌘Tab 照样留在本机。这时上面那个是 false。
    public var isAccessibilityLimitedToChosenApps = false
    public var isLocalNetworkDenied = false
    public var capturesSystemShortcuts = true
    /// 只配对过一台 Mac 时，打开应用就直接连它。
    public var connectsOnLaunch = true
    /// 那台 Mac 上有了结果，要不要弹通知。
    public var notifies = NotificationChoices()
    /// 不在附近列表里的那些，现在从私有网络连不连得上。没试过的不在里面。
    public var reach: [DeviceID: HostReach] = [:]
    /// 有没有新版。直接编出来就跑的没有版本号，没法比，是 nil。
    public var updates: UpdateWatch?
    public var perform: (ControllerAction) -> Void
    /// 开着至少两台的画面，有得换。窗口缩没缩起来只有系统知道，所以用到时再问。
    public var canShowNextMac: () -> Bool = { false }

    public init(perform: @escaping (ControllerAction) -> Void = { _ in }) { self.perform = perform }
}

public enum ControllerAction: Equatable, Sendable {
    case connect(DeviceID)
    case disconnect(DeviceID)
    /// 把已经打开的远程窗口带到前面。
    case showWindow(DeviceID)
    /// 前面不是远程窗口时，换到第一台。
    case showNextMac
    case startPairing(address: String)
    /// 和「附近」列表里的一台配对，不用填地址。
    case startPairingNearby(DeviceID)
    case answerPairing(matches: Bool)
    case closePairing
    case rename(DeviceID, to: String)
    case setAddresses(DeviceID, [String])
    case removeHost(DeviceID)
    case setCapturesSystemShortcuts(Bool)
    case setConnectsOnLaunch(Bool)
    case setNotifies(NotificationChoices)
    /// 不用先打开画面。
    case openTerminal(DeviceID)
    /// 打开「端口映射」面板。
    case showPorts(DeviceID)
    /// 「我的 Mac」在前面时才去试私有网络里的那些连不连得上。
    case watchReach(Bool)
    case openAccessibilitySettings
    case openLocalNetworkSettings
    case openWebPage(WebPage)
    /// 这几页要在另一台 Mac 上打开。
    case copyAddress(WebPage)
    case sendAddressByAirDrop(WebPage)
    /// 先把要拷的内容给人看。
    case reportProblem
    case showSettings
    /// 停在登录窗口时，用系统的「屏幕共享」去登录。
    case openScreenSharing(DeviceID)
    /// 重启后磁盘还没解锁时，在终端里运行的命令。
    case copyUnlockCommand(DeviceID)
    /// 那台 Mac 开着，但 PeaceDeskHost 没在运行时，在它的终端里运行的命令。
    case copyHostStartCommand
    /// 一打开就连上它的网址，放得进书签和快捷指令。
    case copyQuickLink(DeviceID)
    case setTrustsQuickLinks(DeviceID, Bool)
}

/// 只试能不能接上，不传身份，也不用按指纹。
public enum HostReach: Equatable, Sendable {
    case trying
    case reachable
    /// 那台 Mac 开着，PeaceDeskHost 没在运行。
    case hostNotRunning
    case silent
}

/// 主控端记着的一台被控机。
public struct SavedHost: Codable, Equatable, Identifiable, Sendable {
    public var peer: PairedPeer
    /// 手填的地址或域名，例如私有网络里的地址。
    public var addresses: [String]
    /// 上次连上用的地址，下次先试它。
    public var lastAddress: String?
    public var lastConnectedAt: Date?
    /// 上次看这台机器时的画面和声音设置。
    public var request: StreamRequest
    /// 那台 Mac 的用户名和 SSH 主机公钥，连上过才知道。它重启了、PeaceDeskHost 坏了，就问不到了，要靠这些从 SSH 进去。
    public var terminal: TerminalAccess?
    /// 下面几项旧版还没有。
    ///
    /// `hw.model`，例如「Mac16,10」。
    public var macModel: String?
    /// 它自己说的私有网络地址，每次连上都整个换掉。和手填的分开放，人看不到也不用管。
    public var learnedAddresses: [String]?
    /// 人对这台选过的。nil 表示还没问过。
    public var clipboard: ClipboardChoice?
    public var letsTerminalWriteClipboard: Bool?
    public var portMappings: [PortMapping]?
    /// 人自己起的名字。那台 Mac 每次连上都会报自己的，分开放才不会被盖掉。
    public var givenName: String?
    /// 那台 Mac 已经不认这边了，要重新配对。窗口关掉以后也要看得出来。
    public var needsPairing: Bool?
    /// 每次连上都自动遮住它的屏幕。nil 是一次都没遮成过。
    public var coversScreen: Bool?
    /// 它上面的 PeaceDeskHost 是哪一版。每次连上都换成新的。
    public var hostVersion: String?
    /// 从快捷网址连它时不再问。nil 是没勾过。
    public var trustsQuickLinks: Bool?
    public var id: DeviceID { peer.id }
    public var name: String { givenName ?? peer.name }

    public init(peer: PairedPeer, addresses: [String] = [], lastAddress: String? = nil, lastConnectedAt: Date? = nil, request: StreamRequest = StreamRequest(),
                terminal: TerminalAccess? = nil) {
        self.peer = peer
        self.addresses = addresses
        self.lastAddress = lastAddress
        self.lastConnectedAt = lastConnectedAt
        self.request = request
        self.terminal = terminal
    }
}

/// 和一台 Mac 共用剪贴板的方向。
public struct ClipboardChoice: Codable, Equatable, Sendable {
    public var sends: Bool
    public var receives: Bool
    public init(sends: Bool, receives: Bool) {
        self.sends = sends
        self.receives = receives
    }
}

public struct NearbyHost: Equatable, Identifiable, Sendable {
    public var id: DeviceID
    public var name: String
    public init(id: DeviceID, name: String) {
        self.id = id
        self.name = name
    }
}

public enum ControllerPairing: Equatable, Sendable {
    case notStarted
    /// 等人按指纹，还没有去连。
    case confirmingOwner
    /// 那台还没开始配对时连不上，一直停在这里反复试。
    case connecting(address: String)
    /// 试了十分钟，那台一直没有开始配对。
    case gaveUpWaiting
    /// 两台屏幕上应该是同一个数字。
    case comparing(code: String, hostName: String)
    /// 本机点了一致，等被控机前的人也点。
    case waitingForOther(hostName: String)
    case paired(DeviceID, hostName: String)
    case failed(reason: String)
}

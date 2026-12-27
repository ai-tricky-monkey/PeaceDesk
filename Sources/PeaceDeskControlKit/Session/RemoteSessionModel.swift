import PeaceDeskCore
import PeaceDeskLink
import Foundation
import Observation

/// 一个远程窗口看到的一切。只有状态，没有逻辑：真正的动作由 `perform` 接到会话里，截图和测试时可以为空。
@MainActor @Observable public final class RemoteSessionModel: Identifiable {
    public let id: DeviceID
    public var hostName: String
    /// 名字是人起的，不用它自己报的。
    public var isNameGiven = false
    public var hostSystem = ""
    /// `hw.model`，例如「Mac16,10」。旧版的被控端不说。
    public var macModel: String?
    /// 那台 Mac 上 PeaceDeskHost 的版本。旧版的被控端不说。
    public var hostVersion: String?
    /// 那台 Mac 在私有网络里的地址。nil 表示它没说，空的表示它不在私有网络上。
    public var privateNetworkAddresses: [String]?
    public var phase: ConnectionPhase = .connecting
    /// 连到哪一步了。`hasPicture` 以后就没用了。
    public var step = ConnectionStep.finding
    /// 这次连上以后，第一张画面已经在屏幕上了。没有它时窗口里什么都没有，不能说「连上了」。
    public var hasPicture = false
    /// 最新一张画面的像素。路窄时那台 Mac 会先把画面缩小再送，不一定等于那块屏的。没有画面时是 nil。
    public var pictureSize: CGSize?
    /// 查出来的连不上的原因。还没查出来是 nil。
    public var unreachableReason: UnreachableReason?
    /// 查的时候这台 Mac 没连着私有网络，那台 Mac 又有私有网络里的地址。人在外面的话，要先连上私有网络，上面那个原因才说得准。
    public var mayNeedPrivateNetwork = false
    /// 从终端把它的 PeaceDeskHost 叫起来，走到了哪一步。没叫过、已经连上了是 nil。
    public var hostCall: HostCall?
    /// 因为连不上停下来以后，那台 Mac 又有回音了。没有自己连，是因为要人按指纹，或者自己连过一次没连成。
    public var isBackOnline = false
    /// 连接用的证书过了半天要换，得人再按一次指纹。不会自己弹框，等人点「现在重试」。画面可能还好好的。
    public var waitsForOwner = false
    public var route: ConnectionRoute?
    public var features: Set<HostFeature> = []
    public var abilities: Set<HostAbility> = []
    public var displays: [DisplayInfo] = []
    public var showing: UInt32?
    /// 正开在自己窗口里的其他屏。
    public var openScreens: Set<UInt32> = []
    /// 人要那台 Mac 另外加的几块屏，跟着 `request` 一起发。不写进 `request`：那是会存下来的设置，加的屏关了窗口就没了。
    public var wantedScreens: [AddedScreen] = [] { didSet { if wantedScreens != oldValue { perform(.show(request)) } } }
    /// 那台 Mac 说加好了哪几块。
    public var addedScreens: [AddedScreenState] = []
    /// 那台 Mac 上开着的应用窗口，每次打开菜单都重新问一遍。还没问到是 nil。
    public var appWindows: [AppWindow]?
    public var screen: ScreenState = .unlocked
    public var screenCover = RemoteScreenCover()
    public var problems: [HostProblem] = []
    /// 那台 Mac 给了控制键鼠的授权，但只放行了几个应用。`problems` 里照样有 `accessibilityDenied`。旧版的被控端不说。
    public var controlsOnlyChosenApps = false
    /// 改它就会发给被控端。
    public var request: StreamRequest { didSet { if request != oldValue { perform(.show(request)) } } }
    public var inputSource: String?
    public var terminal: TerminalAccess?
    /// 键鼠正在送往被控机。
    public var isControlling = false
    public var inputHint: InputHint?
    /// 上次离开这个窗口时还按着 ⌘，多半是 ⌘Tab 切走的。
    var leftHoldingCommand = false
    /// 剪贴板两个方向默认都关。选过一次就按那台 Mac 记着，下次连上照旧。
    public var sendsClipboard = false { didSet { if sendsClipboard != oldValue { perform(.shareClipboard(sends: sendsClipboard, receives: receivesClipboard)) } } }
    public var receivesClipboard = false { didSet { if receivesClipboard != oldValue { perform(.shareClipboard(sends: sendsClipboard, receives: receivesClipboard)) } } }
    /// 头一次连这台 Mac，还没问过要不要共用剪贴板。
    public var asksAboutClipboard = false
    /// 终端里运行的程序可以改这台 Mac 的剪贴板。
    public var letsTerminalWriteClipboard = false { didSet { if letsTerminalWriteClipboard != oldValue { perform(.letTerminalWriteClipboard(letsTerminalWriteClipboard)) } } }
    /// 断开后过多久锁屏，秒。那台 Mac 说了才知道。
    public var lockDelay: Int?
    /// 这次会话里让它做的是电源里的哪一样，和它走到了哪一步。睡着了、关机了都会断线，要靠这两样分清是人自己让它断的，还是出了故障。
    public var powerCommand: PowerCommand?
    public var powerProgress: PowerProgress?
    /// 人让它关了屏幕，还没再亮起来。眼前这张画面是关之前的。
    public var isScreenOff = false
    /// 上一次替人输密码的结果。
    public var unlockResult: UnlockResult?
    let unlock = UnlockModel()
    public var isFullScreen = false
    /// 缩成一个总在最前面的小窗，只看不控制。
    public var isMini = false
    public var showsStatistics = false
    public var statistics = SessionStatistics()
    public var files = FilePanelModel()
    /// 剪贴板带着文件过来过去，走到哪了。没有要说的时候是 nil。
    public var copiedFiles: CopiedFilesStatus?
    /// 一闪而过的提示，例如「剪贴板内容太大，没有同步」。
    public var notice: String?
    public var perform: (SessionAction) -> Void

    public init(id: DeviceID, hostName: String, request: StreamRequest = StreamRequest(), perform: @escaping (SessionAction) -> Void = { _ in }) {
        self.id = id
        self.hostName = hostName
        self.request = request
        self.perform = perform
    }

    /// 答了什么都记着，不再问。
    public func answerClipboardQuestion(shares: Bool) {
        asksAboutClipboard = false
        (sendsClipboard, receivesClipboard) = (shares, shares)
        perform(.shareClipboard(sends: shares, receives: shares))
    }
}

/// 剪贴板带的文件走到哪了。变完就没有了，结果另用 `notice` 说一句。
public enum CopiedFilesStatus: Equatable, Sendable {
    /// 正送往那台 Mac。`pastes` 表示送到了会自动粘贴，这时按 Esc 取消。`progress` 从 0 到 1。
    case sending(count: Int, progress: Double, pastes: Bool)
    /// 那台 Mac 上复制的，正取到这台 Mac。
    case fetching(count: Int, progress: Double)
    /// 那台 Mac 上复制的又大又久，没有自动取，等人点 `SessionAction.fetchCopiedFiles`。
    case notFetched(FileCopy)
}

/// 从点下连接到看见画面，要经过的几步。
public enum ConnectionStep: Equatable, Sendable {
    /// 正在各个地址上找那台 Mac。
    case finding
    /// 等人按指纹或输密码。
    case confirmingOwner
    /// 找到了，正在开会话。
    case opening
    /// 会话开好了，等第一张画面。
    case waitingForPicture
}

/// 为什么连不上。每一种要人做的事都不一样。
public enum UnreachableReason: Equatable, Sendable {
    /// 这台 Mac 没连着任何网络。
    case offline
    /// 那台 Mac 不在这个局域网里，这台又没连着私有网络。
    case noPrivateNetwork
    /// 这台连着私有网络，可是还不知道那台 Mac 在私有网络里的地址。
    case privateAddressUnknown
    /// 那台 Mac 开着，PeaceDeskHost 没有接受连接：没在运行，或者有人点过「停止接受连接」。
    case hostNotRunning
    /// 那台 Mac 上别的服务有回音，PeaceDesk 用的端口没有。
    case portBlocked
    /// 哪个地址都没有回音：多半关机了、睡着了，或者那边断网了。
    case silent
}

/// 从终端把那台 Mac 的 PeaceDeskHost 叫起来。
public enum HostCall: Equatable, Sendable {
    case calling
    /// 没叫成的原因，或者剩下的要人自己做什么。
    case failed(String)
    /// 叫起来了。端口还是没有人听的话，就是它停止了接受连接。
    case started
}

public enum SessionAction: Equatable, Sendable {
    case show(StreamRequest)
    /// 把那台 Mac 的这块屏开在新窗口里。已经开着的带到前面来。
    case openScreen(UInt32)
    /// 给那台 Mac 再加一块这么大的屏，开在新窗口里。关掉那个窗口就撤掉。
    case addScreen(VirtualDisplayShape)
    /// 把那台 Mac 上的这个应用窗口单独打开：给它加一块屏，搬过去，开在新窗口里。关掉那个窗口就送回原处。已经开着的带到前面来。
    case openAppWindow(AppWindow)
    case shareClipboard(sends: Bool, receives: Bool)
    case disconnect
    /// 立刻重连，不等下一次自动重试。
    case reconnect
    case switchInputSource
    case lockScreen
    /// 遮住那台 Mac 的屏幕，或者撤掉。
    case coverScreen(Bool)
    /// 以后每次连上要不要自动遮。
    case rememberScreenCover(Bool)
    case rebuildPicture
    /// 把此刻的画面拷进这台 Mac 的剪贴板。
    case copyPicture
    case startControlling
    case stopControlling
    case openTerminal
    case authorizeTerminal
    case revokeTerminal
    case openAccessibilitySettings
    case openScreenSharing
    case copyUnlockCommand
    case letTerminalWriteClipboard(Bool)
    /// 把那台 Mac 上复制的、没有自动取的文件取过来。
    case fetchCopiedFiles
    case setLockDelay(seconds: Int)
    case power(PowerCommand)
    /// 那台 Mac 开着、PeaceDeskHost 没在运行时，从终端把它叫起来。
    case startHostApp
    case toggleFullScreen
    case toggleMini
    /// 换到下一台 Mac 的窗口。
    case showNextMac
    /// 打开「端口映射」面板。
    case showPorts
}

public enum ConnectionPhase: Equatable, Sendable {
    case connecting
    case connected
    /// 断了，正在自动重连。画面停在最后一帧，要让人看得出来。
    case reconnecting(since: Date)
    case ended(ConnectionEnd)
}

public enum ConnectionEnd: Equatable, Sendable {
    /// 本机的人点了断开。
    case disconnected
    case byHost(SessionEnding)
    /// 人自己让它睡眠、关机的。不能再去连：再连会把它叫醒，也不让它再睡。
    case asleep
    case shutDown
    /// 对方没开、睡着了，或者网络不通。
    case unreachable
    /// 本机没给「本地网络」授权。
    case localNetworkDenied
    /// 对方不认识这台设备：没配对，或已被取消。
    case refused
    /// 没按指纹或输密码。
    case notAuthenticated
    /// 能连上，但画面和键鼠的数据一个包都过不来：中间有防火墙挡着 UDP。
    case realtimeBlocked
    /// 被控机没给「本地网络」授权，它的数据发不出来。
    case hostLocalNetworkDenied
}

public struct ConnectionRoute: Equatable, Sendable {
    public enum Kind: Equatable, Sendable { case localNetwork, privateNetwork }
    public var kind: Kind
    public var address: String
    public init(kind: Kind, address: String) {
        self.kind = kind
        self.address = address
    }
}

public enum InputHint: Equatable, Sendable {
    /// 没有「辅助功能」授权，系统快捷键留在本机。
    case shortcutsStayLocal
    /// 授权给了，但只放行了几个应用。系统快捷键照样留在本机。
    case onlyChosenAppsAllowed
    /// 本机有应用占用了安全输入，系统快捷键暂时留在本机。
    case secureInputActive
}

/// 统计浮层，每秒更新一次。时间单位都是毫秒。
public struct SessionStatistics: Equatable, Sendable {
    /// 每秒真正上屏的新画面。
    public var shownFrames = 0
    public var receivedBitsPerSecond = 0
    public var roundTrip = 0.0
    /// 0 到 1。
    public var loss = 0.0
    public var latency: PictureLatency?
    public var soundBuffer: Double?
    public var host = HostStatistics()
    public init() {}
}

/// 一帧画面从被控机采集到本机上屏，时间花在哪。
public struct PictureLatency: Equatable, Sendable {
    public var encode: Double
    public var network: Double
    public var decode: Double
    public var display: Double
    public var total: Double { encode + network + decode + display }
    public init(encode: Double, network: Double, decode: Double, display: Double) {
        self.encode = encode
        self.network = network
        self.decode = decode
        self.display = display
    }
}

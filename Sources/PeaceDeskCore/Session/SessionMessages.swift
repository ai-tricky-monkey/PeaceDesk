import Foundation

/// 两端约定的版本。消息含义变了就加一：对不上时不传画面，只告诉用户哪一端要更新。
public enum SessionProtocol {
    public static let version = 1
    /// 听得懂的版本，两边都照它判断。两台 Mac 不会同时更新，人在外面时更没法先去更新那一台：加一以后，旧版说的话只要还听得懂，就留在范围里。
    public static let supported = 1...version
}

/// 每条可靠通道的第一条消息，说明这条通道拿来做什么。
public struct ChannelOpening: Codable, Equatable, Sendable {
    public enum Purpose: Codable, Equatable, Sendable {
        case session
        /// 主控端打开了哪个方向。没打开的方向，被控端一个字都不发，也不收。
        case clipboard(toHost: Bool, toController: Bool)
        case files
        /// 再多看一块屏，只送画面，别的都还归会话管。之后每条消息都是一份新的 `StreamRequest`。
        case screen(StreamRequest)
    }

    public var version: Int
    public var purpose: Purpose
    /// 断线以后自己连回来的，没有人在操作。旧版没有这一项。
    public var isAutomatic: Bool?

    public init(purpose: Purpose, version: Int = SessionProtocol.version, isAutomatic: Bool? = nil) {
        self.version = version
        self.purpose = purpose
        self.isAutomatic = isAutomatic
    }
}

/// 主控端发给被控端的会话消息。
public enum ControllerMessage: Codable, Equatable, Sendable {
    /// 会话通道上的第一条必须是它。
    case show(StreamRequest)
    /// 切到被控机的下一个输入法。
    case switchInputSource
    case lockScreen
    /// 画面看起来不对时，人手动要求重新采集。
    case rebuildPicture
    /// 允许用这把钥匙免密码登录远程终端。
    case authorizeTerminal(publicKey: String)
    case revokeTerminal
    /// 断开后过多久锁屏。记在被控机上，以后每次断开都照它来。
    case setLockDelay(seconds: Int)
    case power(PowerCommand)
    /// 在锁屏界面替人输登录密码。单独一条，不混在按键里，两边都不写日志。
    case unlock(password: Data)
    /// 从画面里拖出来的文件，已经接在这台 Mac 的鼠标上了。那边要取消拖动再松手，不能就地放下。
    case takeDrag(UUID)
    /// 遮住那台 Mac 的屏幕，或者不再遮。
    case setScreenCover(isOn: Bool)
    /// 要一份被控机上现在开着的应用窗口。
    case listAppWindows
    /// 人换到了看着这块屏的窗口，那台 Mac 的键盘也跟过去，归这块屏上最前面的那个窗口。
    case focusFrontWindow(display: UInt32)
    /// 人主动断开。断网时不会有这一条，两种情况锁屏的时机不同。
    case goodbye
}

/// 被控端发给主控端的会话消息。每条都是完整的当前状态，不是增量。
public enum HostMessage: Codable, Equatable, Sendable {
    /// 会话通道上的第一条。
    case welcome(HostWelcome)
    /// `showing` 为 nil 表示现在没有可看的屏。
    case displays([DisplayInfo], showing: UInt32?)
    case cursor(CursorState)
    case screen(ScreenState)
    /// 现在存在的全部问题；空数组表示都好了。
    case problems([HostProblem])
    /// 控制键鼠的授权给了，但只放行了几个应用。说在 `problems` 前面，那里面照样是 `accessibilityDenied`：旧版只认得那一个。
    case controlsOnlyChosenApps(Bool)
    case statistics(HostStatistics)
    case inputSource(name: String)
    case terminal(TerminalAccess)
    /// 在私有网络里的地址变了。连上时的在 `HostWelcome` 里。
    case addresses([String])
    case lockDelay(seconds: Int)
    case power(PowerProgress)
    case unlock(UnlockResult)
    /// 人正拖着这几个文件。松手以后就不作数了。
    case dragging(FileCopy)
    case screenCover(ScreenCoverState)
    /// 人另外加的几块屏。正在建的不在里面。
    case addedScreens([AddedScreenState])
    /// 现在开着的应用窗口，问一次说一次。锁着屏时是空的。
    case appWindows([AppWindow])
    case goodbye(SessionEnding)
}

/// 屏幕、锁屏状态、终端这些不放在这里：它们各有自己的消息，紧跟着就发，查得慢的不会拖住第一帧画面。
public struct HostWelcome: Codable, Equatable, Sendable {
    public var name: String
    /// 例如「Mac mini · macOS 26.4」。
    public var system: String
    public var realtimePort: UInt16
    public var realtimeSecret: Data
    public var features: Set<HostFeature>
    /// 下面几项旧版还没有。
    ///
    /// `hw.model`，例如「Mac16,10」，画这台 Mac 的样子用。
    public var model: String?
    /// PeaceDeskHost 的版本，例如「1.2」。
    public var appVersion: String?
    /// 在私有网络里的地址。主控端记下来，出了家门就用它们。
    public var addresses: [String]?
    public var abilities: Set<HostAbility>?

    public init(name: String, system: String, realtimePort: UInt16, realtimeSecret: Data, features: Set<HostFeature>, model: String? = nil, appVersion: String? = nil,
                addresses: [String]? = nil, abilities: Set<HostAbility>? = nil) {
        self.name = name
        self.system = system
        self.realtimePort = realtimePort
        self.realtimeSecret = realtimeSecret
        self.features = features
        self.model = model
        self.appVersion = appVersion
        self.addresses = addresses
        self.abilities = abilities
    }
}

/// 多看一块屏的通道上，被控端说的第一句。之后只在画面好坏变了时说一声 `HostMessage.problems`。
public struct ScreenWelcome: Codable, Equatable, Sendable {
    /// 除了主会话那一块，最多再看几块。每一块都是一路硬件编码，再多就都不流畅了。
    public static let maxScreens = 3

    public var realtimePort: UInt16
    public var realtimeSecret: Data

    public init(realtimePort: UInt16, realtimeSecret: Data) {
        self.realtimePort = realtimePort
        self.realtimeSecret = realtimeSecret
    }
}

/// 被控端能做的事。没列出来的，主控端不显示对应的按钮。
///
/// 这里不能再加新的：旧版主控端认不出新名字时，整条欢迎都读不出来，会一直连不上。新的写进 `HostAbility`。
public enum HostFeature: String, Codable, Sendable { case sound, clipboard, files, virtualDisplay }

/// 后来才加的能力。认不出的名字也读得出来，以后可以接着加。
public struct HostAbility: RawRepresentable, Codable, Hashable, Sendable {
    public var rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    /// 可以从主控端改断开后多久锁屏。
    public static let lockDelay = Self(rawValue: "lockDelay")
    public static let power = Self(rawValue: "power")
    public static let unlock = Self(rawValue: "unlock")
    /// 可以遮住屏幕。
    public static let coversScreen = Self(rawValue: "coversScreen")
    /// 可以让那台 Mac 在访达里显示一个文件。
    public static let revealsFiles = Self(rawValue: "revealsFiles")
    /// 发过去的文件可以存进选定的文件夹，不只是「下载 → PeaceDesk」。
    public static let storesIntoChosenFolder = Self(rawValue: "storesIntoChosenFolder")
    /// 拖进画面的文件，说得出松手处是哪个文件夹。
    public static let findsFolderUnderPointer = Self(rawValue: "findsFolderUnderPointer")
    /// 剪贴板可以带文件。
    public static let copiesFiles = Self(rawValue: "copiesFiles")
    /// 可以从画面里把文件拖出来。单独一项：万一真机上有问题，被控端不报它就整个关掉，不影响复制粘贴。
    public static let dragsFiles = Self(rawValue: "dragsFiles")
    /// 授权终端时，也允许把那台 Mac 上的端口映射过来。
    public static let forwardsPorts = Self(rawValue: "forwardsPorts")
    /// 几块屏可以同时看，鼠标事件里带着它在哪块屏上。
    public static let extraScreens = Self(rawValue: "extraScreens")
    /// 可以再加几块屏。
    public static let addsScreens = Self(rawValue: "addsScreens")
    /// 认得 `InputEvent.gesture`。
    public static let trackpadGestures = Self(rawValue: "trackpadGestures")
    /// 可以把一个应用的窗口搬到另外加的屏上，单独看它。
    public static let movesAppWindows = Self(rawValue: "movesAppWindows")
}

/// 远程能让那台 Mac 做的。注销不在里面：注销后 PeaceDeskHost 也退了，就再也连不上了。
public enum PowerCommand: String, Codable, Sendable { case sleepDisplay, sleep, restart, shutDown }

/// 系统会一个个请应用退出，可能停在半路。
public enum PowerProgress: String, Codable, Sendable {
    case started
    /// 有应用在问要不要保存，要人去画面里处理。
    case waitingForApps
    case cancelled
    /// 停不下来了，马上断开。
    case committed
    case failed
}

public enum UnlockResult: String, Codable, Sendable {
    case unlocked
    case notLocked
    /// 密码框一直没出来，一个字都没打。
    case notReady
    /// 打到一半，有人在那台 Mac 前面解锁了。没有按回车。
    case interrupted
    /// 密码不对。
    case rejected
}

/// 被控机上的一块屏。
public struct DisplayInfo: Codable, Equatable, Identifiable, Sendable {
    /// `CGDirectDisplayID`。
    public var id: UInt32
    public var name: String
    /// 像素。
    public var width: Int
    public var height: Int
    public var refreshRate: Double
    /// 一个点有几个像素，视网膜屏是 2。
    public var scale: Double
    public var isMain: Bool
    public var isVirtual: Bool
    public var supportsHDR: Bool

    public init(id: UInt32, name: String, width: Int, height: Int, refreshRate: Double, scale: Double, isMain: Bool, isVirtual: Bool, supportsHDR: Bool) {
        self.id = id
        self.name = name
        self.width = width
        self.height = height
        self.refreshRate = refreshRate
        self.scale = scale
        self.isMain = isMain
        self.isVirtual = isVirtual
        self.supportsHDR = supportsHDR
    }
}

public enum StreamQuality: String, Codable, CaseIterable, Sendable {
    /// 同一局域网用清晰，其他情况用省流。
    case automatic
    case sharp
    case economical
}

/// 主控端想看什么、听什么。随时可以改，被控端照最新一份执行。
public struct StreamRequest: Codable, Equatable, Sendable {
    /// nil 表示主屏。
    public var display: UInt32?
    public var quality: StreamQuality
    public var framesPerSecond: Int
    public var wantsHDR: Bool
    public var playsSound: Bool
    public var mutesHost: Bool
    /// 建一块这么大的虚拟屏来看；nil 表示看真实的屏。
    public var virtualDisplay: VirtualDisplayShape?
    /// 窗口最小化时为 false，被控端停发画面，声音照旧。
    public var isWatching: Bool
    /// 主控端眼前这块屏的大小。被控机一块屏都没有时，照它建虚拟屏。
    public var localShape: VirtualDisplayShape?
    /// 帧率跟着两边的屏幕走，`framesPerSecond` 是主控端算好的结果。旧版没有这一项。
    public var isFrameRateAutomatic: Bool?
    /// 几块屏一起看时，这一块占线路的几成，不到一半的只送 30 帧。nil 表示只看着这一块，全归它。
    public var share: Double?
    /// 人另外加的几块屏，没写在这里的就撤掉。只有会话的要求里有。
    public var addedScreens: [AddedScreen]?

    public init(display: UInt32? = nil, quality: StreamQuality = .automatic, framesPerSecond: Int = 60, wantsHDR: Bool = false, playsSound: Bool = true,
                mutesHost: Bool = true, virtualDisplay: VirtualDisplayShape? = nil, isWatching: Bool = true, localShape: VirtualDisplayShape? = nil,
                isFrameRateAutomatic: Bool? = true, share: Double? = nil, addedScreens: [AddedScreen]? = nil) {
        self.display = display
        self.quality = quality
        self.framesPerSecond = framesPerSecond
        self.wantsHDR = wantsHDR
        self.playsSound = playsSound
        self.mutesHost = mutesHost
        self.virtualDisplay = virtualDisplay
        self.isWatching = isWatching
        self.localShape = localShape
        self.isFrameRateAutomatic = isFrameRateAutomatic
        self.share = share
        self.addedScreens = addedScreens
    }
}

/// 虚拟屏的大小，单位是点。
public struct VirtualDisplayShape: Codable, Equatable, Sendable {
    public var width: Int
    public var height: Int
    public var scale: Int
    /// 跟着主控端的窗口变。只记在主控端，不发过去：对那台 Mac 来说，就是一块这么大的屏。
    public var followsWindow: Bool?

    public init(width: Int, height: Int, scale: Int, followsWindow: Bool? = nil) {
        self.width = width
        self.height = height
        self.scale = scale
        self.followsWindow = followsWindow
    }
}

/// 人另外加的一块屏：扩展桌面，不当主屏。
public struct AddedScreen: Codable, Equatable, Sendable {
    public static let most = 2

    /// 第几块，从 1 数起。断得久了那台 Mac 会撤掉再重建，屏的编号就变了，靠它认出是同一块。
    public var slot: Int
    public var shape: VirtualDisplayShape
    /// 这块屏只给这个应用窗口用，见 `AppWindow.id`：建好就搬过来，撤掉之前送回原处。nil 是空着的一块。
    public var window: UInt32?
    /// 那个窗口是哪个应用的。那台 Mac 重启以后窗口从头编号，应用名对不上就不是它了。
    public var app: String?

    public init(slot: Int, shape: VirtualDisplayShape, window: UInt32? = nil, app: String? = nil) {
        self.slot = slot
        self.shape = shape
        self.window = window
        self.app = app
    }
}

public struct AddedScreenState: Codable, Equatable, Sendable {
    public var slot: Int
    /// nil 表示没建成，或者用着用着没了。不会再试，除非人撤掉重新加。
    public var display: UInt32?
    /// 给一个窗口加的屏，因为那个窗口才没有了。屏自己没建成、没了的是 nil。
    public var problem: AddedScreenProblem?
    /// 换了一个标签页，或者关掉一个又开了一个：现在是这一个窗口了。还是 `AddedScreen.window` 时是 nil。
    public var window: UInt32?

    public init(slot: Int, display: UInt32?, problem: AddedScreenProblem? = nil, window: UInt32? = nil) {
        self.slot = slot
        self.display = display
        self.problem = problem
        self.window = window
    }
}

public enum ScreenState: String, Codable, Sendable { case unlocked, locked, loginWindow }

/// 需要让人知道的问题。主控端据此显示提示和怎么处理。
public enum HostProblem: String, Codable, CaseIterable, Sendable {
    case screenRecordingDenied
    case accessibilityDenied
    /// 能连上但画面和声音发不出来。
    case localNetworkDenied
    /// 正在恢复画面，旧画面不能再当真。
    case pictureRecovering
    case captureFailed
    case encoderFailed
    case noDisplay
    case virtualDisplayFailed
    case soundFailed
    /// 断开后应该锁屏，但没锁上。
    case lockFailed
}

/// 每秒一次。
public struct HostStatistics: Codable, Equatable, Sendable {
    public var width: Int
    public var height: Int
    /// 系统交来的、编出来的帧数，都是每秒。
    public var capturedFrames: Int
    public var encodedFrames: Int
    public var targetFrames: Int
    public var encodeMicroseconds: Int
    public var bitsPerSecond: Int
    /// 正在用省流模式的编码方式。
    public var isEconomical: Bool

    public init(width: Int = 0, height: Int = 0, capturedFrames: Int = 0, encodedFrames: Int = 0, targetFrames: Int = 0, encodeMicroseconds: Int = 0,
                bitsPerSecond: Int = 0, isEconomical: Bool = false) {
        self.width = width
        self.height = height
        self.capturedFrames = capturedFrames
        self.encodedFrames = encodedFrames
        self.targetFrames = targetFrames
        self.encodeMicroseconds = encodeMicroseconds
        self.bitsPerSecond = bitsPerSecond
        self.isEconomical = isEconomical
    }
}

/// 连远程终端需要知道的事，经已认证的通道传过来，主控端据此严格核对对方的指纹。
public struct TerminalAccess: Codable, Equatable, Sendable {
    public var userName: String
    public var port: UInt16
    /// 被控机的 SSH 公钥，每行一把。
    public var hostKeys: [String]
    public var isRemoteLoginOn: Bool
    /// 主控端的钥匙已经被允许免密码登录。
    public var isKeyAuthorized: Bool
    /// 那把钥匙还能用来映射端口。旧版没有这一项，它授权的只能开终端。
    public var isForwardingAuthorized: Bool?

    public init(userName: String, port: UInt16 = 22, hostKeys: [String], isRemoteLoginOn: Bool, isKeyAuthorized: Bool, isForwardingAuthorized: Bool? = nil) {
        self.userName = userName
        self.port = port
        self.hostKeys = hostKeys
        self.isRemoteLoginOn = isRemoteLoginOn
        self.isKeyAuthorized = isKeyAuthorized
        self.isForwardingAuthorized = isForwardingAuthorized
    }
}

/// 被控机的光标。由主控端在本地画，移动时没有网络延迟。
public enum CursorState: Codable, Equatable, Sendable {
    case shape(CursorShape)
    case hidden
    /// 读不到形状，光标已经画在画面里了。
    case drawnInPicture
}

public struct CursorShape: Codable, Equatable, Sendable {
    public var png: Data
    /// 单位是点。
    public var width: Double
    public var height: Double
    public var hotSpotX: Double
    public var hotSpotY: Double

    public init(png: Data, width: Double, height: Double, hotSpotX: Double, hotSpotY: Double) {
        self.png = png
        self.width = width
        self.height = height
        self.hotSpotX = hotSpotX
        self.hotSpotY = hotSpotY
    }
}

/// 会话为什么被对方结束。决定主控端显示什么、要不要自动重连。
public enum SessionEnding: Codable, Equatable, Sendable {
    case takenOver(by: String, address: String?, at: Date)
    case unpaired
    /// 在被控机上点了断开。
    case stoppedAtHost
    /// 被控端正在退出或重启，过一会儿就回来。
    case hostQuit
    case versionMismatch(host: Int)

    public var allowsReconnecting: Bool { self == .hostQuit }
}

/// 收发会话消息。认不出的消息跳过，不让一条新消息断掉整个会话。
public enum SessionCoding {
    public static func encode(_ message: some Encodable) throws -> Data { try JSONEncoder().encode(message) }
    public static func decode<Message: Decodable>(_ type: Message.Type, from data: Data) -> Message? { try? JSONDecoder().decode(type, from: data) }
}

import PeaceDeskCore
import PeaceDeskLink
import PeaceDeskMedia
import PeaceDeskShare
import Foundation

/// 会话要用到的全部系统能力。正式运行时由应用拼好，测试时换成替身。
public struct HostServices: Sendable {
    /// 给主控端看的名字和系统，例如「Mac mini · macOS 26.4」。
    public var hostName: @Sendable () -> String
    public var systemDescription: String
    /// `hw.model`，例如「Mac16,10」。
    public var macModel: String?
    /// PeaceDeskHost 的版本。
    public var appVersion: String?
    /// 本机在私有网络里的地址。
    public var privateNetworkAddresses: @Sendable () -> [String]

    public var makeScreenCapture: @Sendable (_ onFrame: @escaping @Sendable (VideoFrame) -> Void, _ onState: @escaping @Sendable (CaptureState) -> Void) -> any ScreenCapturing
    public var makeVideoEncoder: @Sendable (EncoderSettings, _ bitsPerSecond: Int) throws -> any VideoEncoding
    public var sound: any SoundCapturing
    public var cursor: any CursorWatching
    public var displays: any DisplayListing
    public var injector: any InputInjecting
    public var virtualDisplays: any VirtualDisplayMaking
    public var terminal: any TerminalGranting

    /// 先给现在的状态，之后变了才给。
    public var screenStates: @Sendable () -> AsyncStream<ScreenState>
    /// 返回是否真的锁上了。
    public var lockScreen: @Sendable () async -> Bool
    public var wakeDisplay: @Sendable () -> Void
    /// 系统闲置睡眠后就连不上了，所以接受连接期间一直要。
    public var keepSystemAwake: @Sendable (Bool) -> Void
    public var keepDisplayAwake: @Sendable (Bool) -> Void
    public var muteOutput: @Sendable (Bool) async -> Void
    /// 切到下一个输入法，返回它的名字。
    public var switchInputSource: @Sendable () async -> String?
    /// 先给现在的，之后变了才给。
    public var inputSourceNames: @Sendable () -> AsyncStream<String>
    /// 还没给的授权。
    public var missingPermissions: @Sendable () -> Set<HostProblem>
    /// 控制键鼠的授权给了，但只放行了人选的几个应用。这时它也算在 `missingPermissions` 里。
    public var controlsOnlyChosenApps: @Sendable () -> Bool
    /// 剪贴板和文件各走自己的通道。返回时那条通道已经用完。
    public var serveClipboard: @Sendable (SecureChannel, ClipboardDirections) async -> Void
    public var serveFiles: @Sendable (SecureChannel) async -> Void
    /// 看着远程的鼠标是不是在拖文件，开始拖了就报。
    public var watchDrags: (@Sendable (_ onDrag: @escaping @Sendable (FileCopy) -> Void) -> DragWatch)?
    /// 现在开着的应用窗口，锁着屏时是空的。搬不了别的应用的窗口时是 nil。
    public var listAppWindows: (@Sendable () async -> [AppWindow])?
    /// 这个进程坏了，收好尾重新启动应用。
    public var relaunch: @Sendable () -> Void
    /// 遮住这台 Mac 的屏幕。做不了时是 nil。
    public var screenCover: ScreenCoverKeeper?

    /// 主动断开后多久锁屏，秒。主控端改的，记在这台 Mac 上。
    public var lockDelay: @Sendable () -> Int
    public var saveLockDelay: @Sendable (Int) -> Void
    /// 关屏、睡眠、重启、关机，边做边报走到哪一步。不听了就不再报，但已经开始的不会停。这个系统上做不了时是 nil。
    public var power: (@Sendable (PowerCommand) -> AsyncStream<PowerProgress>)?
    /// 在锁屏界面替人输密码。做不了时是 nil。
    ///
    /// 不再打字了就调 `onTyped`，不管打没打完：在这之前人按的键不能混进来，之后还要等几秒才知道密码对不对。
    /// 被取消时，还没按回车就立刻停；按过了就等看到结果才返回，免得以为还锁着就走了。
    public var unlock: (@Sendable (_ password: Data, _ onTyped: @escaping @Sendable () -> Void) async -> UnlockResult)?
    /// 开机后会不会不用密码，直接就是桌面。
    public var logsInAutomatically: @Sendable () -> Bool

    public init(hostName: @escaping @Sendable () -> String, systemDescription: String,
                makeScreenCapture: @escaping @Sendable (_ onFrame: @escaping @Sendable (VideoFrame) -> Void, _ onState: @escaping @Sendable (CaptureState) -> Void) -> any ScreenCapturing,
                makeVideoEncoder: @escaping @Sendable (EncoderSettings, _ bitsPerSecond: Int) throws -> any VideoEncoding = { try VideoEncoder(settings: $0, bitsPerSecond: $1) },
                sound: any SoundCapturing, cursor: any CursorWatching, displays: any DisplayListing, injector: any InputInjecting,
                virtualDisplays: any VirtualDisplayMaking, terminal: any TerminalGranting,
                screenStates: @escaping @Sendable () -> AsyncStream<ScreenState>, lockScreen: @escaping @Sendable () async -> Bool,
                wakeDisplay: @escaping @Sendable () -> Void, keepSystemAwake: @escaping @Sendable (Bool) -> Void, keepDisplayAwake: @escaping @Sendable (Bool) -> Void,
                muteOutput: @escaping @Sendable (Bool) async -> Void, switchInputSource: @escaping @Sendable () async -> String?,
                inputSourceNames: @escaping @Sendable () -> AsyncStream<String>,
                missingPermissions: @escaping @Sendable () -> Set<HostProblem>,
                serveClipboard: @escaping @Sendable (SecureChannel, ClipboardDirections) async -> Void, serveFiles: @escaping @Sendable (SecureChannel) async -> Void,
                relaunch: @escaping @Sendable () -> Void,
                macModel: String? = nil, appVersion: String? = nil, privateNetworkAddresses: @escaping @Sendable () -> [String] = { [] },
                lockDelay: @escaping @Sendable () -> Int = { 0 }, saveLockDelay: @escaping @Sendable (Int) -> Void = { _ in },
                power: (@Sendable (PowerCommand) -> AsyncStream<PowerProgress>)? = nil,
                unlock: (@Sendable (_ password: Data, _ onTyped: @escaping @Sendable () -> Void) async -> UnlockResult)? = nil,
                watchDrags: (@Sendable (_ onDrag: @escaping @Sendable (FileCopy) -> Void) -> DragWatch)? = nil,
                listAppWindows: (@Sendable () async -> [AppWindow])? = nil,
                logsInAutomatically: @escaping @Sendable () -> Bool = { false },
                screenCover: ScreenCoverKeeper? = nil, controlsOnlyChosenApps: @escaping @Sendable () -> Bool = { false }) {
        self.hostName = hostName
        self.systemDescription = systemDescription
        self.macModel = macModel
        self.appVersion = appVersion
        self.privateNetworkAddresses = privateNetworkAddresses
        self.makeScreenCapture = makeScreenCapture
        self.makeVideoEncoder = makeVideoEncoder
        self.sound = sound
        self.cursor = cursor
        self.displays = displays
        self.injector = injector
        self.virtualDisplays = virtualDisplays
        self.terminal = terminal
        self.screenStates = screenStates
        self.lockScreen = lockScreen
        self.wakeDisplay = wakeDisplay
        self.keepSystemAwake = keepSystemAwake
        self.keepDisplayAwake = keepDisplayAwake
        self.muteOutput = muteOutput
        self.switchInputSource = switchInputSource
        self.inputSourceNames = inputSourceNames
        self.missingPermissions = missingPermissions
        self.controlsOnlyChosenApps = controlsOnlyChosenApps
        self.serveClipboard = serveClipboard
        self.serveFiles = serveFiles
        self.watchDrags = watchDrags
        self.listAppWindows = listAppWindows
        self.relaunch = relaunch
        self.lockDelay = lockDelay
        self.saveLockDelay = saveLockDelay
        self.power = power
        self.unlock = unlock
        self.logsInAutomatically = logsInAutomatically
        self.screenCover = screenCover
    }
}

extension HostServices {
    /// 远程的人刚在锁屏界面按过键的话，按的可能正是密码和回车：屏看着还锁着，验证完桌面就敞开了。等到解开，或者过了 `limit` 还锁着，才说得准。
    /// - Parameter actedAt: 他最后一次按键或点击的时刻。
    func waitWhilePasswordIsChecked(since actedAt: UInt64, atMost limit: UInt64) async {
        let waited = LinkClock.now() &- actedAt
        guard waited < limit else { return }
        // 没有它，人走开以后系统会把等待拖长好几倍。
        let lowLatency = LowLatencyActivity(reason: String(localized: "等着锁屏"))
        defer { withExtendedLifetime(lowLatency) {} }
        let unlocked = Task { [screenStates] in for await state in screenStates() where state == .unlocked { return } }
        // 另起一个任务来等：点了「睡眠」就关窗口的，会话不听进度了，睡之前照样要等。
        await Task { await HostSession.wait(for: [unlocked], atMost: .microseconds(Int64(limit - waited))) }.value
        unlocked.cancel()
    }
}

/// 要建的虚拟屏。
public struct VirtualDisplayWish: Equatable, Sendable {
    public var shape: VirtualDisplayShape
    public var framesPerSecond: Int
    public var wantsHDR: Bool

    public init(shape: VirtualDisplayShape, framesPerSecond: Int, wantsHDR: Bool) {
        self.shape = shape
        self.framesPerSecond = framesPerSecond
        self.wantsHDR = wantsHDR
    }
}

public protocol VirtualDisplayMaking: Sendable {
    var isSupported: Bool { get }
    /// 建好并且系统已经认出来才有结果，是它的编号。要求没变时用现有的。
    ///
    /// 返回时就已经排上了队。人一走就 `removeSoon`，要是这时才轮到它，刚排好的撤屏会被它取消，再没有人来撤。
    func show(_ wish: VirtualDisplayWish) -> Task<UInt32, any Error>
    /// 过一会儿没人再要就拆掉。断线重连很快，窗口不该因此被赶到别的屏上。
    func removeSoon()
    /// 同 `removeSoon`，只是不留那一会儿，也不等它拆完。只剩它这一块屏时一样留着，接上别的再拆。
    func removeAtOnce()
    func remove() async
    /// 人另外加的几块照这份名单来：少的建，多的撤，一样的不动。给一个窗口加的，建好就把它搬过来，撤之前送回原处。`onChange` 马上说一次现在有哪几块，以后变了再说。
    func showAdded(_ screens: [AddedScreen], onChange: @escaping @Sendable ([AddedScreenState]) -> Void)
    /// 人另外加的几块现在的编号。刚上线、还没有说过的也在里面。
    var addedDisplays: Set<UInt32> { get }
    /// 键盘交给这块屏上最前面的窗口。锁着屏、窗口还没搬到的，等好了再交。
    func focusFrontWindow(on display: UInt32)
}

/// 远程终端的登录授权：把主控端的公钥写进本用户的允许名单。
public protocol TerminalGranting: Sendable {
    func access(for device: DeviceID) async -> TerminalAccess
    /// 只看它的钥匙在不在名单里，很快。
    func isAuthorized(_ device: DeviceID) async -> Bool
    func authorize(_ publicKey: String, for device: DeviceID) async throws
    /// 连同它开着的终端一起收回。
    func revoke(_ device: DeviceID) async throws
}

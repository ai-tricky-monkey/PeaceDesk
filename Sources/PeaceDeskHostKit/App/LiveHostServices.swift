import ApplicationServices
import PeaceDeskCore
import PeaceDeskLink
import PeaceDeskShare
import Foundation
import IOKit
import Synchronization
import SystemConfiguration

extension HostServices {
    /// 正式运行时用的那一套。整个应用只拼一次：电源、音量、虚拟屏都只能有一份。
    @MainActor static func live(folder: URL, relaunch: @escaping @Sendable () -> Void) -> HostServices {
        let power = PowerKeeper(), volume = HostVolumeKeeper(recordURL: folder.appending(path: "volume.json"))
        let displays = DisplayList { $0 == VirtualDisplayIdentity.vendor }

        // 注入、切输入法、锁屏互相要用：大写锁定键归输入法那边管，而切输入法和锁屏又都要投递按键。
        let capsLock = CapsLockRelay()
        let injector = InputInjector { capsLock.press($0) }
        let inputSources = InputSourceSwitcher(press: { injector.inject($0) }, post: { injector.postPrepared($0) })
        let screen = ScreenLock { injector.inject($0) }
        capsLock.connect { inputSources.pressCapsLock(isDown: $0, isScreenLocked: screen.isLocked) }
        let unlocker = ScreenUnlock(system: .live(wakeDisplay: { power.wakeDisplay() }, untilUnlocked: { for await state in screen.stateChanges() where state == .unlocked { return } }))
        let lockDelay = LockDelaySetting(url: folder.appending(path: "lock-delay"))
        let exclusion = CaptureExclusion(), windows = AppWindowSystem.live(loans: AppWindowLoans(url: folder.appending(path: "app-windows.json")), isScreenLocked: { screen.isLocked })

        let home = FileManager.default.homeDirectoryForCurrentUser
        let picked = PickedFiles(), clipboardFiles = ClipboardFolder.inCaches(for: .general)
        clipboardFiles.removeLeftovers()
        let underPointer = FolderUnderPointer(desktop: home.appending(path: "Desktop"))
        let files = FileServer(roots: [home, URL(fileURLWithPath: "/Volumes")], dropFolder: home.appending(path: "Downloads/PeaceDesk"), picked: picked, clipboard: clipboardFiles,
                               partialsRecord: folder.appending(path: "partial-folders.json")) { place in
            guard let (point, screen) = await injector.locate(PointerPosition(sequence: 0, x: place.x, y: place.y)) else { return nil }
            return await underPointer.find(at: point, on: screen)
        }
        Task.detached(priority: .background) { await files.removeAbandonedPartials() }

        return HostServices(
            hostName: { SCDynamicStoreCopyComputerName(nil, nil) as String? ?? "Mac" },
            systemDescription: [modelName(), systemVersion()].compactMap { $0 }.joined(separator: " · "),
            makeScreenCapture: { onFrame, onState in ScreenCapture(displays: displays, exclusion: exclusion, wakeDisplay: { power.wakeDisplay() }, onFrame: onFrame, onState: onState) },
            sound: SystemSoundCapture(), cursor: CursorWatcher(), displays: displays, injector: injector,
            virtualDisplays: HostVirtualDisplays(keeper: VirtualDisplayKeeper(wake: { await wakeDisplay(power) }, onLost: {}), windows: windows),
            terminal: HostTerminalGrants(),
            screenStates: { screen.stateChanges().map(ScreenState.init) },
            lockScreen: { if case .failed = await screen.lock() { false } else { true } },
            wakeDisplay: { power.wakeDisplay() },
            keepSystemAwake: { if $0 { power.keepSystemAwake() } else { power.allowSystemSleep() } },
            keepDisplayAwake: { isInSession in
                guard isInSession else { return power.sessionEnded() }
                power.sessionStarted()
                Task { @MainActor in inputSources.refreshCapsLockSetting() }
            },
            muteOutput: { mutes in _ = mutes ? await volume.silence() : await volume.restore() },
            switchInputSource: {
                // 锁屏界面不认登录用户的输入法。
                guard !screen.isLocked else { return nil }
                switch await inputSources.switchToNext() {
                case .refused, .nothingToSwitchTo: return nil
                case .pressedShortcut, .selected: break
                }
                // 按的是系统快捷键，名字要过一会儿才变。
                try? await Task.sleep(for: .milliseconds(200))
                return await inputSources.currentName
            },
            inputSourceNames: { inputSources.names() },
            missingPermissions: {
                var missing: Set<HostProblem> = []
                if !CGPreflightScreenCaptureAccess() { missing.insert(.screenRecordingDenied) }
                if !AccessibilityPermission.isGranted { missing.insert(.accessibilityDenied) }
                return missing
            },
            serveClipboard: { channel, directions in
                await ClipboardSync(channel: channel, pasteboard: .general, directions: directions, onLocalCopy: { picked.copied($0, besides: clipboardFiles) }, onEvent: { _ in }).run()
            },
            serveFiles: { await files.serve($0) }, relaunch: relaunch,
            macModel: MacModel.current, appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
            privateNetworkAddresses: { LocalNetwork.privateNetworkAddresses() },
            lockDelay: { lockDelay.seconds }, saveLockDelay: { lockDelay.save($0) },
            power: SystemPower.live.map { $0.carryOut }, unlock: { password, onTyped in
                // 这一下回车不经过 `injector`。不说一声，遮着屏幕时会当成是坐在它前面的人解的锁。
                await unlocker.unlock(with: password, onTyped: {
                    injector.noteConfirmation()
                    onTyped()
                })
            },
            watchDrags: { DragWatch(pasteboard: .drag, picked: picked, onDrag: $0) }, listAppWindows: { await windows.list() },
            // 读不出来就当作会：多锁一次没关系，桌面敞着不行。
            logsInAutomatically: { HostFacts.readAutoLogin() ?? true },
            screenCover: ScreenCoverKeeper(exclusion: exclusion, injector: injector, screenLock: screen),
            controlsOnlyChosenApps: { AccessibilityPermission.isLimitedToChosenApps })
    }

    /// 例如「Mac mini」。
    private static func modelName() -> String? {
        let product = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/product")
        guard product != 0 else { return nil }
        defer { IOObjectRelease(product) }
        let name = IORegistryEntryCreateCFProperty(product, "product-name" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Data
        return name.map { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    private static func systemVersion() -> String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return "macOS \(version.majorVersion).\(version.minorVersion)"
    }

    /// 点亮了才返回，最多等两秒：显示器睡着时系统不让建虚拟屏。
    private static func wakeDisplay(_ power: PowerKeeper) async {
        power.wakeDisplay()
        for _ in 0..<40 where CGDisplayIsAsleep(CGMainDisplayID()) != 0 { try? await Task.sleep(for: .milliseconds(50)) }
    }
}

/// 注入的一方先建好，处理大写锁定的一方后建好，中间靠它接上。
private final class CapsLockRelay: Sendable {
    private let handler = Mutex<@Sendable (Bool) -> Void> { _ in }
    func connect(_ new: @escaping @Sendable (Bool) -> Void) { handler.withLock { $0 = new } }
    func press(_ isDown: Bool) { handler.withLock { $0 }(isDown) }
}

private extension AsyncStream where Element == ScreenLock.State {
    func map(_ transform: @escaping @Sendable (Element) -> ScreenState) -> AsyncStream<ScreenState> {
        AsyncStream<ScreenState> { continuation in
            let forwarding = Task {
                for await state in self { continuation.yield(transform(state)) }
                continuation.finish()
            }
            continuation.onTermination = { _ in forwarding.cancel() }
        }
    }
}

private extension ScreenState {
    init(_ state: ScreenLock.State) {
        self = switch state {
        case .unlocked: .unlocked
        case .locked: .locked
        case .loginWindow: .loginWindow
        }
    }
}

/// 把主控端想要的样子换成系统建得出来的虚拟屏。
struct HostVirtualDisplays: VirtualDisplayMaking {
    let keeper: VirtualDisplayKeeper
    private let added: AddedScreens

    init(keeper: VirtualDisplayKeeper, windows: AppWindowSystem? = nil) { (self.keeper, added) = (keeper, AddedScreens(keeper: keeper, windows: windows)) }

    var isSupported: Bool { keeper.isSupported }
    func show(_ wish: VirtualDisplayWish) -> Task<UInt32, any Error> {
        do { return keeper.startShowing(try Self.request(for: wish)) } catch { return Task { throw error } }
    }
    func removeSoon() { keeper.removeSoon() }
    func removeAtOnce() { keeper.removeSoon(after: .zero) }
    func remove() async { await keeper.remove() }
    func showAdded(_ screens: [AddedScreen], onChange: @escaping @Sendable ([AddedScreenState]) -> Void) { added.show(screens, onChange: onChange) }
    var addedDisplays: Set<UInt32> { Set(keeper.desktop.screens().filter(\.isAdded).map(\.id)) }
    func focusFrontWindow(on display: UInt32) { added.focusFrontWindow(on: display) }

    static func request(for wish: VirtualDisplayWish) throws -> VirtualDisplayRequest {
        try .fitting(width: Double(wish.shape.width), height: Double(wish.shape.height), scale: Double(wish.shape.scale), refreshRate: Double(wish.framesPerSecond), isHDR: wish.wantsHDR)
    }
}

/// 远程终端用的是系统的「远程登录」：授权就是在 `authorized_keys` 里写一行。
struct HostTerminalGrants: TerminalGranting {
    var keys = AuthorizedKeys.ofCurrentUser
    var login = RemoteLogin()
    var files = FileManager.default.homeDirectoryForCurrentUser.appending(path: RemoteLogin.terminalFiles)

    func access(for device: DeviceID) async -> TerminalAccess {
        // 问端口最多要等一秒，不占大家共用的线程。
        let isOn = await withCheckedContinuation { answer in DispatchQueue.global(qos: .userInitiated).async { answer.resume(returning: login.isListening()) } }
        return TerminalAccess(userName: login.userName, hostKeys: login.hostPublicKeys(), isRemoteLoginOn: isOn, isKeyAuthorized: await isAuthorized(device),
                              isForwardingAuthorized: (try? keys.allowsForwarding(for: device)) ?? false)
    }

    func isAuthorized(_ device: DeviceID) async -> Bool { (try? keys.authorizedKey(for: device)) != nil }
    func authorize(_ publicKey: String, for device: DeviceID) async throws { try keys.authorize(publicKey, for: device) }

    func revoke(_ device: DeviceID) async throws {
        try keys.revoke(device)
        try await login.endSessions(of: device)
        try? FileManager.default.removeItem(at: files)
    }
}

import CoreMedia
import PeaceDeskCore
import PeaceDeskHostKit
import PeaceDeskLink
import PeaceDeskMedia
import PeaceDeskShare
import Foundation
import Synchronization

/// 假的被控机：画面是合成的，用软件编码；键鼠和锁屏只记下来，不碰真实的屏幕和输入。
public final class FakeHostMachine: Sendable {
    public struct State: Sendable {
        // 测试安排的
        public var displays: [DisplayInfo]
        public var screen = ScreenState.unlocked
        public var canLock = true
        public var missingPermissions: Set<HostProblem> = []
        public var controlsOnlyChosenApps = false
        public var isContentMoving = true
        /// 内容自己不动，但按一下键、点亮一次屏幕就换一张。
        public var isContentResponsive = false
        /// 画面和正在采的那块屏一样大，换了大小就跟着变。平时都是一个大小，省得每换一块就画一张新的。
        public var drawsDisplaysAtFullSize = false
        /// 熄着的屏录不到画面。
        public var isDisplayAsleep = false
        public var canWakeDisplay = true
        /// 为真时，正在用的编码器都卡死，之后新建的照常。
        public var encoderHangs = false
        /// 新建的也跟着卡死。
        public var newEncodersHang = false
        /// 停止采集时一去不回。
        public var captureHangs = false
        /// 合着盖子睡了多久，微秒。
        public var sleptFor: UInt64 = 0
        public var supportsVirtualDisplays = true
        /// 这几种虚拟屏建不成。
        public var refusesVirtualDisplay: @Sendable (VirtualDisplayWish) -> Bool = { _ in false }
        public var lockDelay = 0
        public var logsInAutomatically = false
        public var supportsPowerCommands = true
        /// 收到电源命令后马上报哪一步，不写的就一声不吭。后面的由测试调 `reportPower`。
        public var powerAnswers: [PowerCommand: PowerProgress] = [.sleepDisplay: .started, .sleep: .committed, .restart: .started, .shutDown: .started]
        public var supportsUnlocking = true
        public var password = "open sesame"
        /// 锁着屏、点亮以后，密码框出不出来。
        public var showsPasswordField = true
        /// 替人解锁时等多久、打多快。启动被控端之前改才有用。
        package var unlockTiming = FakeHostMachine.quickUnlock
        public var canAddScreens = true, addingScreenTakes = Duration.zero
        /// 开着的应用窗口。启动被控端之前就是 nil 的，是还不会列的旧版。
        public var appWindows: [AppWindow]?
        public var listingWindowsTakes = Duration.zero
        /// 搬不动的窗口。
        public var stuckWindows: Set<UInt32> = []
        public var canRevokeTerminals = true, canSwitchInputSource = true
        public var isRemoteLoginOn = true, terminalChecks = 0
        public var macModel: String? = "Mac16,10"
        public var privateNetworkAddresses: [String] = []
        public var screenCover: ScreenCoverKeeper?
        public var hostKeys = ["ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8g"]
        /// 这些事各要多久。
        public var authorizingTakes = Duration.zero, unmutingTakes = Duration.zero, lockingTakes = Duration.zero, unlockingTakes = Duration.zero,
                   makingVirtualDisplayTakes = Duration.zero

        // 会话做过的
        public var captureTarget: CaptureTarget?
        /// 主会话和多开的每块屏各采各的，这里是正在采的每一块。
        public var captures: [UInt32: CaptureTarget] = [:]
        public var rebuilds = 0
        public var events: [InputEvent] = []
        public var moves: [PointerPosition] = []
        /// 取消过的拖放，左键各是在哪按下的。
        public var cancelledDrags: [PointerPosition] = []
        public var aimedDisplay: UInt32?
        public var locks = 0
        public var wakes = 0
        public var relaunches = 0
        public var isCapturingSound = false
        public var soundStarts = 0
        public var isMuted = false
        public var isDisplayKeptAwake = false
        public var isSystemKeptAwake = false
        public var virtualDisplay: VirtualDisplayWish?
        public var virtualDisplaysMade = 0
        /// 要过的每一块，建不成的也在里面。
        public var virtualDisplaysAsked: [VirtualDisplayWish] = []
        /// 说过几次「过一会儿撤掉虚拟屏」。替身自己不会到点去撤。
        public var virtualDisplayRemovalsPlanned = 0
        /// 过一会儿要撤。又有人要它，就不撤了。
        public var isVirtualDisplayRemovalPlanned = false
        public var powerCommands: [PowerCommand] = []
        /// 替人打进密码框、还没按回车的，和按过回车的每一遍。
        public var passwordField = "", submittedPasswords: [String] = []
        /// 人另外要加的几块，建好了的，和没建成、自己没了的。
        public var addedScreens: [AddedScreen] = []
        public var addedDisplays: [Int: DisplayInfo] = [:]
        public var failedAddedScreens: Set<Int> = []
        public var addedScreensMade = 0
        /// 问过几次名单。搬过去的窗口和送回原处的窗口，按先后。送回去的时候锁着屏没有，也记下来。
        public var windowListsAsked = 0, borrowedWindows: [UInt32] = [], returnedWindows: [UInt32] = [], returnedWhileLocked: [Bool] = []
        /// 键盘先后交给过哪几块屏上的窗口。
        public var focusedDisplays: [UInt32] = []
        /// 换过标签页的，现在是哪个窗口。
        fileprivate var switchedWindows: [Int: UInt32] = [:]
        fileprivate var addedScreenProblems: [Int: AddedScreenProblem] = [:]
        public var inputSource = "ABC"
        public var terminalKeys: [DeviceID: String] = [:]
        public var authorizationsBegun = 0
        public var clipboardChannels = 0
        public var clipboardDirections: ClipboardDirections?
        public var fileChannels = 0
        /// 接上真的剪贴板同步和文件服务。没接的只数一数有几条通道。
        public var serveClipboard: (@Sendable (SecureChannel, ClipboardDirections) async -> Void)?
        public var serveFiles: (@Sendable (SecureChannel) async -> Void)?
        /// 看着哪块剪贴板有没有在拖文件。会话开始之前安排好。
        public var watchDrags: (@Sendable (@escaping @Sendable (FileCopy) -> Void) -> DragWatch)?

        fileprivate var onDisplayChange: (@Sendable () -> Void)?
        fileprivate var onAddedChange: (@Sendable ([AddedScreenState]) -> Void)?
        fileprivate var onCursorChange: (@Sendable (CursorState) -> Void)?
        fileprivate var onSound: (@Sendable (CMSampleBuffer, UInt64) -> Void)?
        fileprivate var onSoundFailure: (@Sendable () -> Void)?
        fileprivate var onCaptureState: (@Sendable (CaptureState) -> Void)?
        fileprivate var captureReports: [UInt32: @Sendable (CaptureState) -> Void] = [:]
        fileprivate var screenWatchers: [UUID: AsyncStream<ScreenState>.Continuation] = [:]
        fileprivate var inputSourceWatchers: [UUID: AsyncStream<String>.Continuation] = [:]
        fileprivate var powerReport: AsyncStream<PowerProgress>.Continuation?

        /// 撤掉一块加的屏，搬到上面的窗口送回原处。
        fileprivate mutating func retire(_ slot: Int) {
            let switched = switchedWindows.removeValue(forKey: slot)
            guard addedDisplays.removeValue(forKey: slot) != nil, let window = switched ?? addedScreens.first(where: { $0.slot == slot })?.window else { return }
            returnedWindows.append(window)
            returnedWhileLocked.append(screen == .locked)
        }
    }

    package static let quickUnlock = {
        var timing = UnlockAttempt.Timing()
        (timing.untilReady, timing.untilSettled, timing.betweenKeys, timing.untilRejected, timing.betweenLooks) = (400_000, 20_000, 1_000, 400_000, 5_000)
        return timing
    }()

    public static let virtualDisplayID: UInt32 = 900

    private let state: Mutex<State>
    private let picture: SyntheticScreen

    public init(width: Int = 640, height: Int = 400) {
        picture = SyntheticScreen(width: width, height: height, pages: 2)
        state = Mutex(State(displays: [Self.display(1, width: width, height: height, isMain: true)]))
    }

    public static func display(_ id: UInt32, name: String = "内建显示器", width: Int = 640, height: Int = 400, isMain: Bool = false, isVirtual: Bool = false,
                               framesPerSecond: Int = 60, supportsHDR: Bool = false) -> DisplayInfo {
        DisplayInfo(id: id, name: name, width: width, height: height, refreshRate: Double(framesPerSecond), scale: 2, isMain: isMain, isVirtual: isVirtual, supportsHDR: supportsHDR)
    }

    public var now: State { state.withLock { $0 } }
    public func arrange<Result: Sendable>(_ change: @Sendable (inout State) -> Result) -> Result { state.withLock { change(&$0) } }

    public func setDisplays(_ displays: [DisplayInfo]) {
        let notify = state.withLock { state in
            state.displays = displays
            return state.onDisplayChange
        }
        notify?()
    }

    public func setScreen(_ screen: ScreenState) {
        let watchers = state.withLock { state in
            state.screen = screen
            return Array(state.screenWatchers.values)
        }
        for watcher in watchers { watcher.yield(screen) }
    }

    public func setInputSource(_ name: String) {
        let watchers = state.withLock { state in
            state.inputSource = name
            return Array(state.inputSourceWatchers.values)
        }
        for watcher in watchers { watcher.yield(name) }
    }

    public func setCursor(_ cursor: CursorState) { state.withLock { $0.onCursorChange }?(cursor) }
    /// 和真的采集一样，没人要声音时什么都不做。
    public func play(_ sound: CMSampleBuffer, capturedAt: UInt64) { state.withLock { $0.onSound }?(sound, capturedAt) }
    public func breakSound() { state.withLock { $0.onSoundFailure }?() }
    public func report(_ capture: CaptureState) { state.withLock { $0.onCaptureState }?(capture) }
    /// 重启、关机走到了下一步。会话不听了就没有人知道。
    public func reportPower(_ progress: PowerProgress) { state.withLock { $0.powerReport }?.yield(progress) }

    private func screenStates() -> AsyncStream<ScreenState> {
        AsyncStream { continuation in
            let id = UUID()
            let current = state.withLock { state in
                state.screenWatchers[id] = continuation
                return state.screen
            }
            continuation.yield(current)
            continuation.onTermination = { [self] _ in state.withLock { $0.screenWatchers[id] = nil } }
        }
    }

    private func wakeDisplay() {
        state.withLock {
            $0.wakes += 1
            if $0.canWakeDisplay { $0.isDisplayAsleep = false }
        }
    }

    private func carryOut(_ command: PowerCommand) -> AsyncStream<PowerProgress> {
        let (progress, report) = AsyncStream<PowerProgress>.makeStream()
        let answer = state.withLock { state in
            state.powerCommands.append(command)
            state.powerReport = report
            let answer = state.powerAnswers[command]
            if command == .sleepDisplay || command == .sleep, answer != .failed { state.isDisplayAsleep = true }
            return answer
        }
        if let answer { report.yield(answer) }
        return progress
    }

    /// 和真的一样：密码对了才解锁，过一会儿才看得出来；不对就清空，还锁着。
    private func pressOnLockScreen(_ key: ScreenUnlock.Key) {
        let isRight = state.withLock { state in
            guard key == .enter else {
                if case .character(let character) = key { state.passwordField.unicodeScalars.append(character) }
                return false
            }
            state.submittedPasswords.append(state.passwordField)
            state.passwordField = ""
            return state.submittedPasswords.last == state.password
        }
        guard isRight else { return }
        Task {
            try? await Task.sleep(for: now.unlockingTakes)
            setScreen(.unlocked)
        }
    }

    /// 加一块屏。每加一次换一个编号，撤了再加也不一样。给一个窗口加的，窗口搬过去了才算加好。
    private func add(_ screen: AddedScreen) {
        state.withLock { state in
            guard state.addedScreens.contains(screen) else { return }
            if let window = screen.window {
                let isOpen = state.appWindows?.contains { $0.id == window } == true
                state.addedScreenProblems[screen.slot] = isOpen ? state.stuckWindows.contains(window) ? .windowCannotMove : nil : .windowClosed
            }
            guard state.canAddScreens, state.addedScreenProblems[screen.slot] == nil else {
                state.failedAddedScreens.insert(screen.slot)
                return
            }
            if let window = screen.window { state.borrowedWindows.append(window) }
            state.addedScreensMade += 1
            state.addedDisplays[screen.slot] = Self.display(Self.virtualDisplayID + UInt32(state.addedScreensMade), name: "PeaceDesk \(screen.slot + 1)",
                                                            width: screen.shape.width * screen.shape.scale, height: screen.shape.height * screen.shape.scale, isVirtual: true)
        }
        addedScreensChanged()
    }

    /// 加出来的那块自己没了：持有它的小进程死了。
    public func loseAddedScreen(_ slot: Int) {
        state.withLock {
            $0.retire(slot)
            $0.failedAddedScreens.insert(slot)
        }
        addedScreensChanged()
    }

    /// 一个窗口关掉了。正单独开着的，给它加的那块屏也就撤了。
    public func closeAppWindow(_ id: UInt32) {
        state.withLock { state in
            state.appWindows?.removeAll { $0.id == id }
            for screen in state.addedScreens where screen.window == id && state.addedDisplays[screen.slot] != nil {
                state.addedDisplays[screen.slot] = nil
                state.failedAddedScreens.insert(screen.slot)
                state.addedScreenProblems[screen.slot] = .windowClosed
            }
        }
        addedScreensChanged()
    }

    /// 人在第几块屏上的应用里换了一个标签页：系统就算它是另一个窗口了。
    public func switchAppWindow(in slot: Int, to window: AppWindow) {
        state.withLock { state in
            let old = state.switchedWindows[slot] ?? state.addedScreens.first { $0.slot == slot }?.window
            state.appWindows?.removeAll { $0.id == old }
            state.appWindows?.append(window)
            state.switchedWindows[slot] = window.id
        }
        addedScreensChanged()
    }

    private func addedScreensChanged() {
        let now = now, displays = now.displays.filter { $0.id <= Self.virtualDisplayID } + now.addedScreens.compactMap { now.addedDisplays[$0.slot] }
        if displays != now.displays { setDisplays(displays) }
        let known = now.addedScreens.map(\.slot).filter { now.addedDisplays[$0] != nil || now.failedAddedScreens.contains($0) }
        now.onAddedChange?(known.map { slot in
            let switched = now.switchedWindows[slot].flatMap { window in now.addedScreens.contains { $0.slot == slot && $0.window == window } ? nil : window }
            return AddedScreenState(slot: slot, display: now.addedDisplays[slot]?.id, problem: now.addedScreenProblems[slot], window: switched)
        })
    }

    /// 只有这块屏的采集出了事。
    public func report(_ capture: CaptureState, on display: UInt32) { state.withLock { $0.captureReports[display] }?(capture) }

    public func services(name: String = "书房的 Mac") -> HostServices {
        let unlocker = ScreenUnlock(system: .init(
            readScreen: { [self] in
                let now = now, isLocked = now.screen == .locked, isReady = isLocked && now.showsPasswordField && !now.isDisplayAsleep
                return .init(isLocked: isLocked, showsPasswordField: isReady, isTakingPassword: isReady, isOnScreen: now.screen != .loginWindow)
            },
            wakeDisplay: { [self] in wakeDisplay() }, press: { [self] in pressOnLockScreen($0) },
            untilUnlocked: { [self] in for await state in screenStates() where state == .unlocked { return } }), timing: now.unlockTiming)
        var services = HostServices(
            hostName: { name }, systemDescription: "Mac mini · macOS 26.4",
            makeScreenCapture: { [self] onFrame, onState in Capture(machine: self, picture: picture, onFrame: onFrame, onState: onState) },
            makeVideoEncoder: { [self] settings, bitsPerSecond in
                let canHang = now.newEncodersHang || !now.encoderHangs
                return try SoftwareVideoEncoder(settings: settings, bitsPerSecond: bitsPerSecond) { [self] in canHang && now.encoderHangs }
            },
            sound: Sound(machine: self), cursor: Cursor(machine: self), displays: Displays(machine: self), injector: Injector(machine: self),
            virtualDisplays: VirtualDisplays(machine: self), terminal: Terminal(machine: self),
            screenStates: { [self] in screenStates() },
            lockScreen: { [self] in
                try? await Task.sleep(for: now.lockingTakes)
                let isLocked = state.withLock { state in
                    if state.canLock { state.locks += 1 }
                    return state.canLock
                }
                if isLocked { setScreen(.locked) }
                return isLocked
            },
            wakeDisplay: { [self] in wakeDisplay() },
            keepSystemAwake: { [self] awake in state.withLock { $0.isSystemKeptAwake = awake } },
            keepDisplayAwake: { [self] awake in state.withLock { $0.isDisplayKeptAwake = awake } },
            muteOutput: { [self] mutes in
                if !mutes { try? await Task.sleep(for: now.unmutingTakes) }
                state.withLock { $0.isMuted = mutes }
            },
            switchInputSource: { [self] in
                let next = now.canSwitchInputSource && now.inputSource == "ABC" ? String(localized: "简体拼音") : "ABC"
                setInputSource(next)
                return next
            },
            inputSourceNames: { [self] in
                AsyncStream { continuation in
                    let id = UUID()
                    continuation.yield(state.withLock { state in
                        state.inputSourceWatchers[id] = continuation
                        return state.inputSource
                    })
                    continuation.onTermination = { [self] _ in state.withLock { $0.inputSourceWatchers[id] = nil } }
                }
            },
            missingPermissions: { [self] in state.withLock { $0.missingPermissions } },
            serveClipboard: { [self] channel, directions in
                let serve = state.withLock { state in
                    state.clipboardChannels += 1
                    state.clipboardDirections = directions
                    return state.serveClipboard
                }
                if let serve { await serve(channel, directions) } else { while (try? await channel.receive()) != nil {} }
                state.withLock { $0.clipboardChannels -= 1 }
            },
            serveFiles: { [self] channel in
                let serve = state.withLock { state in
                    state.fileChannels += 1
                    return state.serveFiles
                }
                if let serve { await serve(channel) } else { while (try? await channel.receive()) != nil {} }
                state.withLock { $0.fileChannels -= 1 }
            },
            relaunch: { [self] in state.withLock { $0.relaunches += 1 } },
            macModel: now.macModel, appVersion: "1.2", privateNetworkAddresses: { [self] in now.privateNetworkAddresses },
            lockDelay: { [self] in now.lockDelay }, saveLockDelay: { [self] seconds in state.withLock { $0.lockDelay = seconds } }, watchDrags: now.watchDrags,
            logsInAutomatically: { [self] in now.logsInAutomatically },
            screenCover: now.screenCover, controlsOnlyChosenApps: { [self] in now.controlsOnlyChosenApps }
        )
        if now.supportsPowerCommands { services.power = { [self] in carryOut($0) } }
        if now.supportsUnlocking { services.unlock = { await unlocker.unlock(with: $0, onTyped: $1) } }
        if now.appWindows != nil {
            services.listAppWindows = { [self] in
                state.withLock { $0.windowListsAsked += 1 }
                try? await Task.sleep(for: now.listingWindowsTakes)
                return now.screen == .unlocked ? now.appWindows ?? [] : []
            }
        }
        return services
    }

    // MARK: 替身

    /// 内容在动时每帧滚动 12 行；不动时和真的采集一样，只在开始时给一张。
    private final class Capture: ScreenCapturing, @unchecked Sendable {
        private let machine: FakeHostMachine
        private var picture: SyntheticScreen
        private let onFrame: @Sendable (VideoFrame) -> Void
        private let onState: @Sendable (CaptureState) -> Void
        private var display: UInt32?
        private let queue = DispatchQueue(label: "fake.capture", qos: .userInteractive)
        private var timer: DispatchSourceTimer?
        private var index = 0
        private var needsPicture = true
        private var touches = 0

        init(machine: FakeHostMachine, picture: SyntheticScreen, onFrame: @escaping @Sendable (VideoFrame) -> Void, onState: @escaping @Sendable (CaptureState) -> Void) {
            (self.machine, self.picture, self.onFrame, self.onState) = (machine, picture, onFrame, onState)
            machine.state.withLock { $0.onCaptureState = onState }
        }

        /// 换了屏，原来那块就不采了。
        private func note(_ target: CaptureTarget?) {
            machine.state.withLock {
                $0.captureTarget = target
                if let display { ($0.captures[display], $0.captureReports[display]) = (nil, nil) }
                if let target { ($0.captures[target.display], $0.captureReports[target.display]) = (target, onState) }
            }
            display = target?.display
        }

        func capture(_ target: CaptureTarget) {
            note(target)
            queue.async { [self] in
                needsPicture = true
                timer?.cancel()
                let timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
                timer.schedule(deadline: .now(), repeating: 1 / Double(target.framesPerSecond), leeway: .nanoseconds(0))
                timer.setEventHandler { [unowned self] in
                    let now = machine.now, touches = now.isContentResponsive ? now.events.count + now.wakes : self.touches
                    if now.drawsDisplaysAtFullSize, let shown = now.displays.first(where: { $0.id == target.display }), (shown.width, shown.height) != (picture.width, picture.height) {
                        picture = SyntheticScreen(width: shown.width, height: shown.height, pages: 2)
                        needsPicture = true
                    }
                    guard !now.isDisplayAsleep, now.isContentMoving || needsPicture || touches != self.touches else { return }
                    needsPicture = false
                    self.touches = touches
                    index += 1
                    onFrame(picture.scrolling(index, capturedAt: LinkClock.now()))
                }
                timer.activate()
                self.timer = timer
            }
        }

        func rebuild() {
            machine.state.withLock { $0.rebuilds += 1 }
            queue.async { self.needsPicture = true }
        }

        func stop() {
            while machine.now.captureHangs { usleep(10_000) }
            note(nil)
            queue.sync {
                timer?.cancel()
                timer = nil
            }
        }
    }

    private struct Sound: SoundCapturing {
        let machine: FakeHostMachine
        func start(onSamples: @escaping @Sendable (CMSampleBuffer, UInt64) -> Void, onFailure: @escaping @Sendable () -> Void) {
            machine.state.withLock {
                ($0.isCapturingSound, $0.onSound, $0.onSoundFailure) = (true, onSamples, onFailure)
                $0.soundStarts += 1
            }
        }
        func stop() { machine.state.withLock { ($0.isCapturingSound, $0.onSound, $0.onSoundFailure) = (false, nil, nil) } }
    }

    private struct Cursor: CursorWatching {
        let machine: FakeHostMachine
        func start(onChange: @escaping @Sendable (CursorState) -> Void) {
            machine.state.withLock { $0.onCursorChange = onChange }
            onChange(.hidden)
        }
        func stop() { machine.state.withLock { $0.onCursorChange = nil } }
    }

    private struct Displays: DisplayListing {
        let machine: FakeHostMachine
        func displays() -> [DisplayInfo] { machine.now.displays }
        func start(onChange: @escaping @Sendable () -> Void) { machine.state.withLock { $0.onDisplayChange = onChange } }
        func stop() { machine.state.withLock { $0.onDisplayChange = nil } }
    }

    private struct Injector: InputInjecting {
        let machine: FakeHostMachine
        func aim(at display: UInt32) { machine.state.withLock { $0.aimedDisplay = display } }
        func movePointer(to position: PointerPosition, heldButtons: [UInt8]) { machine.state.withLock { $0.moves.append(position) } }
        func inject(_ event: InputEvent) { machine.state.withLock { $0.events.append(event) } }
        func cancelDrag(releasingAt start: PointerPosition) { machine.state.withLock { $0.cancelledDrags.append(start) } }
    }

    private struct VirtualDisplays: VirtualDisplayMaking {
        let machine: FakeHostMachine
        var isSupported: Bool { machine.now.supportsVirtualDisplays }
        func show(_ wish: VirtualDisplayWish) -> Task<UInt32, any Error> {
            let isRefused = machine.state.withLock { state in
                state.virtualDisplaysAsked.append(wish)
                state.isVirtualDisplayRemovalPlanned = false
                return state.refusesVirtualDisplay(wish)
            }
            return Task { try await make(wish, isRefused: isRefused) }
        }
        private func make(_ wish: VirtualDisplayWish, isRefused: Bool) async throws -> UInt32 {
            guard !isRefused else { throw CocoaError(.featureUnsupported) }
            try await Task.sleep(for: machine.now.makingVirtualDisplayTakes)
            let new = FakeHostMachine.display(FakeHostMachine.virtualDisplayID, name: String(localized: "虚拟屏"), width: wish.shape.width * wish.shape.scale, height: wish.shape.height * wish.shape.scale, isVirtual: true,
                                              framesPerSecond: wish.framesPerSecond, supportsHDR: wish.wantsHDR)
            machine.state.withLock {
                $0.virtualDisplay = wish
                $0.virtualDisplaysMade += 1
            }
            machine.setDisplays(machine.now.displays.filter { $0.id != new.id } + [new])
            return new.id
        }
        func removeSoon() {
            machine.state.withLock {
                $0.virtualDisplayRemovalsPlanned += 1
                $0.isVirtualDisplayRemovalPlanned = true
            }
        }
        func removeAtOnce() { if machine.now.displays.contains(where: { !$0.isVirtual }) { takeDown() } }
        func remove() async { takeDown() }
        private func takeDown() {
            machine.state.withLock { $0.virtualDisplay = nil }
            machine.setDisplays(machine.now.displays.filter { $0.id != FakeHostMachine.virtualDisplayID })
        }
        func showAdded(_ screens: [AddedScreen], onChange: @escaping @Sendable ([AddedScreenState]) -> Void) {
            let (missing, takes) = machine.state.withLock { state in
                state.onAddedChange = onChange
                // 主控端听说换了标签页，跟着改了名单，还是同一块。
                for index in state.addedScreens.indices {
                    guard let window = state.switchedWindows[state.addedScreens[index].slot] else { continue }
                    var renamed = state.addedScreens[index]
                    renamed.window = window
                    if screens.contains(renamed) { state.addedScreens[index] = renamed }
                }
                for old in state.addedScreens where !screens.contains(old) {
                    state.retire(old.slot)
                    state.failedAddedScreens.remove(old.slot)
                    state.addedScreenProblems[old.slot] = nil
                }
                defer { state.addedScreens = screens }
                return (screens.filter { !state.addedScreens.contains($0) }, state.addingScreenTakes)
            }
            machine.addedScreensChanged()
            guard !missing.isEmpty else { return }
            Task { [machine] in
                try? await Task.sleep(for: takes)
                missing.forEach(machine.add)
            }
        }
        /// 主虚拟屏后面的都是另外加的。
        var addedDisplays: Set<UInt32> { Set(machine.now.displays.map(\.id).filter { $0 > FakeHostMachine.virtualDisplayID }) }
        func focusFrontWindow(on display: UInt32) { machine.state.withLock { $0.focusedDisplays.append(display) } }
    }

    private struct Terminal: TerminalGranting {
        let machine: FakeHostMachine
        func access(for device: DeviceID) async -> TerminalAccess {
            machine.state.withLock { $0.terminalChecks += 1 }
            let now = machine.now
            return TerminalAccess(userName: "me", hostKeys: now.hostKeys, isRemoteLoginOn: now.isRemoteLoginOn, isKeyAuthorized: now.terminalKeys[device] != nil,
                                  isForwardingAuthorized: now.terminalKeys[device] != nil)
        }
        func isAuthorized(_ device: DeviceID) async -> Bool { machine.now.terminalKeys[device] != nil }
        func authorize(_ publicKey: String, for device: DeviceID) async throws {
            machine.state.withLock { $0.authorizationsBegun += 1 }
            try await Task.sleep(for: machine.now.authorizingTakes)
            machine.state.withLock { $0.terminalKeys[device] = publicKey }
        }
        func revoke(_ device: DeviceID) async throws {
            guard machine.now.canRevokeTerminals else { throw CocoaError(.fileWriteNoPermission) }
            machine.state.withLock { $0.terminalKeys[device] = nil }
        }
    }
}

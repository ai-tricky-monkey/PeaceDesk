import PeaceDeskCore
import PeaceDeskLink
import PeaceDeskListener
import PeaceDeskMedia
import Foundation
import Synchronization

/// 一次远程控制，从主控端连上到结束。
///
/// 画面、声音和键鼠在各自的实时线程上直接走，不经过这个 actor；它只处理每秒几次的控制消息和状态变化。
actor HostSession {
    enum Ending: Equatable, Sendable {
        /// 主控端的人主动断开。
        case controllerLeft
        /// 断线太久，不等了。`at` 是断线的时刻，可能已经过去很久：中途合上过盖子。
        case connectionLost(at: UInt64)
        /// 被控端这边结束的，已经告诉对方原因。`isRemoteHand` 表示刚刚还在注入键鼠，多半是远端的人点的。
        case byHost(SessionEnding, isRemoteHand: Bool)
    }

    enum Change: Sendable {
        /// 实时通道安静太久，算断线了。
        case lost(at: UInt64)
        case returned
        case problems([HostProblem])
        /// 试了很多次，画面还是恢复不了。
        case pictureCannotRecover
        /// 有画面编出来时，每分钟左右报一次。
        case pictureSent
        /// 这台 Mac 锁了屏，看不看得到画面。
        case lockedPicture(isBlank: Bool)
        /// 主控端要的重启或关机，已经停不下来了。
        case poweringOff
    }

    /// 实时通道安静多久算什么情况，微秒。主控端每 50 毫秒就会发一个包。
    struct Patience: Sendable {
        var untilKeysReleased: UInt64 = 1_000_000
        var untilLost: UInt64 = 3_000_000
        var untilEnded: UInt64 = 33_000_000
        /// 一块屏都没有时，等这么久再自动建虚拟屏。唤醒显示器要一两秒。
        var untilVirtualDisplay: UInt64 = 3_000_000
        /// 要的虚拟屏建了这么久还没好，就先给看真的屏。平时一两秒。
        var untilRealScreen: UInt64 = 3_000_000
        /// 断线后多久锁屏，从发现断线算起。
        var untilLocked = AutoLockPolicy.reconnectGrace
        /// 一帧交给编码器后多久没有结果算卡住了。平时几毫秒，刚建好会话时也不过几百毫秒。
        var untilEncoderStuck: UInt64 = 3_000_000
        /// 在锁屏界面按下回车后，多久还没解开就是密码不对。平时一秒左右，忙的时候更久。
        var untilPasswordChecked: UInt64 = 7_000_000
        /// 锁屏、解锁的消息可能晚到一秒。挨得这么近的画面，说不准是桌面还是锁屏。
        var untilLockIsCertain: UInt64 = 2_000_000
        /// 锁着、正在取画面，这么久一张都没有，才算看不到。
        var untilBlank: UInt64 = 10_000_000
        /// 会话收尾连同等解锁、锁屏最多十三四秒，再久就是哪个系统服务卡死了。
        var untilStuck = Duration.seconds(15)
        var checkInterval = Duration.milliseconds(250)
        /// 睡着的时间也算：断线后合上盖子走开，再打开时应该已经过了三十秒。
        var now: @Sendable () -> UInt64 = { clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / 1_000 }
    }

    private static let remoteHandWindow: UInt64 = 2_000_000
    /// 断得没有这么久，自己连回来的就当还是原来那个窗口，里面留着画面。再久，来的可能是重新打开的，里面什么都没有。
    private static let untilWindowIsBlank: UInt64 = 15_000_000

    private enum Event: Sendable {
        case message(ControllerMessage)
        case channelClosed
        case tick
        case capture(CaptureState)
        case captureDemandChanged
        case encoderFailed
        /// `round` 是第几次开始采集，之前那几次迟到的消息不算。
        case sound(isWorking: Bool, round: Int)
        case cursor(CursorState)
        case displaysChanged
        case screen(ScreenState)
        case inputSource(String)
        case virtualDisplay(VirtualDisplayWish?, id: UInt32?)
        case screenCover(ScreenCoverState, lockFailed: Bool)
        case addedScreens([AddedScreenState])
        case stop(SessionEnding)
    }

    nonisolated let peer: PairedPeer
    nonisolated let startedAt = Date.now
    /// 主控端还在不在。断着的、已经在收尾的都不算。
    nonisolated var isControllerPresent: Bool { presence.load(ordering: .relaxed) }
    /// 主控端的人最后一次按键或点击的时刻。
    nonisolated var actedAt: UInt64 { input.actedAt }
    /// 关着屏，刚断线没有多久。窗口里还留着画面，人按一下就能点亮；断得久了，来的可能是重新打开的窗口，里面什么都没有，人点不亮它。
    nonisolated var isRestingBehindAPicture: Bool { resting.load(ordering: .relaxed) && patience.now() &- activity.heardAt.withLock { $0 } < Self.untilWindowIsBlank }
    /// 关着屏，没有人要看。多开的屏也要跟着停，见 `ScreenFeed`。
    nonisolated var isResting: Bool { resting.load(ordering: .relaxed) }
    /// 主控端让它重启或关机了，还没听说没成。
    nonisolated var isAboutToRestart: Bool { aboutToRestart.load(ordering: .relaxed) }
    private let presence = Atomic(true), resting = Atomic(false), aboutToRestart = Atomic(false)

    private let channel: SecureChannel
    private let services: HostServices
    private let patience: Patience
    private let onChange: @Sendable (Change) -> Void
    private let secret = RealtimeLink.makeSecret()
    private let link: RealtimeLink
    private let sender: VideoSender
    private let input: InputReceiver
    private let capture: any ScreenCapturing
    private let isSameNetwork: Bool
    private let locksWhenDisconnected: Bool
    private let startsResting: Bool

    private let events: AsyncStream<Event>
    private let post: AsyncStream<Event>.Continuation
    private let outbox: AsyncStream<HostMessage>.Continuation
    private let mail: AsyncStream<HostMessage>

    /// 实时线程写，这里读。
    private final class Activity: Sendable {
        let heardAt: Mutex<UInt64>
        let capturedFrames = Atomic(0)
        let frameAt = Atomic<UInt64>(0)
        init(heardAt: UInt64) { self.heardAt = Mutex(heardAt) }
    }
    private let activity: Activity

    private var request: StreamRequest
    private var displays: [DisplayInfo] = []
    /// 其中主窗口自己会去看的。人另外加的几块各有自己的窗口，他点名要看，主窗口才去看。
    private var desktops: [DisplayInfo] = []
    private var displayReport: HostMessage?
    private var showing: UInt32?
    private var captureTarget: CaptureTarget?
    /// 多开的屏也要照着画，见 `ScreenFeed`。
    nonisolated let drawsCursor = Atomic(false)
    /// 没有它，后台进程的定时器会被系统拉长到上百毫秒。
    private var lowLatency: LowLatencyActivity? = LowLatencyActivity(reason: String(localized: "正在被远程控制"))
    /// 正在采集声音，按这个码率编码。
    private var soundBitRate: Int?
    private var soundRound = 0
    private var isMuted = false
    private var muting: Task<Void, Never>?

    private var virtualDisplay: UInt32?
    /// `virtualDisplay` 是照它建的。
    private var shownWish: VirtualDisplayWish?
    /// 建不成的不再一遍遍试。人点了「再试一次」、换了要求、显示器又变了，才重新来。
    private var failedWishes: [VirtualDisplayWish] = []
    private var isChangingVirtualDisplay = false
    /// 最近一次是什么时候开始建的。
    private var buildingSince: UInt64?
    /// 建过，或者试过：不要的时候得去撤一次。
    private var mayHaveVirtualDisplay = false
    /// 上一次会话留下的虚拟屏，各认一次。撤不掉的不能一遍遍去撤。
    private var claimedDisplays: Set<UInt32> = []
    private var noDisplaySince: UInt64?
    /// 上次告诉主控端的。
    private var addedScreens: [AddedScreenState] = []
    private var isListingAppWindows = false

    /// 主控端让关了屏，或者让睡了。从这时起不采集也不点亮，直到有人再动键鼠。
    private var restingSince: UInt64? { didSet { resting.store(restingSince != nil, ordering: .relaxed) } }
    private var powering: Task<Void, Never>?
    private var powerRound = 0
    private var unlocking: Task<Void, Never>?

    private var missingPermissions: Set<HostProblem> = []
    /// 上次告诉主控端的。
    private var controlsOnlyChosenApps = false
    private var captureProblem: HostProblem?
    private var otherProblems: Set<HostProblem>
    /// 还没报过时是 nil：一切正常也要报一次，被控端的界面可能还挂着上一次会话的。
    private var publishedProblems: [HostProblem]?
    /// 上次告诉主控端的。只差一处，见 `publishProblems`。
    private var toldProblems: [HostProblem]?
    private var lockedPicture: LockedPictureWatch

    /// 上次告诉主控端的。
    private var terminal: TerminalAccess?
    private var terminalChange: Task<Void, Never>?
    private var inputSource: String?
    /// 上次告诉主控端的。
    private var addresses: [String] = []

    private var ticks = 0
    private var lastStatistics = VideoSender.Statistics()
    private var lastStatisticsAt = LinkClock.now()
    private var lastCounters = RealtimeLink.Counters()
    private var lastPictureReportAt: UInt64?

    /// - Parameters:
    ///   - lockFailed: 上一次断开后没能锁上屏，要让这次连上的人知道。
    ///   - locksWhenDisconnected: 被控端关掉了「断开后锁屏」时，多久锁屏也就没有可改的。
    ///   - startsResting: 关着屏的时候断了一下，自己又连回来的。没有人要看，接着关着，等有人动键鼠。
    init(channel: SecureChannel, peer: PairedPeer, request: StreamRequest, services: HostServices, lockFailed: Bool = false, locksWhenDisconnected: Bool = true,
         startsResting: Bool = false, patience: Patience = Patience(), onChange: @escaping @Sendable (Change) -> Void) throws {
        guard let local = channel.localAddress(port: LinkPorts.session) else { throw LinkError.closed }
        let remote = channel.remoteAddress(port: 0)
        self.channel = channel
        self.peer = peer
        self.request = request
        self.services = services
        self.patience = patience
        self.onChange = onChange
        activity = Activity(heardAt: patience.now())
        otherProblems = lockFailed ? [.lockFailed] : []
        lockedPicture = LockedPictureWatch(untilCertain: patience.untilLockIsCertain, untilBlank: patience.untilBlank)
        self.locksWhenDisconnected = locksWhenDisconnected
        self.startsResting = startsResting
        isSameNetwork = remote.map(LocalNetwork.contains) ?? false
        let (events, post) = AsyncStream<Event>.makeStream()
        (self.events, self.post) = (events, post)
        (mail, outbox) = AsyncStream<HostMessage>.makeStream()

        link = try RealtimeLink.host(on: local, from: remote, secret: secret)
        let sender = VideoSender(link: link, settings: Self.settings(for: request, isSameNetwork: isSameNetwork), makeEncoder: services.makeVideoEncoder,
                                 onDemand: { _ in post.yield(.captureDemandChanged) }, onProblem: { _ in post.yield(.encoderFailed) })
        self.sender = sender
        input = InputReceiver(link: link, injector: services.injector, drags: services.watchDrags? { [outbox] in outbox.yield(.dragging($0)) })
        capture = services.makeScreenCapture({ [activity] frame in
            activity.capturedFrames.add(1, ordering: .relaxed)
            activity.frameAt.store(frame.capturedAt, ordering: .relaxed)
            sender.submit(frame)
        }, { state in
            // 要在下一帧到来之前忘掉，排到事件队列里就可能把恢复后的第一张画面一起丢了。
            if state != .running { sender.forgetPicture() }
            post.yield(.capture(state))
        })
    }

    static func settings(for request: StreamRequest, isSameNetwork: Bool) -> VideoSender.Settings {
        let isLocal = switch request.quality {
        case .automatic: isSameNetwork
        case .sharp: true
        case .economical: false
        }
        // 几块屏一起看时，编码器和线路都要分着用：前面那块最多 60 帧，后面的 30 帧。
        let share = min(1, max(0.1, request.share ?? 1)), most = request.share == nil ? 120 : share < 0.5 ? 30 : 60
        return .init(framesPerSecond: min(max(request.framesPerSecond, 10), most), isLocal: isLocal, staysEconomical: request.quality == .economical, share: share)
    }

    /// 结束这次会话，把原因告诉对方。`run` 会随之返回。
    nonisolated func stop(_ reason: SessionEnding) { post.yield(.stop(reason)) }

    // MARK: 主循环

    /// 一直到会话结束才返回。返回时采集、注入都已经停下，按住的键都已抬起。
    func run() async -> Ending {
        var features: Set<HostFeature> = [.sound, .clipboard, .files]
        if services.virtualDisplays.isSupported { features.insert(.virtualDisplay) }
        addresses = services.privateNetworkAddresses()
        send(.welcome(HostWelcome(name: services.hostName(), system: services.systemDescription, realtimePort: link.localPort, realtimeSecret: secret, features: features,
                                  model: services.macModel, appVersion: services.appVersion, addresses: addresses, abilities: abilities)))
        if locksWhenDisconnected { send(.lockDelay(seconds: services.lockDelay())) }
        // 上一台还遮着的，接着用。
        services.screenCover?.report { [post] in post.yield(.screenCover($0, lockFailed: $1)) }
        if startsResting {
            restingSince = LinkClock.now()
            input.ignoreEverything(true)
        } else {
            services.wakeDisplay()
            services.keepDisplayAwake(true)
        }

        let sending = Task { [channel, mail] in
            for await message in mail { try? await channel.send(json: message) }
        }
        let reading = Task { [channel, post] in
            while case .message(let data)? = try? await channel.receive() {
                if let message = SessionCoding.decode(ControllerMessage.self, from: data) { post.yield(.message(message)) }
            }
            post.yield(.channelClosed)
        }
        let watching = Task { [services, post] in
            for await state in services.screenStates() { post.yield(.screen(state)) }
        }
        let naming = Task { [services, post] in
            for await name in services.inputSourceNames() { post.yield(.inputSource(name)) }
        }
        let ticking = Task { [post, patience] in
            while !Task.isCancelled {
                try? await Task.sleep(for: patience.checkInterval)
                post.yield(.tick)
            }
        }
        link.start { [activity, sender, input, patience] packet in
            activity.heardAt.withLock { $0 = patience.now() }
            if !sender.handle(packet) { _ = input.handle(packet) }
        }
        services.cursor.start { [post] in post.yield(.cursor($0)) }
        services.displays.start { [post] in post.yield(.displaysChanged) }
        refreshPermissions()
        applyRequest()
        Task { await reportTerminal() }

        var ending = Ending.connectionLost(at: patience.now())
        for await event in events {
            guard let decided = handle(event) else { continue }
            ending = decided
            break
        }

        presence.store(false, ordering: .relaxed)
        watching.cancel()
        naming.cancel()
        ticking.cancel()
        await release()
        // 对方可能已经不在了，不为一句告别拖住下一次连接。
        outbox.finish()
        Task { [channel, ending] in
            let deadline = Task {
                try await Task.sleep(for: .milliseconds(500))
                channel.close()
            }
            await sending.value
            // 说了为什么结束的，等对方听到以后先挂断。说完就挂的话，对方要是正好在发东西，系统会把这一句一起丢掉，它又会自己连回来。
            if case .byHost = ending { await reading.value }
            deadline.cancel()
            channel.close()
            reading.cancel()
        }
        return ending
    }

    private var abilities: Set<HostAbility> {
        var abilities: Set<HostAbility> = [.revealsFiles, .storesIntoChosenFolder, .findsFolderUnderPointer, .copiesFiles, .forwardsPorts, .extraScreens, .trackpadGestures]
        if locksWhenDisconnected { abilities.insert(.lockDelay) }
        if services.power != nil { abilities.insert(.power) }
        if canUnlock { abilities.insert(.unlock) }
        if services.watchDrags != nil { abilities.insert(.dragsFiles) }
        if services.screenCover != nil { abilities.insert(.coversScreen) }
        if services.virtualDisplays.isSupported { abilities.insert(.addsScreens) }
        if canMoveAppWindows { abilities.insert(.movesAppWindows) }
        return abilities
    }

    private func release() async {
        // 只是不再听进度，已经开始的照样做完。
        powering?.cancel()
        unlocking?.cancel()
        capture.stop()
        services.sound.stop()
        services.cursor.stop()
        services.displays.stop()
        input.stop()
        sender.stop()
        link.close()
        services.virtualDisplays.removeSoon()
        services.keepDisplayAwake(false)
        request.mutesHost = false
        updateMuting()
        // 密码打完了还不知道对不对。这时去锁屏，屏还锁着，等于没锁，过一会儿桌面就敞开了。
        await Self.wait(for: [unlocking], atMost: .seconds(7))
        lowLatency = nil
        // 授权没写完就去取消配对，迟到的那一笔会把钥匙写回去。
        await Self.wait(for: [muting, terminalChange], atMost: .seconds(1))
    }

    /// 声音服务可能卡死，不能让下一次连接也跟着等下去。
    static func wait(for tasks: [Task<Void, Never>?], atMost limit: Duration) async {
        let (isDone, done) = AsyncStream<Void>.makeStream()
        Task {
            for task in tasks { await task?.value }
            done.finish()
        }
        Task {
            try? await Task.sleep(for: limit)
            done.finish()
        }
        for await _ in isDone {}
    }

    private func send(_ message: HostMessage) { outbox.yield(message) }

    /// 返回非 nil 表示会话结束。
    private func handle(_ event: Event) -> Ending? {
        switch event {
        case .message(let message):
            return handle(message)
        case .channelClosed:
            // 控制通道断了但实时通道还通着时照常传画面，主控端会自己重新连上来。
            break
        case .tick:
            return tick()
        case .capture(let state):
            // 已经不采集了，这是之前的。
            guard captureTarget != nil else { break }
            captureProblem = switch state {
            case .running: nil
            case .recovering: .pictureRecovering
            case .failed(let problem): problem
            // 旧版的主控端也认得这一条。
            case .stoppedByPerson: .captureFailed
            }
            publishProblems()
            if state == .failed(.captureFailed), publishedProblems?.contains(.captureFailed) == true { onChange(.pictureCannotRecover) }
        case .captureDemandChanged:
            updateCapture()
        case .encoderFailed:
            otherProblems.insert(.encoderFailed)
            publishProblems()
        case .sound(let isWorking, let round):
            guard round == soundRound else { break }
            if isWorking { otherProblems.remove(.soundFailed) } else { otherProblems.insert(.soundFailed) }
            publishProblems()
        case .cursor(let state):
            send(.cursor(state))
            drawsCursor.store(state == .drawnInPicture, ordering: .relaxed)
            updateCapture()
        case .displaysChanged:
            refreshDisplays()
        case .screen(let state):
            lockedPicture.screenChanged(to: state, at: LinkClock.now())
            // 解了锁，先改口再说。反过来的话，那边会闪一下「拿不到屏幕画面」。
            if state == .unlocked { publishProblems() }
            send(.screen(state))
            if state != .unlocked { lockFinished(true) }
        case .inputSource(let name):
            guard name != inputSource else { break }
            inputSource = name
            send(.inputSource(name: name))
        case .virtualDisplay(let wish, let id):
            isChangingVirtualDisplay = false
            if let wish, id == nil { failedWishes.append(wish) }
            // 没换成的，原来那块还在就接着用。丢开它的话，没接显示器的 Mac 上会再建一块谁也没要的，窗口全挪一遍。
            if wish == nil || id != nil || !services.displays.displays().contains(where: { $0.id == virtualDisplay }) { (shownWish, virtualDisplay) = (id == nil ? nil : wish, id) }
            refreshDisplays()
        case .screenCover(let state, let couldNotLock):
            send(.screenCover(state))
            if couldNotLock { lockFinished(false) }
        case .addedScreens(let screens):
            guard screens != addedScreens else { break }
            addedScreens = screens
            send(.addedScreens(screens))
        case .stop(let reason):
            send(.goodbye(reason))
            return .byHost(reason, isRemoteHand: LinkClock.now() &- input.injectedAt < Self.remoteHandWindow)
        }
        return nil
    }

    private func handle(_ message: ControllerMessage) -> Ending? {
        switch message {
        case .show(let new):
            guard new != request else { break }
            if new.virtualDisplay != request.virtualDisplay { failedWishes = [] }
            // 窗口又打开了，或者换了一块屏：有人要看。
            let isWanted = new.isWatching && (!request.isWatching || new.display != request.display)
            request = new
            if isWanted { stopResting() }
            applyRequest()
        case .switchInputSource:
            // 主控端多半是用快捷键切的，那几个键还按着，会和这边的快捷键混在一起。
            input.releaseAll()
            Task { [services, post] in
                if let name = await services.switchInputSource() { post.yield(.inputSource(name)) }
            }
        case .lockScreen:
            Task { await lockScreen() }
        case .rebuildPicture:
            stopResting()
            services.wakeDisplay()
            failedWishes = []
            updateVirtualDisplay()
            publishProblems()
            capture.rebuild()
            // 声音走的是另一条采集，没声音时也只有这一个办法。
            soundBitRate = nil
            updateSound()
        case .authorizeTerminal(let key): changeTerminal { try await $0.authorize(key, for: $1) }
        case .revokeTerminal: changeTerminal { try await $0.revoke($1) }
        case .setLockDelay(let seconds):
            guard locksWhenDisconnected, AutoLockPolicy.delayChoices.contains(seconds) else { break }
            services.saveLockDelay(seconds)
            send(.lockDelay(seconds: services.lockDelay()))
        case .power(let command): carryOut(command)
        case .unlock(let password): unlockScreen(with: password)
        case .takeDrag(let copy): input.takeDrag(copy)
        case .setScreenCover(let isOn): if isOn { services.screenCover?.cover() } else { services.screenCover?.uncover() }
        case .listAppWindows: listAppWindows()
        case .focusFrontWindow(let display): services.virtualDisplays.focusFrontWindow(on: display)
        case .goodbye:
            return .controllerLeft
        }
        return nil
    }

    /// 一个接一个做，连着点两下时最后一次说了算。
    private func changeTerminal(_ change: @escaping @Sendable (any TerminalGranting, DeviceID) async throws -> Void) {
        let changing = Task { [services, peer, earlier = terminalChange] in
            await earlier?.value
            try? await change(services.terminal, peer.id)
        }
        terminalChange = changing
        Task {
            await changing.value
            await reportTerminal()
        }
    }

    /// 等正在写的终端授权写完。会话收尾时最多只等一秒。
    func finishTerminalChange() async { await terminalChange?.value }

    // MARK: 锁屏、解锁和电源

    /// 返回是否真的锁上了。
    @discardableResult
    private func lockScreen() async -> Bool {
        // 正在替人解锁的先收手，不然刚锁完又被它解开。
        unlocking?.cancel()
        await unlocking?.value
        await services.waitWhilePasswordIsChecked(since: input.actedAt, atMost: patience.untilPasswordChecked)
        let isLocked = await services.lockScreen()
        lockFinished(isLocked)
        return isLocked
    }

    private func lockFinished(_ isLocked: Bool) {
        if isLocked { otherProblems.remove(.lockFailed) } else { otherProblems.insert(.lockFailed) }
        publishProblems()
    }

    /// 没有辅助功能授权时，字打不进去，最后只会当成密码不对。
    private var canUnlock: Bool { services.unlock != nil && !services.missingPermissions().contains(.accessibilityDenied) }

    private func unlockScreen(with password: Data) {
        // 上一遍还没完，等它的结果。
        guard unlocking == nil else { return }
        // 断着的时候不打：没有人在看，等到了时候去锁屏，屏还锁着，接着又被解开，就没有人再锁它了。
        guard isControllerPresent, canUnlock, let unlock = services.unlock else { return send(.unlock(.notReady)) }
        stopResting()
        input.ignoreKeys(true)
        unlocking = Task { [input] in
            let result = await unlock(password) { input.ignoreKeys(false) }
            input.ignoreKeys(false)
            unlocking = nil
            send(.unlock(result))
        }
    }

    private func carryOut(_ command: PowerCommand) {
        guard let power = services.power else { return }
        let turnsOffScreen = command == .sleepDisplay || command == .sleep
        // 有应用拦下来问要不要保存，得在画面里点。
        if !turnsOffScreen {
            stopResting()
            aboutToRestart.store(true, ordering: .relaxed)
        }
        // 后一条说了算，前一条走到哪一步不用再报。
        powering?.cancel()
        powerRound += 1
        powering = Task { [round = powerRound] in
            if turnsOffScreen {
                let isLocked = await lockScreen()
                guard round == powerRound else { return }
                // 屏幕黑了，人也就不看了。没锁上就不往下做，桌面不能敞着。
                guard isLocked else { return send(.power(.failed)) }
                // 刚点完就关了窗口的，照样做完，只是没有画面要停了。
                if !Task.isCancelled { rest() }
            }
            for await progress in power(command) where !Task.isCancelled {
                send(.power(progress))
                if progress == .failed, turnsOffScreen { stopResting() }
                guard !turnsOffScreen else { continue }
                if progress == .committed { onChange(.poweringOff) }
                if progress == .cancelled || progress == .failed { aboutToRestart.store(false, ordering: .relaxed) }
            }
        }
    }

    /// 屏幕一关，采集就会出错，它自己又会去把屏幕点亮。所以关之前先停下来。
    private func rest() {
        restingSince = LinkClock.now()
        input.ignoreEverything(true)
        services.keepDisplayAwake(false)
        updateCapture()
    }

    /// 又有人要用了：点亮屏幕，接着送画面。
    private func stopResting() {
        guard restingSince != nil else { return }
        restingSince = nil
        input.ignoreEverything(false)
        services.wakeDisplay()
        services.keepDisplayAwake(true)
        refreshDisplays()
    }

    // MARK: 定时

    private func tick() -> Ending? {
        let heardAt = activity.heardAt.withLock { $0 }, silence = patience.now() &- heardAt, lostAt = heardAt &+ patience.untilLost
        if silence >= patience.untilKeysReleased { input.releaseAll() }
        let isPresent = silence < patience.untilLost
        if presence.exchange(isPresent, ordering: .relaxed) != isPresent { onChange(isPresent ? .returned : .lost(at: lostAt)) }
        if silence >= patience.untilEnded { return .connectionLost(at: lostAt) }
        services.screenCover?.controllerHasBeenSilent(for: silence)

        let now = LinkClock.now()
        // 看的是报出去的问题：熄着屏、关着窗口、没有授权、有人点了停止共享，都不在「正在恢复画面」里，没有画面也怪不到锁屏头上。
        if isPresent, let isBlank = lockedPicture.conclusion(at: now, frameAt: activity.frameAt.load(ordering: .relaxed), isWaiting: publishedProblems?.contains(.pictureRecovering) == true) {
            onChange(.lockedPicture(isBlank: isBlank))
            publishProblems()
        }
        ticks += 1
        if ticks % 4 == 0 { reportStatistics(at: now) }
        if ticks % 8 == 0 { refreshPermissions() }
        if ticks % 40 == 0 { reportAddresses() }
        // 开着以后就不再查：每查一次系统都会起一个 sshd。没开时没有人在听，查了也没有负担。刚打开时主机钥匙还没生成，要再查一次。
        if ticks % 12 == 0, let terminal, !terminal.isRemoteLoginOn || terminal.hostKeys.isEmpty { Task { await reportTerminal() } }
        if let since = restingSince {
            if input.actedAt > since { stopResting() }
        } else if isWithoutDisplay {
            updateVirtualDisplay()
            publishProblems()
        } else if showing == nil, chosenDisplay != nil {
            refreshDisplays()
        }
        return nil
    }

    /// 私有网络可能是连上以后才打开的。
    private func reportAddresses() {
        let current = services.privateNetworkAddresses()
        guard current != addresses else { return }
        addresses = current
        send(.addresses(current))
    }

    private func reportTerminal() async {
        let access = await services.terminal.access(for: peer.id)
        guard access != terminal else { return }
        terminal = access
        send(.terminal(access))
    }

    private func reportStatistics(at now: UInt64) {
        let current = sender.statistics, seconds = Double(max(now &- lastStatisticsAt, 1)) / 1_000_000
        func perSecond(_ count: Int) -> Int { Int((Double(count) / seconds).rounded()) }
        send(.statistics(HostStatistics(width: current.width, height: current.height, capturedFrames: perSecond(activity.capturedFrames.exchange(0, ordering: .relaxed)),
                                        encodedFrames: perSecond(current.frames - lastStatistics.frames), targetFrames: current.framesPerSecond,
                                        encodeMicroseconds: Int(current.encodeMicroseconds), bitsPerSecond: perSecond((current.bytes - lastStatistics.bytes) * 8),
                                        isEconomical: current.toleratesLoss)))
        if current.frames > lastStatistics.frames {
            otherProblems.remove(.encoderFailed)
            if lastPictureReportAt.map({ now &- $0 >= 60_000_000 }) ?? true {
                lastPictureReportAt = now
                onChange(.pictureSent)
            }
        } else if let since = current.encodingSince, now > since, now - since >= patience.untilEncoderStuck {
            otherProblems.insert(.encoderFailed)
        }

        // 没有「本地网络」授权时，本机一个包也发不出去，而控制通道是对方连进来的，照样通。
        let counters = link.counters
        if counters.sent > lastCounters.sent {
            otherProblems.remove(.localNetworkDenied)
        } else if counters.sendFailures >= lastCounters.sendFailures + 5 {
            otherProblems.insert(.localNetworkDenied)
        }
        (lastStatistics, lastStatisticsAt, lastCounters) = (current, now, counters)
        publishProblems()
    }

    private func refreshPermissions() {
        let couldNotRecord = missingPermissions.contains(.screenRecordingDenied)
        missingPermissions = services.missingPermissions()
        // 采集被拒之后不会自己再试。
        if couldNotRecord, !missingPermissions.contains(.screenRecordingDenied) { capture.rebuild() }
        let isLimited = missingPermissions.contains(.accessibilityDenied) && services.controlsOnlyChosenApps()
        if isLimited != controlsOnlyChosenApps {
            controlsOnlyChosenApps = isLimited
            send(.controlsOnlyChosenApps(isLimited))
        }
        updateSound()
        publishProblems()
    }

    private func publishProblems() {
        var all = missingPermissions.union(otherProblems)
        if let captureProblem { all.insert(captureProblem) }
        if let askedWish, failedWishes.contains(askedWish) { all.insert(.virtualDisplayFailed) }
        // 还能自己建一块的，就不说没有显示器。
        if isWithoutDisplay, showing == nil, !isChangingVirtualDisplay, wish == nil || wish == shownWish { all.insert(.noDisplay) }
        // 没有屏或没有授权时采集当然也恢复不了，只说根本原因。
        if all.contains(.noDisplay) || all.contains(.screenRecordingDenied) { all.subtract([.pictureRecovering, .captureFailed]) }
        let list = HostProblem.allCases.filter(all.contains)
        // 锁着就没有画面的，再说「正在恢复」，人会对着锁屏前的桌面一直等，其实要他换个办法去解锁。
        let told = lockedPicture.isOutOfSight ? list.map { $0 == .pictureRecovering ? .captureFailed : $0 } : list
        if told != toldProblems {
            toldProblems = told
            send(.problems(told))
        }
        guard list != publishedProblems else { return }
        publishedProblems = list
        onChange(.problems(list))
    }

    // MARK: 照主控端的要求做

    private func applyRequest() {
        sender.apply(Self.settings(for: request, isSameNetwork: isSameNetwork))
        updateSound()
        updateMuting()
        refreshDisplays()
        // 断线重连时名单没变，就都还留着。换了一台来控制，它的名单里没有，也就撤了。
        services.virtualDisplays.showAdded(request.addedScreens ?? []) { [post] in post.yield(.addedScreens($0)) }
    }

    private var canMoveAppWindows: Bool { services.listAppWindows != nil && services.virtualDisplays.isSupported && !services.missingPermissions().contains(.accessibilityDenied) }

    private func listAppWindows() {
        // 上一份还在列，等它就好。
        guard !isListingAppWindows, let list = services.listAppWindows else { return }
        isListingAppWindows = true
        Task {
            let windows = await list()
            isListingAppWindows = false
            send(.appWindows(windows))
        }
    }

    /// 声音在采集的线程上编码，直接发出去，不经过这个 actor。断了由采集那边自己重试。
    private func updateSound() {
        let wanted: Int? = if request.playsSound, !missingPermissions.contains(.screenRecordingDenied) {
            Self.settings(for: request, isSameNetwork: isSameNetwork).isLocal ? 128_000 : 64_000
        } else { nil }
        guard wanted != soundBitRate else { return }
        soundBitRate = wanted
        soundRound += 1
        services.sound.stop()
        otherProblems.remove(.soundFailed)
        guard let wanted else { return }
        do {
            let sender = try AudioStreamSender(bitRate: wanted) { [link] in link.send($0) }, isWorking = WorkingFlag { [post, soundRound] in post.yield(.sound(isWorking: $0, round: soundRound)) }
            services.sound.start(onSamples: { samples, capturedAt in isWorking.update(sender.append(samples, capturedAt: capturedAt)) },
                                 onFailure: { isWorking.update(false) })
        } catch {
            otherProblems.insert(.soundFailed)
        }
    }

    /// 每秒来一百次，只在好坏变了的时候才说一声。
    private final class WorkingFlag: Sendable {
        private let isWorking = Atomic(true)
        private let onChange: @Sendable (Bool) -> Void
        init(onChange: @escaping @Sendable (Bool) -> Void) { self.onChange = onChange }
        func update(_ new: Bool) { if isWorking.exchange(new, ordering: .relaxed) != new { onChange(new) } }
    }

    private func updateMuting() {
        guard request.mutesHost != isMuted else { return }
        isMuted = request.mutesHost
        // 一个接一个做，连着点两下时最后一次说了算。
        muting = Task { [services, isMuted, earlier = muting] in
            await earlier?.value
            await services.muteOutput(isMuted)
        }
    }

    /// 给主控端看哪一块。没有屏，或者它要的虚拟屏还没建好，就是 nil。
    private var chosenDisplay: UInt32? {
        if let virtualDisplay, askedWish != nil || wish != nil, displays.contains(where: { $0.id == virtualDisplay }) { return virtualDisplay }
        if wish != nil {
            // 正在换大小，或者断开久了再连回来：旧的撤了，新的还没报来，这时系统会把主屏来回换几下。认准虚拟屏，不能闪一下真的屏：
            // 画面会跳，主控端还会当成主窗口换过去看它了，把正开着它的另一个窗口关掉。
            if let new = desktops.first(where: { $0.isVirtual && ($0.isMain || isChangingVirtualDisplay) }) { return new.id }
            // 眼前这块还在就先看着它。什么都还没给看的，等虚拟屏建好。
            if !displays.contains(where: { $0.id == showing }), buildingSince.map({ LinkClock.now() &- $0 < patience.untilRealScreen }) ?? true { return nil }
        }
        if let wanted = request.display, displays.contains(where: { $0.id == wanted }) { return wanted }
        return desktops.first?.id
    }

    private func refreshDisplays() {
        // 关着屏时看到的不算数，点亮以后会再看一遍。
        guard restingSince == nil else { return }
        let hadVirtualDisplay = displays.contains { $0.id == virtualDisplay }
        // 前后各问一次，当中刚上线的、刚没了的都不会认错。
        var added = services.virtualDisplays.addedDisplays
        displays = services.displays.displays()
        added.formUnion(services.virtualDisplays.addedDisplays)
        desktops = displays.filter { !added.contains($0.id) }
        // 持有它的小进程崩了，或者系统把它收走了：忘掉它，下面会照原样再建一块。
        if hadVirtualDisplay, !isChangingVirtualDisplay, !displays.contains(where: { $0.id == virtualDisplay }) { (virtualDisplay, shownWish, buildingSince) = (nil, nil, nil) }
        // 上一次会话留下的，正等着撤。这次没有人要、又有真的屏，下面马上就撤，别让人对着它干了一会儿活再撤。只剩它一块屏时接着用：重建一块，窗口会全挪一遍。
        if !isChangingVirtualDisplay, virtualDisplay == nil, let left = desktops.first(where: \.isVirtual), claimedDisplays.insert(left.id).inserted {
            mayHaveVirtualDisplay = true
            if askedWish == nil, desktops.allSatisfy(\.isVirtual) { (virtualDisplay, shownWish) = (left.id, VirtualDisplayWish(left)) }
        }
        if displays.contains(where: { !$0.isVirtual }) {
            noDisplaySince = nil
        } else if noDisplaySince == nil {
            noDisplaySince = LinkClock.now()
            failedWishes = []
            services.wakeDisplay()
        }
        let chosen = chosenDisplay
        if chosen != showing {
            showing = chosen
            // 编码器里还是上一块屏的画面。
            sender.forgetPicture()
            input.cancelGestures()
            if let chosen { services.injector.aim(at: chosen) }
        }
        let report = HostMessage.displays(displays, showing: showing)
        if report != displayReport {
            displayReport = report
            send(report)
        }
        updateVirtualDisplay()
        updateCapture()
        publishProblems()
    }

    private func updateCapture() {
        var target: CaptureTarget?
        if request.isWatching, restingSince == nil, let display = displays.first(where: { $0.id == showing }) {
            let demand = sender.captureDemand
            target = CaptureTarget(display: display.id, maxWidth: demand.maxWidth, framesPerSecond: demand.framesPerSecond,
                                   wantsHDR: request.wantsHDR && display.supportsHDR, drawsCursor: drawsCursor.load(ordering: .relaxed))
        }
        guard target != captureTarget else { return }
        captureTarget = target
        if let target { return capture.capture(target) }
        capture.stop()
        // 没人在看，也就不用再给最后一张补画质。
        sender.forgetPicture()
        captureProblem = nil
        publishProblems()
    }

    /// 点亮了、也等过了，还是一块真实的屏都没有。
    private var isWithoutDisplay: Bool { noDisplaySince.map { LinkClock.now() &- $0 >= patience.untilVirtualDisplay } ?? false }

    /// 主控端要的虚拟屏。
    private var askedWish: VirtualDisplayWish? {
        request.virtualDisplay.map { VirtualDisplayWish(shape: $0, framesPerSecond: request.framesPerSecond, wantsHDR: request.wantsHDR) }
    }

    /// 现在该有的虚拟屏：主控端要的；没要，或者建不成，又一块真实的屏都没有，就自己补一块。
    private var wish: VirtualDisplayWish? {
        guard services.virtualDisplays.isSupported else { return nil }
        if let askedWish, !failedWishes.contains(askedWish) { return askedWish }
        guard isWithoutDisplay else { return nil }
        // 有了就一直用它。主控端换一块屏就跟着重建的话，窗口会全挪一遍。
        if let shownWish { return shownWish }
        // 和主控端眼前那块屏一样大。旧版不说有多大，也可能大得建不出来，就用最普通的。
        let shapes = [request.localShape, VirtualDisplayShape(width: 1_920, height: 1_080, scale: 2)].compactMap { $0 }
        return shapes.first { shape in !failedWishes.contains { $0.shape == shape && !$0.wantsHDR } }
            .map { VirtualDisplayWish(shape: $0, framesPerSecond: request.framesPerSecond, wantsHDR: false) }
    }

    private func updateVirtualDisplay() {
        // 建一块要一两秒，期间又改了主意就等它完成后再看一次。
        guard !isChangingVirtualDisplay else { return }
        let wish = wish
        if wish == nil {
            guard mayHaveVirtualDisplay, request.virtualDisplay == nil, noDisplaySince == nil else { return }
        } else if wish == shownWish { return }
        isChangingVirtualDisplay = true
        mayHaveVirtualDisplay = wish != nil
        if let wish {
            buildingSince = LinkClock.now()
            let showing = services.virtualDisplays.show(wish)
            Task { [post] in post.yield(.virtualDisplay(wish, id: try? await showing.value)) }
        } else {
            Task { [services, post] in
                await services.virtualDisplays.remove()
                post.yield(.virtualDisplay(nil, id: nil))
            }
        }
    }
}

private extension VirtualDisplayWish {
    /// 已经在的那块是什么样子。
    init(_ display: DisplayInfo) {
        let scale = max(display.scale, 1)
        self.init(shape: VirtualDisplayShape(width: Int(Double(display.width) / scale), height: Int(Double(display.height) / scale), scale: Int(scale)),
                  framesPerSecond: Int(display.refreshRate.rounded()), wantsHDR: display.supportsHDR)
    }
}

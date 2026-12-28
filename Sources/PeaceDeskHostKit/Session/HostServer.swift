import PeaceDeskCore
import PeaceDeskLink
import PeaceDeskListener
import PeaceDeskShare
import Foundation

/// 被控端的总管：监听、认出是谁、保证同一时间只有一个人在控制、断开后替你锁屏。
public actor HostServer {
    public struct Status: Equatable, Sendable {
        public var isAccepting = false
        /// 想监听却没成功的原因，会每隔几秒再试。
        public var listeningFailure: String?
        public var controller: ActiveController?
        /// 正在控制的是哪台配对过的设备。
        public var device: DeviceID?
        /// 上次真的编出画面。
        public var lastPictureAt: Date?
        /// 这一次连着的时候，锁了屏看不看得到画面。没锁过，或者还说不准，是 nil。
        public var isBlankWhenLocked: Bool?
        public var problems: [HostProblem] = []
        public init() {}
    }

    public struct Options: Sendable {
        public var port = LinkPorts.session
        /// 测试时只监听 127.0.0.1，也不对外广播名字。
        public var isLoopbackOnly = false
        public init() {}
    }

    private struct Current {
        var session: HostSession
        var channel: ObjectIdentifier
        var finished: Task<Void, Never>
    }

    private struct SideChannel {
        var channel: SecureChannel
        var isClipboard: Bool
        /// 多看的是哪块屏。
        var screen: UInt32?
        var device: DeviceID
    }

    private static let openingDeadline = Duration.seconds(5)
    private static let listeningRetry = Duration.seconds(5)
    /// 连接证书每天换一张，见 `ConnectionIdentity.hostValidity`。
    private static let certificateRenewal = Duration.seconds(86_400)

    private let identity: DeviceIdentity
    private let peers: PeerStore
    private let services: HostServices
    private let marker: SessionMarker
    private let log: HostLog
    private let options: Options
    private let patience: HostSession.Patience
    private let onStatus: @Sendable (Status) -> Void

    private var status = Status() { didSet { if status != oldValue { onStatus(status) } } }
    private var listener: SecureListener?
    /// 每次开始或停止监听加一，过期的重试据此作废。
    private var listening = 0
    private var policy: AutoLockPolicy
    private var lockCheck: Task<Void, Never>?
    /// 正在锁屏，最多六秒。
    private var locking: Task<Void, Never>?
    private(set) var lockFailed = false
    private var lockWatch: Task<Void, Never>?
    /// 上一次是谁在控制。它主动断开后还回得来，换一台来就得先锁屏。
    private var lastDevice: DeviceID?
    /// 上一次控制的人最后按键或点击的时刻。
    private var lastActedAt: UInt64 = 0
    /// 主控端要的重启或关机，已经停不下来了。
    private var isPoweringOff = false
    /// 上一次会话结束以后，这台 Mac 是不是就要重启了。
    private var wasAboutToRestart = false
    private var current: Current?
    /// 最近一次会话的收尾，连同锁屏。
    private var closing: Task<Void, Never>?
    private var admission: Task<Void, Never>?
    /// 坐在这边的人点过「断开」或「停止」，这些主控端就不能再自己连回来，要等人在那边点。当时断着网的听不到，会一直试。
    private var dismissed: Set<DeviceID> = []
    private var sideChannels: [ObjectIdentifier: SideChannel] = [:]

    public init(identity: DeviceIdentity, peers: PeerStore, services: HostServices, marker: SessionMarker, log: HostLog, locksWhenDisconnected: Bool = true,
                options: Options = Options(), onStatus: @escaping @Sendable (Status) -> Void) {
        self.init(identity: identity, peers: peers, services: services, marker: marker, log: log, locksWhenDisconnected: locksWhenDisconnected, options: options,
                  patience: HostSession.Patience(), onStatus: onStatus)
    }

    init(identity: DeviceIdentity, peers: PeerStore, services: HostServices, marker: SessionMarker, log: HostLog, locksWhenDisconnected: Bool = true,
         options: Options = Options(), patience: HostSession.Patience, onStatus: @escaping @Sendable (Status) -> Void) {
        self.identity = identity
        self.peers = peers
        self.services = services
        self.marker = marker
        self.log = log
        self.options = options
        self.patience = patience
        self.onStatus = onStatus
        policy = AutoLockPolicy(isEnabled: locksWhenDisconnected, grace: patience.untilLocked)
    }

    // MARK: 开关

    /// 应用启动时调一次。上次会话没有正常结束（崩溃、断电）就先把屏锁上。
    public func recoverFromUnfinishedSession() async {
        guard marker.hasUnfinishedSession else { return }
        log.record("上次会话没有正常结束")
        await carryOut(policy.handle(.previousSessionUnfinished, at: patience.now()))
        if !policy.isEnabled { marker.sessionEnded() }
    }

    /// 开始接受连接，返回实际端口；没成功时返回 nil，并在后台接着试。
    @discardableResult
    public func startAccepting() async -> UInt16? {
        listener?.stop()
        listener = nil
        listening += 1
        status.isAccepting = true
        services.keepSystemAwake(true)
        return await listen(attempt: listening)
    }

    /// 断开现在的控制并停止监听，只能在本机恢复。
    public func stopAccepting() async {
        stopListening()
        status.isAccepting = false
        dismissControllers()
        log.record("停止接受连接")
        await end(.stoppedAtHost)
        await lockWithoutWaiting()
        // 收尾的时候可能又点了恢复。
        if !status.isAccepting { services.keepSystemAwake(false) }
    }

    /// 被控端要退出了。
    public func shutDown() async {
        stopListening()
        status.isAccepting = false
        // 有人正在接替时，前一个没有锁屏。等后一个发现这边不再接受，由它来锁。
        await admission?.value
        await end(.hostQuit)
        // 也可能刚刚断开，屏还没锁完。
        await closing?.value
        await lockWithoutWaiting()
        log.flush()
    }

    private func stopListening() {
        listening += 1
        listener?.stop()
        listener = nil
        status.listeningFailure = nil
    }

    private func listen(attempt: Int) async -> UInt16? {
        guard attempt == listening else { return nil }
        do {
            let certificate = try identity.issueConnectionIdentity(validFor: ConnectionIdentity.hostValidity)
            let listener = try SecureListener.session(port: options.port, loopbackOnly: options.isLoopbackOnly, identity: certificate, peers: peers,
                                                      advertisement: options.isLoopbackOnly ? nil : .init(name: services.hostName(), id: identity.id))
            self.listener = listener
            let port = try await listener.start(onChannel: { [weak self] channel in Task { await self?.admit(channel) } },
                                                onRefusal: { [log] address in log.recordRefusedConnection(from: address) },
                                                onFailure: { [weak self] error in Task { await self?.listeningFailed(error, attempt: attempt) } })
            guard attempt == listening else {
                listener.stop()
                return nil
            }
            status.listeningFailure = nil
            log.record("开始接受连接")
            again(after: Self.certificateRenewal, attempt: attempt)
            return port
        } catch {
            listeningFailed(error, attempt: attempt)
            return nil
        }
    }

    private func listeningFailed(_ error: Error, attempt: Int) {
        guard attempt == listening else { return }
        listener?.stop()
        listener = nil
        status.listeningFailure = error.localizedDescription
        log.record("监听失败")
        again(after: Self.listeningRetry, attempt: attempt)
    }

    /// 换证书和失败重试是同一件事：丢掉旧的监听，重新开一个。已经连上的不受影响。
    private func again(after delay: Duration, attempt: Int) {
        Task { [weak self] in
            try? await Task.sleep(for: delay)
            await self?.restartListening(attempt: attempt)
        }
    }

    private func restartListening(attempt: Int) async {
        guard attempt == listening else { return }
        await startAccepting()
    }

    // MARK: 有人连进来

    private func admit(_ channel: SecureChannel) async {
        let deadline = Task {
            try await Task.sleep(for: Self.openingDeadline)
            channel.close()
        }
        defer { deadline.cancel() }
        guard let peer = peers.peer(on: channel), let opening = try? await channel.receive(json: ChannelOpening.self) else { return channel.close() }
        guard SessionProtocol.supported.contains(opening.version) else {
            log.record("版本对不上", device: peer.name, address: channel.remoteAddress)
            guard opening.purpose == .session else { return channel.close() }
            return turnAway(channel, because: .versionMismatch(host: SessionProtocol.version))
        }
        switch opening.purpose {
        case .session:
            guard case .show(let request)? = try? await channel.receive(json: ControllerMessage.self) else { return channel.close() }
            deadline.cancel()
            // 一个接一个来：两台几乎同时连上时，后来的完整地接替先来的。
            admission = Task { [earlier = admission] in
                await earlier?.value
                await begin(channel, peer, request, isAutomatic: opening.isAutomatic ?? false)
            }
        case .clipboard(let toHost, let toController):
            deadline.cancel()
            await serve(channel, isClipboard: true, for: peer) { [services] in
                await services.serveClipboard($0, ClipboardDirections(sendsLocalChanges: toController, appliesRemoteChanges: toHost))
            }
        case .files:
            deadline.cancel()
            await serve(channel, isClipboard: false, for: peer, services.serveFiles)
        case .screen(let request):
            deadline.cancel()
            guard let session = current?.session, let display = request.display else { return channel.close() }
            await serve(channel, isClipboard: false, screen: display, for: peer) { [services, patience] in
                await ScreenFeed(services: services, session: session, patience: patience).serve($0, request)
            }
        }
    }

    /// 说明为什么不让它控制，等它听到以后先挂断，最多半秒。说完就挂的话，它要是正好在发东西，系统会把这一句一起丢掉。
    private func turnAway(_ channel: SecureChannel, because reason: SessionEnding) {
        // 后面排队的不用等它。
        Task {
            let deadline = Task {
                try await Task.sleep(for: .milliseconds(500))
                channel.close()
            }
            defer { deadline.cancel() }
            try? await channel.send(json: HostMessage.goodbye(reason))
            while case .message? = try? await channel.receive() {}
            channel.close()
        }
    }

    private func begin(_ channel: SecureChannel, _ peer: PairedPeer, _ request: StreamRequest, isAutomatic: Bool) async {
        // 排队期间可能被停掉或取消了配对。
        guard mayControl(peer) else { return refuse(channel, from: peer) }
        var startsResting = false
        if isAutomatic {
            if dismissed.contains(peer.id) {
                log.record("在这边断开过，没让它自己连回来", device: peer.name, address: channel.remoteAddress)
                return refuse(channel, from: peer)
            }
            // 它断着的时候，人换了另一台来用。它跟前没有人，不抢，只告诉它。
            if let current, current.session.peer.id != peer.id {
                // 那一台自己也断着，或者正在收尾，就说不上谁在控制。先挂断，它过一会儿会再来。
                guard current.session.isControllerPresent else { return channel.close() }
                log.record("另一台正在控制，没让它自己连回来", device: peer.name, address: channel.remoteAddress)
                return turnAway(channel, because: .takenOver(by: current.session.peer.name, address: status.controller?.address, at: current.session.startedAt))
            }
            startsResting = current?.session.isRestingBehindAPicture ?? false
        }
        dismissed.remove(peer.id)
        await end(.takenOver(by: peer.name, address: channel.remoteAddress, at: .now))
        // 上一台主动断开了，桌面还敞着等它回来。来的不是它，先锁上再让进。
        if lastDevice != peer.id { await lockWithoutWaiting() }
        // 等前一个收尾的时候也可能，还可能有人在这边点了断开。前一个因为有人接着控制才没有锁屏，现在没有了。
        guard mayControl(peer), !dismissed.contains(peer.id) else {
            refuse(channel, from: peer)
            return await controlEnded(.controllerWillNotReturn)
        }
        let session: HostSession
        do {
            session = try HostSession(channel: channel, peer: peer, request: request, services: services, lockFailed: lockFailed,
                                      locksWhenDisconnected: policy.isEnabled, startsResting: startsResting, patience: patience,
                                      onChange: { [weak self, id = ObjectIdentifier(channel)] change in Task { await self?.sessionChanged(change, on: id) } })
        } catch {
            log.record("会话没能开始", device: peer.name, address: channel.remoteAddress)
            channel.close()
            return await controlEnded(.connectionLost)
        }
        log.record("开始控制", device: peer.name, address: channel.remoteAddress)
        isPoweringOff = false
        try? marker.sessionStarted()
        await carryOut(policy.handle(.connected, at: patience.now()))
        status.device = peer.id
        status.controller = ActiveController(name: peer.name, address: channel.remoteAddress ?? String(localized: "未知地址"), since: session.startedAt)
        current = Current(session: session, channel: ObjectIdentifier(channel), finished: Task {
            let ending = await session.run()
            await finished(session, ending)
        })
        closing = current?.finished
        for (_, side) in sideChannels where side.device != peer.id { side.channel.close() }
    }

    private func mayControl(_ peer: PairedPeer) -> Bool { status.isAccepting && peers.all.contains { $0.id == peer.id } }

    /// 不让它控制了。是坐在这边的人断开的就说一声，不然它会一直自己重连。
    private func refuse(_ channel: SecureChannel, from peer: PairedPeer) {
        guard dismissed.contains(peer.id) else { return channel.close() }
        turnAway(channel, because: .stoppedAtHost)
    }

    private func serve(_ channel: SecureChannel, isClipboard: Bool, screen: UInt32? = nil, for peer: PairedPeer, _ body: @Sendable (SecureChannel) async -> Void) async {
        // 只跟着正在进行的会话走：会话结束，剪贴板和文件也就断了。
        guard current?.session.peer.id == peer.id else { return channel.close() }
        // 换了方向会重开一条；断线重连后旧的也可能还没发现自己断了。同时留着两条会重复粘贴。
        if isClipboard { for (_, side) in sideChannels where side.isClipboard { side.channel.close() } }
        if let screen {
            for (_, side) in sideChannels where side.screen == screen { side.channel.close() }
            guard Set(sideChannels.values.compactMap(\.screen)).subtracting([screen]).count < ScreenWelcome.maxScreens else { return channel.close() }
        }
        let id = ObjectIdentifier(channel)
        sideChannels[id] = SideChannel(channel: channel, isClipboard: isClipboard, screen: screen, device: peer.id)
        await body(channel)
        channel.close()
        sideChannels[id] = nil
    }

    // MARK: 会话结束

    /// 结束现在的会话，等采集和注入都停下才返回。
    private func end(_ reason: SessionEnding) async {
        guard let ending = current else { return }
        ending.session.stop(reason)
        let watchdog = Task { [log, services, patience] in
            try await Task.sleep(for: patience.untilStuck)
            // 后来的都排在它后面，再等下去谁也连不上。
            log.record("会话一直收不了尾，重新启动")
            services.relaunch()
        }
        await ending.finished.value
        watchdog.cancel()
    }

    private func finished(_ session: HostSession, _ ending: HostSession.Ending) async {
        guard current?.session === session else { return }
        current = nil
        (lastDevice, lastActedAt, wasAboutToRestart) = (session.peer.id, session.actedAt, session.isAboutToRestart)
        // 人也可能是在画面里点的重启，那样这边只知道自己要退出。
        if case .byHost(.hostQuit, _) = ending { wasAboutToRestart = true }
        // 锁屏最多要六秒，不能让人接着看到那时候。
        for (_, side) in sideChannels where side.screen != nil { side.channel.close() }
        (status.controller, status.device, status.isBlankWhenLocked) = (nil, nil, nil)
        switch ending {
        case .byHost(.takenOver, _):
            // 新的会话接着用这块屏。
            log.record("被接替", device: session.peer.name)
        case .controllerLeft:
            log.record("主控端断开", device: session.peer.name)
            policy.delay = UInt64(services.lockDelay()) * 1_000_000
            await controlEnded(.controllerLeft)
        case .connectionLost(let lostAt):
            log.record("连接中断", device: session.peer.name)
            await controlEnded(.connectionLost, at: lostAt)
        case .byHost(let reason, let isRemoteHand):
            log.record("本机结束会话", device: session.peer.name)
            if !isRemoteHand, reason == .stoppedAtHost {
                // 坐在机器前的人自己点的断开，别把屏锁在他面前。
                lockCheck?.cancel()
                policy = AutoLockPolicy(isEnabled: policy.isEnabled, grace: patience.untilLocked)
                marker.sessionEnded()
            }
            await controlEnded(.controllerWillNotReturn)
            // 是他自己要用了，不能像断线那样再留一分钟：菜单栏和窗口都还在一块看不见的屏上。
            if !isRemoteHand, current == nil { services.virtualDisplays.removeAtOnce() }
        }
    }

    /// 没有人接着控制了：该锁屏就锁屏，剪贴板和文件跟着断开。
    private func controlEnded(_ event: AutoLockPolicy.Event, at time: UInt64? = nil) async {
        await carryOut(policy.handle(event, at: time ?? patience.now()))
        // 锁屏最多要六秒，这当中又连上来的不归这次收尾管。
        guard current == nil else { return }
        // 屏幕还遮着，就没走过上面的锁屏：关掉了「断开后锁屏」，或者是在这台 Mac 上点的断开。撤掉之前总要锁上。
        if await services.screenCover?.isWanted == true {
            await lockScreen()
            guard current == nil else { return }
        }
        if !policy.isEnabled { marker.sessionEnded() }
        for (_, side) in sideChannels { side.channel.close() }
        services.virtualDisplays.showAdded([]) { _ in }
        refreshProblems()
    }

    private func sessionChanged(_ change: HostSession.Change, on channel: ObjectIdentifier) async {
        // 同一台重新连上来之后，上一次会话的消息可能才到。
        guard current?.channel == channel else { return }
        switch change {
        case .lost(let at): await carryOut(policy.handle(.connectionLost, at: at))
        case .returned:
            // 刚过三十秒锁了屏，它又回来了。锁的时候已经记成结束了。
            try? marker.sessionStarted()
            await carryOut(policy.handle(.connected, at: patience.now()))
        case .problems(let problems): status.problems = problems
        case .pictureCannotRecover:
            // 有过画面却再也恢复不了，多半是这个进程坏了。从来没有过的，多半是系统的授权弹窗还在等人点，重启会把弹窗也关掉。
            guard status.lastPictureAt != nil else { break }
            log.record("画面一直恢复不了，重新启动")
            services.relaunch()
        case .pictureSent: status.lastPictureAt = .now
        case .lockedPicture(let isBlank): status.isBlankWhenLocked = isBlank
        case .poweringOff: isPoweringOff = true
        }
    }

    /// 没人在控制时也要让人看到缺什么授权。界面上刚改过授权就调一次。
    public func refreshProblems() {
        guard current == nil else { return }
        let problems = services.missingPermissions().union(lockFailed ? [.lockFailed] : [])
        status.problems = HostProblem.allCases.filter(problems.contains)
    }

    // MARK: 锁屏

    private func carryOut(_ decision: AutoLockPolicy.Decision) async {
        lockCheck?.cancel()
        lockCheck = nil
        if decision.locksScreen {
            await lockScreen()
        } else if let next = decision.nextCheck {
            lockCheck = Task { [weak self, patience] in
                // 没有它，人走开以后系统会把等待拖长好几倍，桌面就多敞开那么久。
                let lowLatency = LowLatencyActivity(reason: String(localized: "等着锁屏"))
                defer { withExtendedLifetime(lowLatency) {} }
                // 一小段一小段等：中途合上盖子睡过去的时间也要算。
                while true {
                    let now = patience.now()
                    guard now < next else { break }
                    try? await Task.sleep(for: min(patience.checkInterval, .microseconds(Int64(next - now))))
                    guard !Task.isCancelled else { return }
                }
                await self?.checkLock()
            }
        }
        watchForLock()
    }

    private func checkLock() async { await carryOut(policy.check(at: patience.now())) }

    /// 不能再等主控端回来了：要退出、不再接受连接，或者来的是另一台。正在锁的也等它锁完。
    private func lockWithoutWaiting() async {
        if policy.hasControllerLeft { await carryOut(policy.handle(.controllerWillNotReturn, at: patience.now())) }
        await locking?.value
    }

    private func lockScreen() async {
        // 桌面马上就没了。这时再去锁屏帮不上忙，还可能拖住重启。
        guard !isPoweringOff else {
            services.screenCover?.uncover()
            return settleMarker()
        }
        let locking = Task {
            await waitWhilePasswordIsChecked()
            // 他又连回来了，桌面归新的会话管。来的是另一台的话，要等锁完才放它进来。
            guard !policy.isConnected else { return }
            let isLocked = await services.lockScreen()
            // 等密码验证的那几秒也一直遮着，锁好了才撤。
            services.screenCover?.uncover()
            log.record(isLocked ? "已锁屏" : "锁屏失败")
            lockFinished(isLocked)
        }
        self.locking = locking
        await locking.value
    }

    private func waitWhilePasswordIsChecked() async { await services.waitWhilePasswordIsChecked(since: lastActedAt, atMost: patience.untilPasswordChecked) }

    /// 还在等的，和没锁上的，都留意着有没有人自己动手锁上。
    private func watchForLock() {
        guard policy.hasControllerLeft || lockFailed else {
            lockWatch?.cancel()
            lockWatch = nil
            return
        }
        guard lockWatch == nil else { return }
        lockWatch = Task { [weak self, services] in
            await self?.waitWhilePasswordIsChecked()
            guard !Task.isCancelled else { return }
            for await state in services.screenStates() where state != .unlocked {
                await self?.screenWasLocked()
                return
            }
        }
    }

    /// 不用再等着去锁，也不用再提醒没锁上。之后有人回到机器前解了锁，更不能到点又锁他一次。
    private func screenWasLocked() async {
        lockWatch = nil
        lockFinished(true)
        if policy.hasControllerLeft { await carryOut(policy.handle(.screenLocked, at: patience.now())) }
    }

    private func lockFinished(_ isLocked: Bool) {
        lockFailed = !isLocked
        // 锁的时候又连上来的那一次还没结束。
        if isLocked, !policy.isConnected { settleMarker() }
        refreshProblems()
    }

    /// 不用再补锁了。只有一种例外：马上要重启，又会自动登录的，开机后直接就是桌面，要留着记号，等再启动时先锁上。
    private func settleMarker() {
        guard !((current?.session.isAboutToRestart ?? wasAboutToRestart) && services.logsInAutomatically()) else { return }
        marker.sessionEnded()
    }

    // MARK: 本机的人的操作

    /// 断开这一次。那边的人还能再连，但它不能自己连回来。
    public func disconnectController() async {
        dismissControllers()
        await end(.stoppedAtHost)
    }

    private func dismissControllers() { dismissed = Set(peers.all.map(\.id)) }

    /// 配对已经取消，但它可能还能登录终端。
    public struct TerminalStillOpen: LocalizedError, Equatable {
        public var device: DeviceID
        public var reason: String
        /// 配对过几台，文件里就有几行，得写明是哪一行。
        public var errorDescription: String? { String(localized: "配对已经取消，但没能收回它的终端登录：\(reason)。请打开 ~/.ssh/authorized_keys，删掉带「peacedesk:\(device.description)」的那一行") }
    }

    /// 取消配对，立即生效：断开、收回终端登录，之后在握手阶段就会被拒。
    public func removeDevice(_ device: DeviceID) async throws {
        let name = peers.all.first { $0.id == device }?.name
        try peers.remove(device)
        log.record("取消配对", device: name)
        if let session = current?.session, session.peer.id == device {
            await end(.unpaired)
            // 授权还没写完就收回，迟到的那一笔会把钥匙写回去。
            await session.finishTerminalChange()
        }
        do { try await services.terminal.revoke(device) } catch { throw TerminalStillOpen(device: device, reason: error.localizedDescription) }
    }

    public func setLocksWhenDisconnected(_ locks: Bool) {
        policy.isEnabled = locks
        guard !locks else { return }
        lockCheck?.cancel()
        // 正等着锁的那一次作罢，没有别人会来收尾。
        if current == nil { marker.sessionEnded() }
        watchForLock()
    }
}

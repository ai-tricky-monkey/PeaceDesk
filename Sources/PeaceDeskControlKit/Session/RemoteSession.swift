import PeaceDeskCore
import PeaceDeskLink
import Foundation
import Synchronization

/// 主控端的一次远程控制：连上、收发、断线后自己连回来，把看到的状态写进 `model`。
///
/// 画面和键鼠在各自的实时线程上直接走；这里只处理每秒几次的控制消息。
@MainActor public final class RemoteSession {
    /// 怎么到达那台被控机。
    struct Path: Sendable {
        /// 新开一条通道。传文件的要给画面让路，所以要说明拿来做什么。
        var connect: @Sendable (ChannelOpening.Purpose) async throws -> SecureChannel
        /// 实时通道发往哪里。测试时在中间夹一层假网络。
        var realtime: @Sendable (SocketAddress) -> SocketAddress? = { $0 }
        /// 接下来要连的话，得先弹指纹框。
        var needsOwner: @Sendable () async -> Bool = { false }
        /// 弹指纹框。只有人刚点过才能调：别的时候他可能正在做别的事，也可能根本不在。
        var confirmOwner: @Sendable () async throws -> Void = {}
        /// 查一查为什么连不上。nil 表示现在有回音了。
        var inspect: @Sendable () async -> UnreachableReason? = { .silent }
        var version = SpokenVersion()

        /// 会话之外的通道，开好就能用。
        func open(_ purpose: ChannelOpening.Purpose) async throws -> SecureChannel {
            let channel = try await connect(purpose)
            do { try await channel.send(json: ChannelOpening(purpose: purpose, version: version.current)) } catch {
                channel.close()
                throw error
            }
            return channel
        }
    }

    struct Patience: Sendable {
        /// 实时通道安静这么久就开始重连，微秒。被控端至少每 200 毫秒发一个包。
        var untilReconnecting: UInt64 = 1_000_000
        /// 控制通道通着、实时通道却一个包都没有，等这么久就不等了。
        var untilRealtimeBlocked: UInt64 = 5_000_000
        /// 第一次连接失败多久后放弃。第一次会弹「本地网络」授权框，要给人时间点。
        var untilUnreachable = Duration.seconds(20)
        /// 要求换新的会话以后，那边最晚这么久才受理。它收不了旧会话的尾，15 秒就自己重启。
        var untilRequestIsVoid = Duration.seconds(15)
        var betweenAttempts = Duration.milliseconds(500)
        var checkInterval = Duration.milliseconds(100)
        /// 这么久还没连上，就开始查为什么。
        var untilInspecting = Duration.seconds(5)
        var betweenLooks = Duration.seconds(10)
        /// 放弃以后，窗口开着就一直看它回来没有。看了这么久还没回来，就隔久一点再看。
        var untilLookingLess = Duration.seconds(600)
        var betweenLaterLooks = Duration.seconds(60)
    }

    /// 和被控端的一条连接：一个控制通道加一个实时通道。重连时整个换掉。
    final class Connection: Sendable {
        struct Heard {
            var realtime: UInt64?
            var message: UInt64
        }

        let channel: SecureChannel
        let link: RealtimeLink
        let receiver: VideoReceiver
        let input: InputSender
        let startedAt = LinkClock.now()
        let heard = Mutex(Heard(realtime: nil, message: LinkClock.now()))
        let outbox: AsyncStream<ControllerMessage>.Continuation
        private let onSound: SoundHandler
        private let gate = PictureGate()

        /// 关掉以后，正在解的最后一张画面还会送到。不能再显示：断开后画面要消失，换了新连接也不能闪回旧的。
        private final class PictureGate: Sendable {
            private let isOpen = Mutex(true)
            func pass(_ picture: ReceivedPicture, to show: (ReceivedPicture) -> Void) { isOpen.withLock { if $0 { show(picture) } } }
            func close() { isOpen.withLock { $0 = false } }
        }

        init(channel: SecureChannel, link: RealtimeLink, isLocal: Bool, onPicture: @escaping @Sendable (ReceivedPicture) -> Void, onSound: @escaping SoundHandler) {
            self.channel = channel
            self.link = link
            self.onSound = onSound
            receiver = VideoReceiver(link: link, isLocal: isLocal) { [gate] in gate.pass($0, to: onPicture) }
            input = InputSender(link: link)
            let (mail, outbox) = AsyncStream<ControllerMessage>.makeStream()
            self.outbox = outbox
            Task { [channel] in
                for await message in mail { try? await channel.send(json: message) }
            }
        }

        func start() {
            // 换连接的时候，可能还有一个包正在回调的路上，这时连接已经没有了。
            link.start { [weak self] packet in
                guard let self else { return }
                heard.withLock { $0.realtime = packet.receivedAt }
                if receiver.handle(packet) { return }
                if packet.kind == .audio { onSound(Array(packet.payload), packet.receivedAt) } else { input.handle(packet) }
            }
        }

        /// - Parameter keepsChannel: 控制通道先不关，正在上面告别。
        func close(keepsChannel: Bool = false) {
            gate.close()
            outbox.finish()
            receiver.stop()
            input.stop()
            link.close()
            if !keepsChannel { channel.close() }
        }
    }

    /// 一个编好的声音包，和收到它的时刻。
    typealias SoundHandler = @Sendable (_ packet: [UInt8], _ receivedAt: UInt64) -> Void

    public let model: RemoteSessionModel
    /// 每秒一次，补上会话自己不知道的几项。`seconds` 是离上一次多久。
    var completeStatistics: (_ statistics: inout SessionStatistics, _ seconds: Double) -> Void = { _, _ in }
    /// 连上过的，结束时说一声连得怎么样。
    var onSummary: (LinkTally) -> Void = { _ in }
    /// 那台 Mac 上的人（也就是这边的鼠标）开始拖文件了。
    var onDrag: (FileCopy) -> Void = { _ in }
    /// 键鼠从这里进来，任何线程都可以调用。没连上时直接丢掉。
    public nonisolated let input = InputRelay()
    /// 同时开着几个窗口时，主窗口的画面占线路几成，每次都跟着要求一起说。不写进 `model.request`：那是人的设置，会存下来。
    var share: Double? { didSet { if share != oldValue { send(.show(model.request)) } } }

    private let path: Path
    private let patience: Patience
    private let onPicture: @Sendable (ReceivedPicture) -> Void
    private let onSound: SoundHandler
    private let onCursor: @MainActor (CursorState) -> Void

    private var connection: Connection?
    /// 现在这条连接是什么时候开的。线路断一下又自己恢复的，还是原来那条。
    var connectedAt: UInt64? { connection?.startedAt }
    private var supervision: Task<Void, Never>?
    private var dialing: Task<Void, Never>?
    /// 已经向被控端提出要开会话的那条通道。从这一刻起旧的连接会被它结束，不能反悔。
    private var opening: SecureChannel?
    private var isCommitted: Bool { opening != nil }
    /// 那边正在结束眼前这条，好换成新的。这条线路上还会来几个包，可是从这里送过去的键会丢。
    private var isBeingReplaced: Bool { opening != nil && opening !== connection?.channel }
    /// 正在和那台 Mac 告别。
    private var farewell: Task<Void, Never>?
    /// 什么时候在另一条通道上要求过换新的会话，还没等到回音。
    private var askedForAnotherAt: ContinuousClock.Instant?
    /// 连着的时候人要求换一次新的会话。旧的一直用到新的开好：这期间点断开，要靠它告别。
    private var isRenewing = false
    private var startedAt = ContinuousClock.now
    private var hasBeenConnected = false
    /// 看见那台 Mac 回来了，自己去连的。只试一次，它又不见了、再回来时才再试。
    private var isStartedAlone = false
    /// 连不上的时候在旁边看着：为什么连不上，那台 Mac 回来了没有。
    private var lookout: Task<Void, Never>?
    private var looksOftenUntil = ContinuousClock.now
    /// 这台 Mac 没给「本地网络」授权。这时哪个地址都没有回音，说明不了什么。
    private var isLocalNetworkDenied = false
    private var lowLatency: LowLatencyActivity?
    private var tally = LinkTally()
    private var pictureFollower: ModelFollower?

    private var lastReceived = VideoReceiver.Statistics()
    private var lastStatisticsAt = LinkClock.now()

    /// 画面在解码的线程上给，声音在收包的线程上给，都不能在里面等待。
    init(model: RemoteSessionModel, path: Path, patience: Patience = Patience(), onPicture: @escaping @Sendable (ReceivedPicture) -> Void,
         onSound: @escaping SoundHandler = { _, _ in }, onCursor: @escaping @MainActor (CursorState) -> Void = { _ in }) {
        self.model = model
        self.path = path
        self.patience = patience
        self.onPicture = onPicture
        self.onSound = onSound
        self.onCursor = onCursor
        pictureFollower = ModelFollower { [weak self, model] in
            guard model.hasPicture, let self, tally.untilPicture == nil else { return }
            tally.untilPicture = .now - startedAt
        }
    }

    // MARK: 人的操作

    /// 开始连接，人点了才调。断开或失败以后可以再调。
    public func start() {
        path.version.startOver()
        start(isAlone: false)
    }

    private func start(isAlone: Bool) {
        supervision?.cancel()
        stopLooking()
        // 正拨着的可能是自己去连的那次，它不会弹指纹框。
        if !isCommitted {
            dialing?.cancel()
            dialing = nil
        }
        startedAt = .now
        hasBeenConnected = false
        isStartedAlone = isAlone
        tally = LinkTally()
        lowLatency = LowLatencyActivity(reason: String(localized: "正在远程控制另一台 Mac"))
        model.step = .finding
        model.hasPicture = false
        model.phase = .connecting
        supervision = Task { [weak self, patience] in
            while !Task.isCancelled {
                self?.check()
                try? await Task.sleep(for: patience.checkInterval)
            }
        }
    }

    /// 断线期间马上再连一次，不等下一次自动重试，也不等正卡着的那次拨号。已经结束的从头开始。
    ///
    /// 断线期间不能从头开始：那样过 20 秒会当成连不上而结束，等着续传的文件跟着失败。
    ///
    /// 正连着时换一次新的会话：对那台 Mac 来说是同一个人接着控制，不会锁屏，画面从头来过。
    public func reconnect() {
        switch model.phase {
        case .connected: isRenewing = true
        case .reconnecting: break
        default: return start()
        }
        guard !isCommitted else { return }
        dialing?.cancel()
        dialing = nil
        dial(isAutomatic: false)
    }

    /// 人主动断开。被控端收到后立刻锁屏。`model` 马上就变，等那边听到了才返回。
    public func disconnect() async {
        if case .ended = model.phase { lookout?.cancel() } else {
            // 正在重连的话，被控端可能已经受理了新的那条。不告别的话，它会当成断线，过三十多秒才锁屏。
            let channels = [opening, connection?.channel].compactMap { $0 }
            end(.disconnected, leaving: channels)
            farewell = Task {
                await withDiscardingTaskGroup { group in
                    for channel in channels { group.addTask { await Self.sayGoodbye(on: channel) } }
                }
            }
        }
        await farewell?.value
    }

    /// 说完再见，等那边听到以后先挂断，最多等一秒。
    ///
    /// 说完就挂的话，那边要是正好在发东西，系统会把它还没读到的这一句一起丢掉。
    private nonisolated static func sayGoodbye(on channel: SecureChannel) async {
        let deadline = Task {
            try await Task.sleep(for: .seconds(1))
            channel.close()
        }
        defer { deadline.cancel() }
        try? await channel.send(json: ControllerMessage.goodbye)
        while !channel.isClosed { try? await Task.sleep(for: .milliseconds(10)) }
    }

    /// 一直读到那边挂断，不管还有没有人在听：告别以后要靠它知道那边挂断了。
    private nonisolated static func messages(on channel: SecureChannel) -> AsyncStream<HostMessage> {
        let (messages, inbox) = AsyncStream<HostMessage>.makeStream()
        Task {
            while case .message(let data)? = try? await channel.receive() {
                if let message = SessionCoding.decode(HostMessage.self, from: data) { inbox.yield(message) }
            }
            channel.close()
            inbox.finish()
        }
        return messages
    }

    public func send(_ message: ControllerMessage) {
        if case .power(let command) = message { (model.powerCommand, model.powerProgress) = (command, nil) }
        if case .show(let request) = message { connection?.outbox.yield(.show(complete(request))) } else { connection?.outbox.yield(message) }
    }

    /// 补上不会存下来的两项，去掉那台 Mac 用不着的。
    private func complete(_ request: StreamRequest) -> StreamRequest {
        var request = request
        (request.share, request.addedScreens) = (share, model.wantedScreens.isEmpty ? nil : model.wantedScreens)
        request.virtualDisplay?.followsWindow = nil
        return request
    }

    // MARK: 看着连接

    /// 没有人在等：断线以后自己连回来的，或者看见那台 Mac 回来了自己去连的。
    private var isAlone: Bool { hasBeenConnected || isStartedAlone }

    /// 人自己让它睡眠、关机的，断了就是办成了。再去连会把它叫醒、点亮屏幕，也不让它再睡。
    private var endingByCommand: ConnectionEnd? {
        guard model.powerProgress == .committed else { return nil }
        return switch model.powerCommand {
        case .sleep: .asleep
        case .shutDown: .shutDown
        case .sleepDisplay, .restart, nil: nil
        }
    }

    private func check() {
        guard let connection else { return dial(isAutomatic: isAlone) }
        let now = LinkClock.now(), heard = connection.heard.withLock { $0 }
        // 刚顶上来的连接可能一个包都还没收到，从它开始的时候算起。
        let isAlive = now &- min(now, heard.realtime ?? connection.startedAt) < patience.untilReconnecting
        if !isAlive || connection.channel.isClosed, let endingByCommand { return end(endingByCommand) }
        if model.phase == .connected, !isAlive {
            model.phase = .reconnecting(since: .now)
            tally.lost()
            // 从这里起，这边当按住的键都松开了。被控端看得没这么勤，断流刚过门槛就恢复时，它还没来得及自己抬起。这一条会一直重发到送达。
            input.send(.releaseAll)
            input.target = nil
        }
        guard heard.realtime != nil else {
            guard now &- connection.startedAt >= patience.untilRealtimeBlocked else { return }
            // 控制通道还在说话，单单实时通道不通，再连多少次都一样。
            if now &- min(now, heard.message) < patience.untilRealtimeBlocked / 2 {
                return end(model.problems.contains(.localNetworkDenied) ? .hostLocalNetworkDenied : .realtimeBlocked)
            }
            return dial(isAutomatic: isAlone)
        }
        let isUsable = isAlive && !isBeingReplaced
        switch model.phase {
        case .connecting where isUsable, .reconnecting where isUsable:
            model.phase = .connected
            hasBeenConnected = true
            tally.recovered()
            stopLooking()
        default: break
        }
        if isUsable, input.target == nil { input.target = connection.input }
        if isAlive, !connection.channel.isClosed, !isRenewing {
            // 网络自己恢复了，不用换新的连接。
            guard !isCommitted else { return }
            dialing?.cancel()
            dialing = nil
        } else {
            dial(isAutomatic: isAlone)
        }
        if now &- lastStatisticsAt >= 1_000_000 { updateStatistics(connection, at: now) }
    }

    /// - Parameter isAutomatic: 断线以后自己再拨的。另一台正在控制的话，那台 Mac 不会让它抢。
    private func dial(isAutomatic: Bool) {
        guard dialing == nil else { return }
        dialing = Task { [weak self, path, patience] in
            do {
                try await self?.confirmOwner(isAutomatic: isAutomatic)
                let channel = try await path.connect(.session)
                guard !Task.isCancelled else { return channel.close() }
                try await self?.open(channel, isAutomatic: isAutomatic)
            } catch {
                guard !Task.isCancelled else { return }
                self?.dialFailed(error)
            }
            try? await Task.sleep(for: patience.betweenAttempts)
            guard !Task.isCancelled else { return }
            self?.dialing = nil
        }
    }

    /// 连接用的证书过期了，要人再按一次指纹。自己在连的时候不弹框，等人点。
    private func confirmOwner(isAutomatic: Bool) async throws {
        let needsOwner = await path.needsOwner()
        // 等回音的时候人可能已经点了断开。再往下走会接着找它，过几秒又自己连上。
        try Task.checkCancellation()
        if needsOwner {
            guard !isAutomatic else { throw LinkError.ownerNeeded }
            model.step = .confirmingOwner
            try await path.confirmOwner()
            try Task.checkCancellation()
            // 人按指纹花的时间，不算在「连不上」里。
            startedAt = .now
        }
        model.waitsForOwner = false
        model.step = .finding
        if model.phase != .connected { lookOut() }
    }

    private func dialFailed(_ error: Error) {
        let failure = error as? LinkError
        isLocalNetworkDenied = failure == .localNetworkDenied
        switch failure {
        case .refused: end(.refused)
        // 换会话要按指纹，人又不想换了。原来的还好好的，接着用。
        case .identity where isRenewing && model.phase == .connected: isRenewing = false
        // 没有人点，或者人没有按。停在「正在重连」等他，不结束：等着续传的文件会跟着失败。
        case .identity where hasBeenConnected: model.waitsForOwner = true
        case .identity where isStartedAlone:
            end(.unreachable)
            model.isBackOnline = true
        case .identity: end(.notAuthenticated)
        default:
            // 用着用着断的就一直试下去；第一次就连不上的，试一阵就告诉人。
            guard !hasBeenConnected, ContinuousClock.now - startedAt >= patience.untilUnreachable else { return }
            end(failure == .localNetworkDenied ? .localNetworkDenied : .unreachable)
        }
    }

    private func open(_ channel: SecureChannel, isAutomatic: Bool) async throws {
        (opening, askedForAnotherAt) = (channel, .now)
        (model.step, model.unreachableReason) = (.opening, nil)
        defer {
            if opening === channel {
                opening = nil
                // 没开成的要关掉，不然那边以为会话还在。
                if connection?.channel !== channel { channel.close() }
            }
        }
        let deadline = Task {
            try await Task.sleep(for: .seconds(5))
            channel.close()
        }
        defer { deadline.cancel() }
        try await channel.send(json: ChannelOpening(purpose: .session, version: path.version.current, isAutomatic: isAutomatic))
        let request = complete(model.request)
        try await channel.send(json: ControllerMessage.show(request))
        let messages = Self.messages(on: channel)
        var reader = messages.makeAsyncIterator()
        guard let first = await reader.next(isolation: #isolation) else { throw LinkError.closed }
        // 等回音的时候人点了断开，正在告别。
        guard opening === channel else { return }
        if case .goodbye(let reason) = first {
            // 那边更旧，它说的话这边还听得懂：接着照它的说，再连一次。
            if case .versionMismatch(let host) = reason, path.version.follow(host) { return }
            return end(.byHost(reason))
        }
        guard case .welcome(let welcome) = first, let address = channel.remoteAddress(port: welcome.realtimePort), let target = path.realtime(address) else { throw LinkError.closed }

        let isLocal = LocalNetwork.contains(address)
        let new = Connection(channel: channel, link: try RealtimeLink.controller(to: target, secret: welcome.realtimeSecret), isLocal: isLocal, onPicture: onPicture, onSound: onSound)
        connection?.close()
        connection = new
        (isRenewing, askedForAnotherAt) = (false, nil)
        input.target = new.input
        lastReceived = VideoReceiver.Statistics()
        lastStatisticsAt = LinkClock.now()
        if !model.isNameGiven { model.hostName = welcome.name }
        model.hostSystem = welcome.system
        model.features = welcome.features
        model.macModel = welcome.model
        model.hostVersion = welcome.appVersion
        model.privateNetworkAddresses = welcome.addresses
        model.abilities = welcome.abilities ?? []
        model.route = channel.remoteAddress.map { ConnectionRoute(kind: isLocal ? .localNetwork : .privateNetwork, address: $0) }
        (model.problems, model.controlsOnlyChosenApps) = ([], false)
        // 换过会话，那台 Mac 就是醒过、重启过了，以后再断不能还算在那一次头上。有应用拦着的不算：它没关成，那件事还没完。
        if model.powerProgress != .waitingForApps { (model.powerCommand, model.powerProgress) = (nil, nil) }
        model.step = .waitingForPicture
        tally.route = model.route?.kind
        (model.addedScreens, model.appWindows) = ([], nil)
        new.start()
        // 等回音的时候人又改了要求，那一次只送给了旧的连接。
        if complete(model.request) != request { send(.show(model.request)) }
        // 控制通道断了，`check` 会看到并重新连。
        Task { [weak self] in
            for await message in messages {
                new.heard.withLock { $0.message = LinkClock.now() }
                self?.receive(message, from: new)
            }
        }
    }

    // MARK: 被控端说了什么

    private func receive(_ message: HostMessage, from source: Connection) {
        guard source === connection else { return }
        switch message {
        case .welcome: break
        case .displays(let displays, let showing): (model.displays, model.showing) = (displays, showing)
        case .cursor(let cursor): onCursor(cursor)
        case .screen(let state): model.screen = state
        case .screenCover(let state): model.screenCoverChanged(to: state)
        case .problems(let problems): model.problems = problems
        case .controlsOnlyChosenApps(let isLimited): model.controlsOnlyChosenApps = isLimited
        case .statistics(let statistics): model.statistics.host = statistics
        case .inputSource(let name): model.inputSource = name
        case .terminal(let access): model.terminal = access
        case .addresses(let addresses): model.privateNetworkAddresses = addresses
        case .lockDelay(let seconds): model.lockDelay = seconds
        case .power(let progress): model.powerProgress = progress
        case .unlock(let result): model.unlockResult = result
        case .dragging(let copy): onDrag(copy)
        case .addedScreens(let screens): model.addedScreens = screens
        case .appWindows(let windows): model.appWindows = AppWindow.limited(windows)
        case .goodbye(let reason):
            // 自己正在换新的连接时，旧连接被接替是意料之中的。
            if isCommitted { return }
            // 那边受理得晚，这边已经不等了，旧的才说被接替。接替它的是自己，接着重连。
            if let askedForAnotherAt, .now - askedForAnotherAt < patience.untilRequestIsVoid, case .takenOver = reason { return }
            if reason.allowsReconnecting {
                // 关机和重启时应用会一个个退出，它可能先退，来不及说「停不下来了」。
                if [.restart, .shutDown].contains(model.powerCommand), ![.cancelled, .failed].contains(model.powerProgress) { model.powerProgress = .committed }
                if let endingByCommand { return end(endingByCommand) }
                model.phase = .reconnecting(since: .now)
                tally.lost()
                source.close()
                connection = nil
                input.target = nil
            } else {
                end(.byHost(reason))
            }
        }
    }

    private func updateStatistics(_ connection: Connection, at now: UInt64) {
        let current = connection.receiver.statistics, seconds = Double(now &- lastStatisticsAt) / 1_000_000
        let received = current.receivedPackets - lastReceived.receivedPackets, lost = current.lostPackets - lastReceived.lostPackets
        var statistics = model.statistics
        statistics.receivedBitsPerSecond = Int(Double((current.bytes - lastReceived.bytes) * 8) / seconds)
        statistics.roundTrip = Double(current.roundTrip) / 1_000
        statistics.loss = received + lost == 0 ? 0 : Double(lost) / Double(received + lost)
        completeStatistics(&statistics, seconds)
        model.statistics = statistics
        tally.add(roundTripMilliseconds: statistics.roundTrip)
        (lastReceived, lastStatisticsAt) = (current, now)
    }

    /// - Parameter channels: 这几条先不关，还要在上面告别。
    private func end(_ reason: ConnectionEnd, leaving channels: [SecureChannel] = []) {
        supervision?.cancel()
        dialing?.cancel()
        if channels.isEmpty { opening?.close() }
        (dialing, opening) = (nil, nil)
        (isRenewing, askedForAnotherAt) = (false, nil)
        input.target = nil
        connection?.close(keepsChannel: !channels.isEmpty)
        connection = nil
        lowLatency = nil
        model.waitsForOwner = false
        model.phase = .ended(reason)
        if reason == .unreachable {
            // 窗口还开着，就接着看它回来没有。
            if !isStartedAlone { looksOftenUntil = .now + patience.untilLookingLess }
            lookOut()
        } else {
            stopLooking()
        }
        tally.recovered()
        tally.ending = LinkEnding(reason)
        if tally.route != nil { onSummary(tally) }
    }

    // MARK: 连不上的时候

    /// 过一会儿还没连上就查一次为什么，以后隔一阵再查。放弃以后也接着看，它回来了就自己再连。
    private func lookOut() {
        guard lookout == nil else { return }
        lookout = Task { [weak self, path, patience] in
            var wait = patience.untilInspecting
            while true {
                try? await Task.sleep(for: wait)
                guard !Task.isCancelled else { return }
                let reason = await path.inspect(), needsOwner = await path.needsOwner()
                guard !Task.isCancelled, let self, let next = found(reason, needsOwner: needsOwner) else { return }
                wait = next
            }
        }
    }

    /// - Returns: 隔多久再看一次。nil 表示不用再看，自己去连了。
    private func found(_ reason: UnreachableReason?, needsOwner: Bool) -> Duration? {
        model.unreachableReason = isLocalNetworkDenied ? nil : reason
        // 还在一直拨，这里只管说原因。
        guard case .ended = model.phase else { return patience.betweenLooks }
        if reason != nil {
            model.isBackOnline = false
            isStartedAlone = false
        } else if needsOwner || isStartedAlone {
            model.isBackOnline = true
        } else {
            start(isAlone: true)
            return nil
        }
        // 这台 Mac 自己没有网络时，看一眼不用发包。照旧勤看：合着的盖子打开，网络过几秒才好。
        return .now < looksOftenUntil || reason == .offline ? patience.betweenLooks : patience.betweenLaterLooks
    }

    private func stopLooking() {
        lookout?.cancel()
        lookout = nil
        (model.unreachableReason, model.isBackOnline) = (nil, false)
    }
}

/// 把键鼠转给现在这条连接。重连时换掉目标，调用的一方不用知道。
public final class InputRelay: Sendable {
    private let current = Mutex<InputSender?>(nil)

    var target: InputSender? {
        get { current.withLock { $0 } }
        set { current.withLock { $0 = newValue } }
    }

    public func send(_ event: InputEvent) { target?.send(event) }
    public func movePointer(to position: PointerPosition) { target?.movePointer(to: position) }
}

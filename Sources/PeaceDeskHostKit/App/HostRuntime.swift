import PeaceDeskCore
import PeaceDeskLink
import Foundation

/// 被控端应用的主干：启动各个部件，把界面上的动作交给它们，再把它们的状态交回界面。
@MainActor public final class HostRuntime {
    /// 应用自己要用的系统能力，和会话无关。测试时换成替身。
    struct System {
        var launchAgent: () async -> HostLaunchAgent.Status
        var setStartsAtLogin: (Bool) async throws -> Void
        /// 查起来慢，要几秒。
        var facts: () async -> HostFacts
        var surroundings: () -> HostSurroundings
        /// 出门前实测要做的事，按顺序。
        var probe: [HostProbeStep]
        /// 真的取一帧，取到才是 true。系统弹窗在等人点的话，要等上一会儿。
        var takesPicture: () async -> Bool
        var openFolders: () async -> HostCheck
        /// 这几台 Mac 开的、还在跑的终端。要起子进程。
        var runningTerminals: ([DeviceID]) async -> [RunningTerminal]
        var continueTerminal: (RunningTerminal) async throws -> Void
        /// 没查出来是 nil。第一次查的时候，系统会弹出「本地网络」的授权框。
        var isLocalNetworkAllowed: () async -> Bool?
        var requestPermission: (HostPermission) -> Void
        var openSettings: (SystemSettingsPage) -> Void
        var openWebPage: (WebPage) -> Void
        var sendByAirDrop: (WebPage) -> Void = { _ in }
        var addresses: () -> [String]
        var copy: (String) -> Void
        /// 让人选个地方存下来。内容界面上已经给人看过。
        var export: (_ fileName: String, _ text: String) -> Void
        /// 回不了头的事先问一句，同意了才是 true。
        var confirm: (Confirmation) async -> Bool
        var showFailure: (String) -> Void
        /// 重新打开以后把窗口带回来，不然看着像闪退。
        var showWindowNextTime: () -> Void
        var quit: () -> Void
        /// 没有默认的：测试里忘了换成替身，删的就是真的。
        var uninstaller: HostUninstaller
        /// 写进「反馈问题…」里的。
        var thisMac = ReportedMac.current
    }

    public let model: HostModel
    let server: HostServer
    private(set) lazy var pairing = HostPairingDesk(identity: identity, peers: peers, name: model.hostName, port: pairingPort, isLoopbackOnly: isLoopbackOnly) { [weak self] state in
        guard let self else { return }
        model.pairing = state
        guard case .paired = state else { return }
        settings.hasPaired = true
        model.isFirstSetup = false
        refreshDevices()
    }

    private let identity: DeviceIdentity
    private let peers: PeerStore
    private let services: HostServices
    private let log: HostLog
    private let system: System
    private let settingsURL: URL
    private var settings: HostSettings { didSet { if settings != oldValue, !isWoundDown { isSaved = settings.save(to: settingsURL) } } }
    private var isSaved = true
    private let pairingPort: UInt16
    private let isLoopbackOnly: Bool
    private let refreshInterval: Duration

    private let statuses: AsyncStream<HostServer.Status>
    private var following: [Task<Void, Never>] = []
    private var orders: Task<Void, Never>?
    private var isAsking = false
    /// 已经同意卸载。走完之前不做别的，也不露面。
    private(set) var isUninstalling = false
    /// 收好尾，开始删自己的东西了。再往磁盘上写一个字，删掉的就又回来了。
    private var isWoundDown = false
    /// 窗口和菜单栏图标不归这里管，收好尾要一起撤掉。
    var onWoundDown: () -> Void = {}
    /// 钥匙收回来了，终端却没能结束的那几台。名单和钥匙里都没有它们了，只有这里还记得。
    private var stillOpen: Set<DeviceID> = []
    /// 会话那边报上来的，不含本地网络。
    private var sessionProblems: Set<HostProblem> = []
    private var launchAgent = HostLaunchAgent.Status.unknown
    private var facts: HostFacts?
    private var isReadingFacts = false
    private var folderCheck: HostCheck?
    private var isOpeningFolders = false
    /// 监听和查「本地网络」授权都会让系统弹窗。第一次设置还没走到那一步时，两样都先不做。
    private var hasMetTheNetwork = false
    /// 试过，没有取到。真的取到一帧才算好，「再试一次」的那一会儿也还没好。
    private var isPictureMissing = false
    /// 控制键鼠的授权，上一次看的时候一点都没给。
    private var isControlDenied = false
    /// 为了读对这项授权，还欠着一次重新打开。拿着它，没人用的时候，系统才不会把隔五秒看一次拖成几十秒。
    private var owedReopening: LowLatencyActivity?
    /// 从上一次看到现在，有人用过。
    private var wasInUse = false
    /// 快到期时试过一次。离到期还有几天的话系统这次不会问，不能说已经续上了。
    private var renewalTriedAt: Date?
    private var probing: Task<Void, Never>?

    /// - Parameter folder: 身份、名单和设置都放在这里。
    init(folder: URL, identity: DeviceIdentity, services: HostServices, log: HostLog, system: System, options: HostServer.Options = .init(),
         patience: HostSession.Patience = .init(), pairingPort: UInt16 = LinkPorts.pairing, refreshInterval: Duration = .seconds(5)) throws {
        self.identity = identity
        self.services = services
        self.log = log
        self.system = system
        self.pairingPort = pairingPort
        self.refreshInterval = refreshInterval
        isLoopbackOnly = options.isLoopbackOnly
        peers = try PeerStore(url: Self.peers(in: folder))
        settingsURL = folder.appending(path: "settings.json")
        settings = .load(from: settingsURL)
        model = HostModel(hostName: services.hostName())
        // 状态都是完整的，来不及显示的旧状态可以跳过。
        let (statuses, report) = AsyncStream<HostServer.Status>.makeStream(bufferingPolicy: .bufferingNewest(1))
        self.statuses = statuses
        server = HostServer(identity: identity, peers: peers, services: services, marker: SessionMarker(url: folder.appending(path: "session")), log: log,
                            locksWhenDisconnected: settings.locksWhenDisconnected, options: options, patience: patience, onStatus: { report.yield($0) })
    }

    nonisolated static func peers(in folder: URL) -> URL { folder.appending(path: "peers.json") }

    // MARK: 启动和退出

    /// 应用启动时调一次。上次会话没有正常结束的话，先锁屏再接受连接。
    public func start() async {
        model.perform = { [weak self] in self?.perform($0) }
        model.macModel = services.macModel
        model.version = services.appVersion
        model.addresses = system.addresses()
        // 1.1 没有记下这件事。
        if !peers.all.isEmpty { settings.hasPaired = true }
        model.isFirstSetup = settings.hasPaired != true
        model.pictureTrial = model.isFirstSetup || settings.awaitsFirstPicture == true ? .notTried : .succeeded
        hasMetTheNetwork = !model.isFirstSetup
        showSettings()
        await refreshLaunchAgent()
        sessionProblems = services.missingPermissions()
        showProblems()
        following = [
            Task { [weak self, statuses] in for await status in statuses { self?.show(status) } },
            // 授权、地址、终端钥匙、电源都可能在别处被改掉，系统不会来通知。
            Task { [weak self] in
                while !Task.isCancelled, let self {
                    await refresh()
                    // 第一次设置时人正等着，授权一给就要换到下一步。
                    try? await Task.sleep(for: model.isFirstSetup ? min(refreshInterval, .seconds(1)) : refreshInterval)
                }
            },
            // 菜单开着时不能多一项少一项，所以平时就查好。
            Task { [weak self] in
                while !Task.isCancelled, let self {
                    await lookForTerminals()
                    try? await Task.sleep(for: refreshInterval * 6)
                }
            },
        ]
        refreshFacts()
        await server.recoverFromUnfinishedSession()
        if settings.isAccepting, hasMetTheNetwork { await server.startAccepting() }
    }

    /// 退出之前调。告诉另一台、锁屏、恢复音量和屏幕排列，做完才返回。
    public func shutDown() async {
        following.forEach { $0.cancel() }
        probing?.cancel()
        pairing.close()
        await server.shutDown()
        await services.virtualDisplays.remove()
    }

    private func refresh() async {
        let addresses = system.addresses()
        if model.addresses != addresses { model.addresses = addresses }
        refreshDevices()
        if !isSaved { isSaved = settings.save(to: settingsURL) }
        await server.refreshProblems()
        // 从没给变成只放行几个，问题还是那一个，会话那边不会来说。
        refreshControlsOnlyChosenApps()
        if owedReopening != nil { _ = reopenToReadControl() }
        wasInUse = isInUse
        if hasMetTheNetwork, model.isLocalNetworkAllowed != true { await refreshLocalNetwork() }
        // 从访达里再打开一次，会重新写上自启文件。人关掉过的，要再关一次。
        if !model.startsAtLogin { try? await system.setStartsAtLogin(false) }
        showChecks()
    }

    private func show(_ status: HostServer.Status) {
        if let device = status.device, model.controller?.since != status.controller?.since {
            settings.lastConnectedAt[device] = status.controller?.since
            refreshDevices()
        }
        if let pictureAt = status.lastPictureAt {
            settings.lastPictureAt = pictureAt
            // 正开着的采集到了期也不会停，要看它是哪天开始的。
            if let since = status.controller?.since, pictureAt >= since { pictureTaken(since) }
        }
        if let isBlank = status.isBlankWhenLocked, let since = status.controller?.since { rememberLockedPicture(isBlank: isBlank, connectedAt: since) }
        model.listeningFailure = status.listeningFailure
        model.controller = status.controller
        if status.controller != nil { wasInUse = true }
        // 锁屏会让他突然看不到画面，模拟的按键也会和他的混在一起。
        if status.controller != nil { probing?.cancel() }
        sessionProblems = Set(status.problems)
        showProblems()
        showChecks()
    }

    private func showSettings() {
        model.isAccepting = settings.isAccepting
        model.locksWhenDisconnected = settings.locksWhenDisconnected
        model.startsAtLogin = settings.startsAtLogin ?? true
        model.isBlankWhenLocked = settings.isBlankWhenLocked
    }

    // MARK: 界面上的动作

    private func perform(_ action: HostAction) {
        guard !isUninstalling else { return }
        switch action {
        case .openPairing:
            meetTheNetwork()
            Task { await pairing.open() }
        case .answerPairing(let matches): Task { await pairing.answer(matches: matches) }
        case .closePairing: pairing.close()
        case .disconnectController: Task { await server.disconnectController() }
        case .stopAccepting: confirmClosingTheDoor(String(localized: "停止接受连接")) { $0.setAccepting(false) }
        case .resumeAccepting: setAccepting(true)
        case .removeDevice(let device): removeDevice(device)
        case .lookForTerminals: Task { await lookForTerminals() }
        case .continueTerminal(let terminal):
            Task { do { try await system.continueTerminal(terminal) } catch { system.showFailure(String(localized: "没能接上：\(error.localizedDescription)")) } }
        case .setLocksWhenDisconnected(let locks): setLocksWhenDisconnected(locks)
        case .keepLocking:
            decide { $0.keepsLockingAnyway = true }
            lockingDecided()
        case .setStartsAtLogin(let starts): setStartsAtLogin(starts)
        case .requestPermission(let permission): system.requestPermission(permission)
        case .askForLocalNetwork:
            meetTheNetwork()
            Task { await refreshLocalNetwork() }
        case .askForFolders: askForFolders()
        case .takePicture: takePicture()
        case .openSettings(let page): system.openSettings(page)
        case .openWebPage(let page): system.openWebPage(page)
        case .sendAddressByAirDrop(let page): system.sendByAirDrop(page)
        case .copy(let text): system.copy(text)
        case .lockScreen: Task { if await !services.lockScreen() { system.showFailure(String(localized: "屏幕没有锁上。按 ⌃⌘Q 再试一次。")) } }
        case .refreshChecks: lookAgain()
        case .runProbe: runProbe()
        case .cancelProbe: probing?.cancel()
        case .exportReport: system.export(String(localized: "PeaceDeskHost 检查结果.txt"), reportText())
        case .refreshConnectionHistory: Task { await refreshConnectionHistory() }
        case .clearConnectionHistory: clearConnectionHistory()
        // 常驻的这一份一定已经在「应用程序」里。
        case .moveToApplications, .showApplicationsFolder: break
        case .reopen:
            system.showWindowNextTime()
            services.relaunch()
        case .uninstall: askToUninstall()
        case .quit: confirmClosingTheDoor(String(localized: "退出")) { $0.system.quit() }
        }
    }

    /// 正在被控制时，点的人多半就在远处，停下来等于把他自己关在外面。
    private func confirmClosingTheDoor(_ action: String, then close: @escaping (HostRuntime) -> Void) {
        guard model.controller != nil else { return close(self) }
        guard !isAsking else { return }
        isAsking = true
        Task {
            let isAgreed = await system.confirm(.closingTheDoor(action: action))
            isAsking = false
            if isAgreed { close(self) }
        }
    }

    /// 人自己选的事没存下来要当场说：重新打开以后会变回去，关上的门又自己开了。
    private func decide(_ change: (inout HostSettings) -> Void) {
        let before = settings
        change(&settings)
        if settings != before, !isSaved { system.showFailure(String(localized: "刚才改的没能存下来，多半是硬盘满了。腾出地方以后会自动补上；在那之前重新打开 PeaceDeskHost，它会变回原来的样子。")) }
    }

    private func setAccepting(_ accepts: Bool) {
        decide { $0.isAccepting = accepts }
        showSettings()
        // 一件件来：连着点两下时，最后一次说了算。
        orders = Task { [earlier = orders, server] in
            await earlier?.value
            if accepts { await server.startAccepting() } else { await server.stopAccepting() }
        }
    }

    private func meetTheNetwork() {
        guard !hasMetTheNetwork else { return }
        hasMetTheNetwork = true
        if settings.isAccepting { setAccepting(true) }
    }

    private func setStartsAtLogin(_ starts: Bool) {
        decide { $0.startsAtLogin = starts }
        showSettings()
        orders = Task { [earlier = orders, system] in
            await earlier?.value
            do { try await system.setStartsAtLogin(starts) } catch { system.showFailure(error.localizedDescription) }
            await refreshLaunchAgent()
        }
    }

    private func setLocksWhenDisconnected(_ locks: Bool) {
        decide { $0.locksWhenDisconnected = locks }
        lockingDecided()
        Task { await server.setLocksWhenDisconnected(settings.locksWhenDisconnected) }
    }

    /// 锁不锁已经选好了，实测结果里就不再问。
    private func lockingDecided() {
        showSettings()
        showChecks()
        guard case .finished(let results) = model.probe else { return }
        model.probe = .finished(results.map { check in
            var check = check
            check.buttons.removeAll { $0.action == .keepLocking || $0.action == .setLocksWhenDisconnected(false) }
            return check
        })
    }

    private func removeDevice(_ device: DeviceID) {
        Task {
            do {
                defer { if !peers.all.contains(where: { $0.id == device }) { settings.lastConnectedAt[device] = nil } }
                try await server.removeDevice(device)
            } catch let error as HostServer.TerminalStillOpen {
                system.showFailure(error.localizedDescription)
            } catch { system.showFailure(String(localized: "没能取消配对：\(error.localizedDescription)")) }
            refreshDevices()
        }
    }

    // MARK: 卸载

    private func askToUninstall() {
        guard !isAsking else { return }
        isAsking = true
        Task {
            if await system.confirm(.uninstalling(interrupting: model.controller, on: model.systemVersion, refusesPasswords: system.uninstaller.refusesPasswords(),
                                                  endsTerminals: !model.terminals.isEmpty)) { await uninstall() }
            isAsking = false
        }
    }

    /// 哪一步没成就停下来说清楚，再试一次从剩下的接着做。先把别人还能进来的门都关好，才删自己的东西：在那之前反悔，应用照样能用。
    private func uninstall() async {
        isUninstalling = true
        var hasMentionedTheLock = false
        while true {
            do throws(UninstallFailure) {
                if !isWoundDown {
                    pairing.close()
                    setAccepting(false)
                    await orders?.value
                    // 应用一删，就再没有谁会提醒他。说过一次还来点的，就坐在这台 Mac 前面，不再拦他。
                    if await server.lockFailed, !hasMentionedTheLock {
                        hasMentionedTheLock = true
                        throw .screenNotLocked
                    }
                    try await unpairEveryone()
                    await windDown()
                }
                try await system.uninstaller.removeEverything()
                // 归 launchd 管的那一份，这时已经在退出了。
                return system.quit()
            } catch {
                guard await system.confirm(.unfinished(error, canStay: !isWoundDown)) else { continue }
                if isWoundDown { system.quit() } else { isUninstalling = false }
                return
            }
        }
    }

    /// 名单里没有、钥匙却还在的也要收：以前取消配对时没收回来的那几台。
    private func unpairEveryone() async throws(UninstallFailure) {
        var reason: String?
        for device in stillOpen.union(peers.all.map(\.id)).union((try? system.uninstaller.devicesWithKeys()) ?? []) {
            do {
                try await server.removeDevice(device)
                stillOpen.remove(device)
            } catch let error as HostServer.TerminalStillOpen {
                stillOpen.insert(device)
                reason = error.reason
            } catch { throw .notUnpaired }
        }
        refreshDevices()
        // 报了错也可能已经收回来了，只是终端没能结束。看文件里还有没有，才说得准。
        let holders: [DeviceID]
        do { holders = try system.uninstaller.devicesWithKeys() } catch { throw .keysRemain(error.localizedDescription) }
        guard holders.isEmpty else { throw .keysRemain(reason) }
        guard stillOpen.isEmpty else { throw .terminalsRemain }
    }

    /// 和平常退出时一样收尾：锁屏、虚拟屏、遮屏、音量、不让它睡，都在里面。
    private func windDown() async {
        await withCheckedContinuation { finished in
            _ = OrderlyQuit().begin(reply: { finished.resume() }) { await self.shutDown() }
        }
        isWoundDown = true
        log.finish()
        model.updates = nil
        onWoundDown()
    }

    // MARK: 连接记录

    private func refreshConnectionHistory() async { model.connectionHistory = await log.connectionHistory() }

    private func clearConnectionHistory() {
        Task {
            do {
                try await log.clear()
                // 正在控制的那一次接着记，不然等它断开，就不知道是从什么时候开始的了。
                if let controller = model.controller { log.record("开始控制", device: controller.name, address: controller.address, at: controller.since) }
            } catch { system.showFailure(String(localized: "没能清空：\(error.localizedDescription)")) }
            await refreshConnectionHistory()
        }
    }

    // MARK: 授权

    private func showProblems() {
        var problems = sessionProblems
        // 授权还在却录不了：叫人去打开授权没有用，哪天给的也不能忘，不然到期提醒会跟着往后推。
        if problems.contains(.screenRecordingDenied), !services.missingPermissions().contains(.screenRecordingDenied) {
            problems.remove(.screenRecordingDenied)
            if model.controller != nil { problems.insert(.captureFailed) }
        }
        // 断开以后自己再试一次，看是不是真的还能用。
        if problems.contains(.captureFailed) { model.pictureTrial = .notTried }
        if model.isLocalNetworkAllowed == false { problems.insert(.localNetworkDenied) }
        let listed = HostProblem.allCases.filter(problems.contains)
        if model.problems != listed { model.problems = listed }
        refreshControlsOnlyChosenApps()

        if problems.contains(.screenRecordingDenied) {
            settings.awaitsFirstPicture = true
            settings.recordingApproval = nil
            model.pictureTrial = .notTried
        } else if model.pictureTrial == .notTried {
            // 趁人还坐在这台 Mac 前面，把系统的第二次询问引出来。留到第一次连接时，就没人点「允许」了。
            takePicture()
        }
    }

    private func refreshControlsOnlyChosenApps() {
        let isDenied = model.problems.contains(.accessibilityDenied), isLimited = isDenied && services.controlsOnlyChosenApps(), wasJustAllowed = isControlDenied && isLimited
        isControlDenied = isDenied && !isLimited
        if !isLimited { owedReopening = nil }
        if wasJustAllowed, reopenToReadControl() { return }
        if model.controlsOnlyChosenApps != isLimited { model.controlsOnlyChosenApps = isLimited }
    }

    /// 应用开着的时候第一次给这项授权，给全了，27.3 也说只放行了几个，重新打开才说得对。不重开的话，人照着做对了，还会被说成点错了。
    ///
    /// 给一次只重开一次：真的只放行了几个，重开也一样。有人在用就先欠着，从上一次看到这一次都没有人了再补：他断了线自己连回来的那一下，中间会空出一瞬间。
    private func reopenToReadControl() -> Bool {
        let hasJustReopened = settings.reopenedToReadControlAt.map { Date.now.timeIntervalSince($0) < 20 } ?? false
        guard !hasJustReopened else { return false }
        if owedReopening == nil { owedReopening = LowLatencyActivity(reason: String(localized: "等没人用了重新打开")) }
        guard !isInUse, !wasInUse else { return false }
        settings.reopenedToReadControlAt = .now
        // 没存下来就不重开：刚点的「停止接受连接」会跟着丢，关上的门自己又开了。
        guard isSaved else { return false }
        owedReopening = nil
        services.relaunch()
        return true
    }

    /// 有人在控制、在配对、在实测，或者问他的话还没回答。
    private var isInUse: Bool { model.controller != nil || model.pairing.isUnderway || probing != nil || isAsking }

    private func takePicture() {
        guard model.pictureTrial != .trying, model.controller == nil, !model.problems.contains(.screenRecordingDenied) else { return }
        model.pictureTrial = .trying
        Task {
            let startedAt = Date.now, isTaken = await system.takesPicture()
            // 等的时候可能有人连进来，已经看到了画面。
            guard model.pictureTrial == .trying else { return }
            pictureTried(at: startedAt, isTaken: isTaken)
        }
    }

    private func pictureTried(at startedAt: Date, isTaken: Bool) {
        if isTaken {
            pictureTaken(startedAt)
        } else {
            // 重新打开以后要接着试，不能当成已经好了。哪天给的先记下来，免得到期提醒跟着往后推。
            settings.recordingApproval = recordingApproval
            settings.awaitsFirstPicture = true
            (model.pictureTrial, isPictureMissing) = (.failed, true)
        }
        renewalTriedAt = isTaken ? startedAt : nil
        showChecks()
    }

    private func pictureTaken(_ startedAt: Date) {
        var approval = recordingApproval ?? RecordingApproval(confirmedAt: startedAt)
        approval.pictureTaken(at: startedAt)
        settings.recordingApproval = approval
        settings.awaitsFirstPicture = nil
        isPictureMissing = false
        if model.pictureTrial != .succeeded { model.pictureTrial = .succeeded }
    }

    private var recordingApproval: RecordingApproval? {
        // 1.1 没有记下是哪天给的授权，只知道不会晚于第一次配对。
        settings.recordingApproval ?? (settings.awaitsFirstPicture == true ? nil : peers.all.map(\.pairedAt).min().map { RecordingApproval(confirmedAt: $0) })
    }

    private func askForFolders() {
        guard model.folderAccess != .asking else { return }
        model.folderAccess = .asking
        Task {
            await openFolders()
            model.folderAccess = .asked
        }
    }

    /// 弹窗没人点时要等上一分钟，等的时候不再开第二次。
    private func openFolders() async {
        guard !isOpeningFolders else { return }
        isOpeningFolders = true
        folderCheck = await system.openFolders()
        isOpeningFolders = false
        showChecks()
    }

    /// 系统不会说「本地网络」是什么时候给的，没给之前只能隔一会儿问一次。
    private func refreshLocalNetwork() async {
        // 没问出来，不等于变了。
        if let isAllowed = await system.isLocalNetworkAllowed(), model.isLocalNetworkAllowed != isAllowed { model.isLocalNetworkAllowed = isAllowed }
        showProblems()
    }

    // MARK: 名单和检查

    /// 人多半刚从系统设置回来，平时不重查的几样也再看一遍。没问过的不碰，免得突然弹窗。
    private func lookAgain() {
        refreshFacts()
        if hasMetTheNetwork { Task { await refreshLocalNetwork() } }
        if folderCheck?.status == .needsAttention, model.folderAccess != .asking { Task { await openFolders() } }
        Task {
            // 在「登录项与扩展」里打开以后，还要再装一次，launchd 才会接手；没有它，崩了就没人再拉起来。换过去会断开十几秒，有人在控制时不换。
            guard model.startsAtLogin, model.controller == nil, await system.launchAgent() == .notLoaded, !isUninstalling else { return }
            try? await system.setStartsAtLogin(true)
            await refreshLaunchAgent()
        }
    }

    private func refreshDevices() {
        Task {
            var devices: [PairedDevice] = []
            for peer in peers.all {
                devices.append(PairedDevice(id: peer.id, name: peer.name, pairedAt: peer.pairedAt, lastConnectedAt: settings.lastConnectedAt[peer.id],
                                            hasTerminalKey: await services.terminal.isAuthorized(peer.id)))
            }
            // 等的时候可能又删掉了一台。
            let known = Set(peers.all.map(\.id))
            devices.removeAll { !known.contains($0.id) }
            if model.devices != devices { model.devices = devices }
        }
    }

    private func lookForTerminals() async {
        let terminals = await system.runningTerminals(peers.all.map(\.id))
        if model.terminals != terminals { model.terminals = terminals }
    }

    private func refreshFacts() {
        guard !isReadingFacts else { return }
        isReadingFacts = true
        Task {
            facts = await system.facts()
            isReadingFacts = false
            await refreshLaunchAgent()
        }
    }

    private func refreshLaunchAgent() async {
        launchAgent = await system.launchAgent()
        let installation = HostInstallation(launchAgent)
        if model.installation != installation { model.installation = installation }
        showChecks()
    }

    private func showChecks() {
        var checks = HostSelfCheck(facts: facts, surroundings: system.surroundings(), privateNetworkAddresses: services.privateNetworkAddresses(), launchAgent: launchAgent,
                                   startsAtLogin: model.startsAtLogin, hasTerminalKey: model.devices.contains(where: \.hasTerminalKey)).items
        checks.insert(contentsOf: [pictureCheck, blankScreenCheck, folderCheck].compactMap { $0 }, at: 0)
        if model.checks != checks { model.checks = checks }
    }

    private var pictureCheck: HostCheck? {
        guard !model.problems.contains(.screenRecordingDenied) else { return nil }
        // 有人在控制时不能试，按钮点了也没有反应。
        let isControlled = model.controller != nil, later = isControlled ? String(localized: "断开以后再试。") : nil
        func trial(_ title: String) -> [HostButton] { isControlled ? [] : [HostButton(title, .takePicture)] }
        if isPictureMissing {
            // 一块屏都没有时本来就录不到，有人连上来会补一块，不能说连上也看不到。
            let hasDisplay = !services.displays.displays().isEmpty
            return HostCheck(title: String(localized: "授权给了，还是取不到画面"), status: .needsAttention, detail: .paragraph(String(localized: "看看系统有没有弹窗在等你点「允许」。"), later), buttons: trial(String(localized: "再试一次")), caveat: hasDisplay ? String(localized: "看不到画面") : nil, isUrgent: true)
        }
        guard let approval = recordingApproval, approval.isExpiringSoon(at: .now) else { return nil }
        let isDue = approval.expiresAt <= .now, day = approval.expiresAt.formatted(.dateTime.month().day().locale(.interface))
        let detail = String.paragraph(isDue ? String(localized: "系统随时会再问一次。") : String(localized: "系统大约 \(day) 会再问一次。"), String(localized: "到时候没人点「允许」，从外面就看不到画面。"))
        let hasJustTried = renewalTriedAt.map { Date.now.timeIntervalSince($0) < 3_600 } ?? false
        return hasJustTried && !isDue
            ? HostCheck(title: String(localized: "录屏授权快到期了"), status: .needsAttention, detail: .paragraph(String(localized: "刚才试过，现在还能用。"), detail))
            : HostCheck(title: String(localized: "出门前打开一次，把录屏授权续上"), status: .needsAttention, detail: .paragraph(detail, later), buttons: trial(String(localized: "现在就试")))
    }

    private var blankScreenCheck: HostCheck? {
        settings.isBlankWhenLocked == true && settings.locksWhenDisconnected && settings.keepsLockingAnyway != true ? .blankWhenLocked() : nil
    }

    private var permissionChecks: [HostCheck] {
        HostPermission.allCases.map { permission in
            let isMissing = model.problems.contains { $0.permission == permission }, isUnknown = permission == .localNetwork && model.isLocalNetworkAllowed == nil
            let missing = permission == .accessibility && model.controlsOnlyChosenApps ? String(localized: "只放行了几个 App。") : String(localized: "还没给。")
            return HostCheck(title: String(localized: "「\(permission.settingName(on: model.systemVersion))」授权"), status: isMissing ? .needsAttention : isUnknown ? .unknown : .good, detail: isMissing ? missing : isUnknown ? String(localized: "没有查出来。") : String(localized: "给了。"))
        }
    }

    /// 将要导出的全文。给人过目的和存下来的是同一份。
    public func reportText() -> String {
        let picture = HostCheck(title: String(localized: "上次送出画面"), status: settings.lastPictureAt == nil ? .unknown : .good, detail: settings.lastPictureAt.map { String(localized: "\($0.formatted(.iso8601))。") } ?? String(localized: "还没有过。"))
        return HostSelfCheck(items: permissionChecks + [picture] + model.checks + model.probe.results).exportText()
    }

    /// 「反馈问题…」要拷的文字，会公开贴在网上。只有版本、系统、机型和三项授权：谁连过来、从哪里来，在 host.log 里和名单里都有，一样都不能带。
    public func problemReportText() -> String {
        ([String(localized: "这台 Mac：\(system.thisMac.described(running: "PeaceDeskHost"))")] + permissionChecks.map { String(localized: "\($0.title)：\($0.detail)") }
            + ["", String(localized: "连接的快慢和断开的原因不在这里，要从另一台 Mac 的 PeaceDesk 里拷：「帮助 → 反馈问题…」。")]).joined(separator: "\n") + "\n"
    }

    // MARK: 出门前实测

    private func runProbe() {
        guard probing == nil, model.controller == nil else { return }
        probing = Task {
            var results: [HostCheck] = []
            for step in system.probe {
                model.probe = .running(step: step.title, finished: results)
                let startedAt = Date.now, found = await step.run()
                guard !Task.isCancelled else {
                    results.append(HostCheck(title: HostProbe.unfinishedTitle, status: .unknown, detail: String(localized: "停在「\(step.title)」，这一步和后面的都没有结果。")))
                    // 停在建虚拟屏那一步的话，它还在。有人连着就归会话管。
                    if model.controller == nil { services.virtualDisplays.removeSoon() }
                    break
                }
                results += found
                // 这也是真的取了一次画面，首页说的要跟着变。授权没给的那一条不算试过。
                if let picture = found.first(where: { $0.title == HostProbe.pictureTitle }), !services.missingPermissions().contains(.screenRecordingDenied) {
                    let isTaken = picture.status == .good, hasDisplay = !services.displays.displays().isEmpty
                    if isTaken || hasDisplay && model.pictureTrial != .trying { pictureTried(at: startedAt, isTaken: isTaken) }
                }
            }
            model.probe = .finished(results)
            probing = nil
            let seen = results.filter { [HostProbe.lockedPictureTitle, HostProbe.wokenPictureTitle].contains($0.title) }.map(\.status)
            guard seen.contains(where: { $0 != .unknown }) else { return }
            settle(isBlankWhenLocked: seen.contains(.needsAttention))
            showChecks()
        }
    }

    // MARK: 锁屏以后看不看得到

    /// 有人连着的时候正好锁着。看到了就是看得到；没看到，也可能是采集正好出了毛病，连着两次都这样才算。
    private func rememberLockedPicture(isBlank: Bool, connectedAt: Date) {
        if !isBlank {
            if settings.isBlankWhenLocked != false || settings.lastBlankSessionAt != nil { settle(isBlankWhenLocked: false) }
        // 授权到了期，系统的弹窗在等人点，这时没有画面怪不到锁屏头上。
        } else if settings.isBlankWhenLocked != true, settings.lastBlankSessionAt != connectedAt, let approval = recordingApproval, approval.expiresAt > .now {
            if settings.lastBlankSessionAt == nil { settings.lastBlankSessionAt = connectedAt } else { settle(isBlankWhenLocked: true) }
        }
    }

    /// 要一直记着，重新打开也不忘。
    private func settle(isBlankWhenLocked: Bool) {
        (settings.isBlankWhenLocked, settings.keepsLockingAnyway, settings.lastBlankSessionAt) = (isBlankWhenLocked, nil, nil)
        showSettings()
    }
}

/// 出门前实测里的一步：不需要另一台 Mac，在这台上把一件没把握的事真的做一遍。
struct HostProbeStep {
    var title: String
    /// 被停下时要尽快收拾干净再返回，这时返回什么都不算。
    var run: @MainActor () async -> [HostCheck]
}

extension HostInstallation {
    init(_ agent: HostLaunchAgent.Status) {
        self = switch agent {
        // 问不出来时不去打扰人：能走到这里，说明它正在跑。
        case .loaded, .unknown: .ready
        case .notInstalled, .outdated, .notLoaded: .notStartedAtLogin
        }
    }
}

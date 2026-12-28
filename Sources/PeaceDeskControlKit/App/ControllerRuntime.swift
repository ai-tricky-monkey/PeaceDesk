import AppKit
import PeaceDeskCore
import PeaceDeskLink
import Foundation
import Network
import SystemConfiguration

/// 主控端应用的主干：记着哪些被控机，配对，在局域网里找，打开远程窗口和终端。
@MainActor final class ControllerRuntime {
    /// 应用自己要用的系统能力。测试时换成替身。
    struct System {
        /// 配对时给对方看的名字。
        var computerName: String
        /// 取出长期身份。要本人按触控 ID 或输密码。
        var unlockIdentity: @Sendable () async throws -> DeviceIdentity
        var isAccessibilityGranted: () -> Bool
        /// 27.3 起可以只放行几个 App。
        var isAccessibilityLimitedToChosenApps: () -> Bool = { false }
        var requestAccessibility: () -> Void
        var open: (URL) -> Void
        var copy: (String) -> Void
        var sendByAirDrop: (WebPage) -> Void = { _ in }
        var showFailure: (String) -> Void
        /// 把窗口带到前面。
        var show: (NSWindowController) -> Void
        /// 把「我的 Mac」带到前面。
        var showDevices: @MainActor () -> Void
        /// 上次选的「截获系统快捷键」，和怎么记下来。
        var capturesSystemShortcuts: Bool
        var saveCapturesSystemShortcuts: (Bool) -> Void
        /// 上次选的「打开应用就连接」，和怎么记下来。
        var connectsOnLaunch = true
        var saveConnectsOnLaunch: (Bool) -> Void = { _ in }
        /// 存着的那几台 Mac 的登录密码。没有就不替人解锁。
        var passwords: SavedPasswords?
        /// 人没在看的时候叫他一声。没给就不叫。
        var notifications = SystemNotifications()
        /// 写进「反馈问题…」里的。
        var thisMac = ReportedMac.current
    }

    let model = ControllerModel()

    private let book: HostBook
    private let system: System
    private let devices: RemoteDesktop.Devices
    private let terminals: RemoteTerminals
    private let sessionPort: UInt16
    private let patience: RemoteSession.Patience
    private let inspector: HostInspector
    private let linkLog: LinkLog?
    private let notifications: RemoteNotifications
    private let identity: OwnerConfirmed<UnlockedIdentity>
    private let credential: OwnerConfirmed<ConnectionIdentity>
    /// 这台 Mac 自己的编号。还没有存下的身份时，确认过一次本人才知道。
    private var ownID: DeviceID?
    private var desktops: [DeviceID: RemoteDesktop] = [:]
    private var windows: [DeviceID: RemoteWindowController] = [:]
    private var unlocks: [DeviceID: RemoteUnlock] = [:]
    /// 窗口已经关了，还在和那台 Mac 告别。退出应用前要等它们说完。
    private var farewell: Task<Void, Never>?
    private var followers: [DeviceID: ModelFollower] = [:]
    private var found: [NearbyHostBrowser.Found] = []
    /// 上次拨过去，应答的是别的机器的那些地址。
    private var strangers: [DeviceID: Set<NWEndpoint>] = [:]
    /// 正在从终端把它的 PeaceDeskHost 叫起来的那几台。
    private var starting: [DeviceID: Task<Void, Never>] = [:]
    /// 点了「打开屏幕共享」，正在敲门的那几台。
    private var openingScreenSharing: Set<DeviceID> = []
    private lazy var reachWatch = ReachWatch(every: .seconds(30)) { [weak self] in await self?.lookAtReach() }
    private var browser: NearbyHostBrowser?
    private lazy var pairing: ControllerPairingDesk = makePairingDesk(port: LinkPorts.pairing)
    private lazy var ports = makePorts()
    private var problemReport: ProblemReportWindowController?
    private lazy var settings = SettingsWindowController(model: model)

    /// - Parameter folder: 记着的被控机和终端的钥匙放在这里。
    convenience init(folder: URL, system: System) throws {
        self.init(book: try HostBook(url: HostBook.file(in: folder)), system: system, terminals: RemoteTerminals(folder: folder), linkLog: LinkLog(url: LinkLog.file))
        // 不用等连过一次画面，也不用按指纹，就能开终端和映射端口。
        ownID = DeviceIdentity.savedID(at: folder.appending(path: "identity"))
    }

    /// - Parameters:
    ///   - linkLog: nil 表示不记。
    ///   - confirmationLasts: 确认过一次本人，长期身份和连接用的证书各能用多久。
    init(book: HostBook, system: System, terminals: RemoteTerminals, devices: RemoteDesktop.Devices = .init(), sessionPort: UInt16 = LinkPorts.session,
         pairingPort: UInt16 = LinkPorts.pairing, patience: RemoteSession.Patience = .init(), inspector: HostInspector = .init(), linkLog: LinkLog? = nil,
         confirmationLasts: (identity: Duration, certificate: TimeInterval) = (.seconds(300), ConnectionIdentity.controllerValidity)) {
        self.book = book
        self.system = system
        self.terminals = terminals
        self.devices = devices
        self.sessionPort = sessionPort
        self.patience = patience
        self.inspector = inspector
        self.linkLog = linkLog
        notifications = RemoteNotifications(system: system.notifications)
        let identity = OwnerConfirmed.identity(lasting: confirmationLasts.identity, unlock: system.unlockIdentity)
        self.identity = identity
        credential = .connection { try await identity.current().identity.issueConnectionIdentity(validFor: confirmationLasts.certificate) }
        pairing = makePairingDesk(port: pairingPort)
        model.hosts = book.hosts
        refreshPermissions()
        model.capturesSystemShortcuts = system.capturesSystemShortcuts
        model.connectsOnLaunch = system.connectsOnLaunch
        model.notifies = notifications.choices
        notifications.windows = { [weak self] in self?.notifyingWindows ?? [:] }
        notifications.showDevicesIfNothingIsOpen = { if !QuickLinkDesk.hasOpenWindow() { system.showDevices() } }
        model.perform = { [weak self] in self?.perform($0) }
        model.canShowNextMac = { [weak self] in (self?.macsInView.count ?? 0) > 1 }
    }

    /// 在局域网里找被控机。第一次会弹出「本地网络」授权。
    func startBrowsing() {
        let browser = NearbyHostBrowser()
        self.browser = browser
        browser.start(onChange: { [weak self] found in Task { @MainActor in self?.nearbyChanged(found) } },
                      onDenied: { [weak self] isDenied in Task { @MainActor in self?.model.isLocalNetworkDenied = isDenied } })
    }

    /// 退出之前调：告诉每台被控机这边是主动离开的，它们才会马上锁屏。
    func shutDown() async {
        browser?.stop()
        reachWatch.stop()
        for start in starting.values { start.cancel() }
        pairing.close()
        await withDiscardingTaskGroup { group in
            for desktop in desktops.values { group.addTask { await desktop.close() } }
        }
        await farewell?.value
        ports.stop()
        terminals.stop()
    }

    /// 应用回到前台时调：授权可能刚在系统设置里改过。
    func refreshPermissions() {
        (model.isAccessibilityGranted, model.isAccessibilityLimitedToChosenApps) = (system.isAccessibilityGranted(), system.isAccessibilityLimitedToChosenApps())
    }

    /// - Parameter ownName: 这台 Mac 在局域网里的名字，不带「.local」。
    func nearbyChanged(_ found: [NearbyHostBrowser.Found], ownName: String? = SCDynamicStoreCopyLocalHostName(nil) as String?) {
        self.found = found
        // 这台 Mac 上也装着 PeaceDeskHost 时，找到的里面有它自己。
        let ownAddress = ownName.map { $0 + ".local" }
        model.nearby = found.filter { $0.address == nil || $0.address != ownAddress }.map(\.host)
    }

    // MARK: 界面上的动作

    private func perform(_ action: ControllerAction) {
        switch action {
        case .connect(let id): connect(id)
        case .disconnect(let id): windows[id]?.disconnect()
        case .showWindow(let id): windows[id].map(system.show)
        case .showNextMac: showNextMac(after: nil)
        case .startPairing(let address): Task { await pairing.start(address: address) }
        case .startPairingNearby(let id): Task { await pairing.start(address: found.first { $0.host.id == id }?.address) }
        case .answerPairing(let matches): Task { await pairing.answer(matches: matches) }
        case .closePairing: pairing.close()
        case .rename(let id, let name):
            change(id) { $0.givenName = name }
            if let session = model.sessions[id] { (session.hostName, session.isNameGiven) = (name, true) }
        case .setAddresses(let id, let addresses): change(id) { $0.addresses = addresses }
        case .removeHost(let id):
            close(id)
            save { try book.remove(id) }
            do { try system.passwords?.forget(id) } catch { system.showFailure(String(localized: "没能删掉存着的密码：\(error.localizedDescription)")) }
        case .setCapturesSystemShortcuts(let captures):
            model.capturesSystemShortcuts = captures
            system.saveCapturesSystemShortcuts(captures)
            for desktop in desktops.values { desktop.screen.capturesSystemShortcuts = captures }
        case .setConnectsOnLaunch(let connects):
            model.connectsOnLaunch = connects
            system.saveConnectsOnLaunch(connects)
        case .setNotifies(let choices): (model.notifies, notifications.choices) = (choices, choices)
        case .openTerminal(let id): openTerminal(id)
        case .showPorts(let id): ports.openPanel(for: id)
        case .watchReach(let isWatching): watchReach(isWatching)
        case .openAccessibilitySettings: system.requestAccessibility()
        case .openLocalNetworkSettings: openLocalNetworkSettings()
        case .openWebPage(let page): system.open(page.url)
        case .copyAddress(let page): system.copy(page.url.absoluteString)
        case .sendAddressByAirDrop(let page): system.sendByAirDrop(page)
        case .reportProblem: reportProblem()
        case .showSettings: system.show(settings)
        case .openScreenSharing(let id): openScreenSharing(id, sayWhyNot: system.showFailure)
        case .copyUnlockCommand(let id): if !copyUnlockCommand(id) { system.showFailure(Self.noAddress) }
        case .copyHostStartCommand: system.copy(HostAppStarter.command)
        case .copyQuickLink(let id): system.copy(QuickLink.address(of: id))
        case .setTrustsQuickLinks(let id, let trusts): change(id) { $0.trustsQuickLinks = trusts }
        }
    }

    private func perform(_ action: SessionAction, for id: DeviceID) {
        unlocks[id]?.personDid(action)
        switch action {
        case .show(let request):
            // 窗口最小化只是暂时不看，不是一项设置。
            change(id) { host in
                host.request = request
                host.request.isWatching = true
            }
        case .shareClipboard(let sends, let receives): change(id) { $0.clipboard = ClipboardChoice(sends: sends, receives: receives) }
        case .rememberScreenCover(let covers): change(id) { $0.coversScreen = covers }
        case .letTerminalWriteClipboard(let lets): change(id) { $0.letsTerminalWriteClipboard = lets }
        case .disconnect: windows[id]?.disconnect()
        case .toggleFullScreen: windows[id]?.perform(.toggleFullScreen)
        case .toggleMini: windows[id]?.perform(.toggleMini)
        case .showNextMac: showNextMac(after: id)
        case .openAccessibilitySettings: system.requestAccessibility()
        case .openScreenSharing: openScreenSharing(id) { [weak self] in self?.desktops[id]?.model.notice = $0 }
        // 按钮按下去就会说「已拷贝」，没拷成在同一个地方改口。
        case .copyUnlockCommand: if !copyUnlockCommand(id) { desktops[id]?.model.notice = Self.noAddress }
        case .openTerminal: openTerminal(id)
        case .showPorts: ports.openPanel(for: id)
        case .authorizeTerminal: authorizeTerminal(id)
        case .startHostApp: startHostApp(id)
        // 没叫成的原因留到人下一次操作。
        case .reconnect: if case .failed = desktops[id]?.model.hostCall { desktops[id]?.model.hostCall = nil }
        default: break
        }
    }

    private func openLocalNetworkSettings() { system.open(PrivacySettings.localNetwork.url) }

    /// 每次都重新拼：开着的那张可能是断开之前的。
    private func reportProblem() {
        let text = ProblemReport.text(on: system.thisMac, about: model, recent: linkLog?.recentLinks() ?? [])
        problemReport?.close()
        let window = ProblemReportWindowController(text: text) { [system] in
            system.copy(text)
            system.open(WebPage.newIssue.url)
        }
        problemReport = window
        system.show(window)
    }

    private func change(_ id: DeviceID, _ body: (inout SavedHost) -> Void) { save { try book.update(id, body) } }

    private func save(_ body: () throws -> Void) {
        do { try body() } catch { system.showFailure(String(localized: "没能保存：\(error.localizedDescription)")) }
        model.hosts = book.hosts
    }

    // MARK: 远程窗口

    private func connect(_ id: DeviceID) {
        guard let host = book[id] else { return }
        if let desktop = desktops[id] {
            if case .ended = desktop.model.phase {
                desktop.session.start()
                unlocks[id]?.personDid(.reconnect)
            }
            windows[id].map(system.show)
            return
        }
        do {
            let desktop = try RemoteDesktop(host: host, path: path(to: id), patience: patience, devices: devices, onAction: { [weak self] in self?.perform($0, for: id) },
                                            onPhase: { [weak self] in self?.phaseChanged($0, of: id) })
            desktop.screen.capturesSystemShortcuts = model.capturesSystemShortcuts
            desktop.extraScreens.show = system.show
            desktop.files.onEnded = { [weak self, model = desktop.model] in self?.notifications.filesEnded($0, sent: $1, since: $2, with: id, named: model.hostName) }
            desktops[id] = desktop
            desktop.model.screenCover.isAutomatic = host.coversScreen
            desktop.model.terminal = host.terminal
            desktop.model.macModel = host.macModel
            desktop.model.letsTerminalWriteClipboard = host.letsTerminalWriteClipboard ?? false
            desktop.session.onSummary = { [linkLog] in linkLog?.append($0.line()) }
            followers[id] = ModelFollower { [weak self, model = desktop.model] in self?.remember(model.terminal, model.macModel, model.hostVersion, model.privateNetworkAddresses, of: id) }
            model.sessions[id] = desktop.model
            let window = RemoteWindowController(model: desktop.model, screenView: desktop.screen)
            window.openLocalNetworkSettings = { [weak self] in self?.openLocalNetworkSettings() }
            window.showDevices = system.showDevices
            window.openWebPage = { [weak self] in self?.system.open($0.url) }
            window.onClose = { [weak self] in self?.close(id) }
            windows[id] = window
            unlocks[id] = system.passwords.map { RemoteUnlock(session: desktop.model, passwords: $0, window: window.window) { [session = desktop.session] in session.send($0) } }
            system.show(window)
            desktop.session.start()
        } catch {
            system.showFailure(String(localized: "这台 Mac 显示不了远程画面：\(error.localizedDescription)"))
        }
    }

    /// 开着画面的几台，照列表里的次序，各带着该到前面来的那个窗口。窗口全缩在程序坞里的不算。
    private var macsInView: [(id: DeviceID, window: NSWindowController)] {
        book.hosts.compactMap { host in
            guard let main = windows[host.id], let window = desktops[host.id]?.extraScreens.windowToBringForward(main: main) else { return nil }
            return (host.id, window)
        }
    }

    /// 轮着来，只有一台时什么都不做。原来那台上还按着的键，它的窗口一不在前面就全松开了。
    private func showNextMac(after current: DeviceID?) {
        let macs = macsInView
        guard macs.count > 1 else { return }
        system.show(macs[macs.firstIndex { $0.id == current }.map { ($0 + 1) % macs.count } ?? 0].window)
    }

    /// 断开并关掉窗口。人自己关窗口时也走到这里。
    private func close(_ id: DeviceID) {
        guard let desktop = desktops.removeValue(forKey: id) else { return }
        followers[id] = nil
        starting[id]?.cancel()
        unlocks.removeValue(forKey: id)?.close()
        model.sessions[id] = nil
        let window = windows.removeValue(forKey: id)
        window?.close()
        farewell = Task { [earlier = farewell] in
            await desktop.close()
            // 正在关的窗口要留到它关完，这里放手得太早会崩。
            withExtendedLifetime(window) {}
            await earlier?.value
        }
    }

    private func phaseChanged(_ phase: ConnectionPhase, of id: DeviceID) {
        guard let desktop = desktops[id] else { return }
        switch phase {
        case .connected:
            desktop.model.hostCall = nil
            change(id) {
                $0.lastConnectedAt = .now
                $0.lastAddress = desktop.model.route?.address ?? $0.lastAddress
                $0.needsPairing = nil
            }
        case .ended(.refused), .ended(.byHost(.unpaired)): change(id) { $0.needsPairing = true }
        case .connecting, .reconnecting, .ended: break
        }
    }

    /// 连上之后它陆续说的，什么时候到就什么时候记。
    private func remember(_ terminal: TerminalAccess?, _ macModel: String?, _ hostVersion: String?, _ addresses: [String]?, of id: DeviceID) {
        change(id) {
            if let terminal, RemoteShell.usableUserName(terminal.userName) != nil { $0.terminal = terminal }
            if let macModel, (1...32).contains(macModel.utf8.count) { $0.macModel = macModel }
            if let hostVersion, AppVersion(hostVersion) != nil { $0.hostVersion = hostVersion }
            $0.learnAddresses(addresses)
        }
    }

    private func path(to id: DeviceID) -> RemoteSession.Path {
        RemoteSession.Path(connect: { [weak self] purpose in
            guard let target = await self?.target(id), let identity = try await self?.identity(for: purpose, of: id) else { throw LinkError.closed }
            return try await HostDialer(dial: { try await SecureChannel.connect(to: $0, as: identity, host: target.peer, background: purpose == .files) },
                                        onFailure: { failures in Task { @MainActor in self?.strangers[id] = Set(failures.filter { $0.value == .wrongDevice }.keys) } })
                .connect(to: target.candidates)
        }, needsOwner: { [weak self] in await self?.needsOwner() ?? false }, confirmOwner: { [weak self] in _ = try await self?.confirmOwner() },
        inspect: { [weak self] in
            guard let self else { return .silent }
            return await inspect(id)
        })
    }

    /// 接下来要用身份的话，得先弹指纹框。
    private func needsOwner() async -> Bool {
        if await credential.ready != nil { return false }
        return await identity.ready == nil
    }

    /// 会弹指纹框，人刚点过才能调。刚按过的不用再按。
    private func confirmOwner() async throws -> ConnectionIdentity {
        let identity = try await credential.current()
        ownID = identity.device
        return identity
    }

    /// 人自己点了传文件、点了把一块屏开在新窗口里，可以弹指纹框。会话在这之前已经问过；剪贴板、断线后接着传的文件是它们自己要连，人不一定在。
    private func identity(for purpose: ChannelOpening.Purpose, of id: DeviceID) async throws -> ConnectionIdentity {
        let desktop = desktops[id], model = desktop?.model
        let isAskedFor = switch purpose {
        case .files: model.map { isWaitedFor($0.files) } ?? false
        case .screen(let request): desktop?.extraScreens.isWaitedFor(request.display) ?? false
        case .session, .clipboard: false
        }
        if !isAskedFor, await needsOwner() {
            if model?.waitsForOwner == false { model?.waitsForOwner = true }
            throw LinkError.ownerNeeded
        }
        let identity = try await confirmOwner()
        if model?.waitsForOwner == true { model?.waitsForOwner = false }
        return identity
    }

    /// 人刚打开一个文件夹，或者刚开始传。已经在传的有自己的连接，用不着再开。
    private func isWaitedFor(_ files: FilePanelModel) -> Bool {
        files.isLoading || files.transfers.contains { !$0.hasEnded && $0.totalBytes == 0 } && !files.transfers.contains { $0.state == .waitingToResume }
    }

    private func inspect(_ id: DeviceID) async -> UnreachableReason? {
        guard let host = book[id] else { return .silent }
        let nearby = Array(found.filter { $0.host.id == id }.prefix(8)), mayNeedPrivateNetwork = inspector.mayNeedPrivateNetwork(host.knownAddresses, nearby: nearby)
        if let model = desktops[id]?.model, model.mayNeedPrivateNetwork != mayNeedPrivateNetwork { model.mayNeedPrivateNetwork = mayNeedPrivateNetwork }
        return await inspector.reason(host.knownAddresses, nearby: nearby, sessionPort: sessionPort, strangers: strangers[id] ?? [])
    }

    /// 局域网里找到的，加上上次连上的、手填的和它自己说的。每次重连都重新取：地址可能刚改过，也可能换了网络。
    private func target(_ id: DeviceID) -> (peer: PairedPeer, candidates: [HostDialer.Candidate])? {
        guard let host = book[id] else { return nil }
        // 广播谁都能发。有人冒名登记几百个的话，一起去拨会用光描述符，真的那台也连不上。
        var candidates = found.filter { $0.host.id == id }.prefix(8).map { HostDialer.Candidate(endpoint: $0.endpoint, isNearby: true) }
        for address in host.knownAddresses {
            let endpoint = address.endpoint(defaultPort: sessionPort)
            guard !candidates.contains(where: { $0.endpoint == endpoint }) else { continue }
            candidates.append(HostDialer.Candidate(endpoint: endpoint, isNearby: Self.isNearby(endpoint)))
        }
        return (host.peer, candidates)
    }

    private static func isNearby(_ endpoint: NWEndpoint) -> Bool {
        guard case .hostPort(let host, _) = endpoint else { return false }
        // 「.local」名字只在同一个局域网里解析得到。
        if case .name(let name, _) = host { return name.hasSuffix(".local") }
        return SocketAddress(host: host, port: 0).map(LocalNetwork.contains) ?? false
    }

    // MARK: 列表上的通不通

    private func watchReach(_ isWatching: Bool) {
        guard !isWatching else { return reachWatch.start() }
        reachWatch.stop()
        // 不看的时候它可能睡着了、断网了，留着的绿点会骗人。
        model.reach = [:]
    }

    /// 在附近的、正连着的不用试；没有私有网络地址的，不在附近就肯定连不上。
    private func lookAtReach() async {
        let hosts = book.hosts.filter { host in
            switch model.sessions[host.id]?.phase {
            case .connecting, .connected, .reconnecting: false
            case .ended, nil: !found.contains { $0.host.id == host.id } && host.knownAddresses.contains(where: \.isOnPrivateNetwork)
            }
        }
        model.reach = Dictionary(hosts.map { ($0.id, model.reach[$0.id] ?? .trying) }, uniquingKeysWith: { first, _ in first })
        await withTaskGroup(of: (DeviceID, HostReach).self) { group in
            for host in hosts { group.addTask { [inspector, sessionPort] in (host.id, await inspector.reach(host.knownAddresses, sessionPort: sessionPort)) } }
            for await (id, reach) in group where !Task.isCancelled { model.reach[id] = reach }
        }
    }

    // MARK: 终端

    /// 已经开着的带到前面，要新的用 ⌘T。
    private func openTerminal(_ id: DeviceID) {
        if let window = TerminalWindowController.openWindow(to: id) { return system.show(window) }
        let access = access(to: id)
        // 从没打开过「远程登录」的 Mac 还没有 SSH 的公钥。按完指纹再说登录不了就晚了，窗口还会一遍遍地重连。
        guard access?.hostKeys.isEmpty != true else { return system.showFailure(String(localized: "那台 Mac 没打开「远程登录」。到它的「系统设置 → 通用 → 共享」里打开，再连一次画面，就能开终端了")) }
        guard ownID == nil, access != nil else { return openNewTerminal(id) }
        // 会话名里有这台 Mac 自己的编号，还不知道就要先确认一次本人。
        Task {
            do {
                _ = try await confirmOwner()
                // 等的时候又点了一次的话，已经有一个了。
                openTerminal(id)
            } catch let error as LinkError where error == .ownerDeclined {
            } catch {
                system.showFailure(String(localized: "打不开终端：\(error.localizedDescription)"))
            }
        }
    }

    private func openNewTerminal(_ id: DeviceID) {
        do {
            let window = try terminals.makeWindow(to: id, named: book[id]?.name ?? "", allowsClipboardWrite: { [weak self] in self?.book[id]?.letsTerminalWriteClipboard ?? false },
                                                  makeShell: { [weak self] session in
                                                      guard let self else { throw LinkError.closed }
                                                      return try shell(for: id, session: session)
                                                  })
            window.onBell = { [notifications] terminal, words in notifications.terminalRang(terminal, saying: words()) }
            window.onStop = { [notifications] in notifications.terminalStopped($0) }
            system.show(window)
        } catch {
            system.showFailure(String(localized: "打不开终端：\(error.localizedDescription)"))
        }
    }

    /// 会为它们弹通知的窗口，按通知的标识找。
    private var notifyingWindows: [String: NSWindow] {
        let terminals = TerminalWindowController.openWindows.map { (RemoteNotifications.id(of: $0), $0.window) }
        let remote = windows.flatMap { host, window in [RemoteNotifications.filesID(of: host), RemoteNotifications.missedFilesID(of: host)].map { ($0, window.window) } }
        return Dictionary(terminals + remote) { first, _ in first }.compactMapValues(\.self)
    }

    private func shell(for id: DeviceID, session: String) throws -> RemoteShell {
        guard let host = book[id], let access = access(to: id) else { throw TerminalUnavailable(reason: String(localized: "先连上那台 Mac 的画面，再开终端")) }
        guard let ownID else { throw TerminalUnavailable(reason: String(localized: "先连一次那台 Mac，确认是你本人，再开终端")) }
        var addresses = host.systemAddresses(isAtHome: false)
        if let working = desktops[id]?.model.route?.address { addresses = [working] + addresses.filter { $0 != working } }
        guard !addresses.isEmpty else { throw TerminalUnavailable(reason: Self.noAddress) }
        return try RemoteShell(host: id, addresses: addresses, port: access.port, userName: access.userName, hostPublicKeys: access.hostKeys, controller: ownID, session: session,
                               isKeyAuthorized: access.isKeyAuthorized)
    }

    private func access(to id: DeviceID) -> TerminalAccess? { desktops[id]?.model.terminal ?? book[id]?.terminal }

    private struct TerminalUnavailable: LocalizedError {
        var reason: String
        var errorDescription: String? { reason }
    }

    private func authorizeTerminal(_ id: DeviceID) {
        do { desktops[id]?.session.send(.authorizeTerminal(publicKey: try terminals.publicKeyLine())) } catch {
            system.showFailure(String(localized: "没能准备终端的钥匙：\(error.localizedDescription)"))
        }
    }

    /// 那台 Mac 开着、PeaceDeskHost 没在运行：从它的 SSH 把 PeaceDeskHost 打开，接着自己连回去。
    private func startHostApp(_ id: DeviceID) {
        guard let desktop = desktops[id], starting[id] == nil else { return }
        let model = desktop.model
        guard let access = access(to: id) else { return model.hostCall = .failed(String(localized: "还没连上过那台 Mac，没法从这里把它叫起来。到它跟前打开 PeaceDeskHost。")) }
        guard !access.hostKeys.isEmpty else { return model.hostCall = .failed(String(localized: "那台 Mac 没打开「远程登录」，没法从这里把它叫起来。到它跟前打开 PeaceDeskHost。")) }
        guard access.isKeyAuthorized else {
            system.copy(HostAppStarter.command)
            model.hostCall = .failed(String(localized: "在终端里登录那台 Mac，粘贴已经拷好的命令，再按回车。"))
            return openTerminal(id)
        }
        model.hostCall = .calling
        starting[id] = Task {
            defer { starting[id] = nil }
            do {
                _ = try await confirmOwner()
                try await terminals.startHostApp(through: shell(for: id, session: "1"))
                // 等的时候窗口可能关了，也可能已经自己连回来了。
                guard desktops[id] === desktop, model.phase != .connected else { return }
                desktop.session.reconnect()
                // 命令成了，不等于连得上：点过「停止接受连接」的，重新打开也还是不接受。不说清楚，人会一遍一遍地叫。
                let deadline = ContinuousClock.now + patience.untilUnreachable
                while model.phase != .connected, .now < deadline { try await Task.sleep(for: patience.checkInterval) }
                model.hostCall = model.phase == .connected ? nil : .started
            } catch let error as LinkError where error == .ownerDeclined {
                model.hostCall = nil
            } catch {
                model.hostCall = .failed(error.localizedDescription)
            }
        }
    }

    // MARK: 端口映射

    private func makePorts() -> RemotePorts {
        RemotePorts(controller: model, terminals: terminals, open: system.open, show: system.show,
                    save: { [weak self] id, mappings in self?.change(id) { $0.portMappings = mappings } },
                    makeShell: { [weak self] id, forwards in
                        guard var shell = try self?.shell(for: id, session: "1") else { throw LinkError.closed }
                        shell.forwards = forwards
                        return shell
                    })
    }

    // MARK: 登录窗口和重启后

    /// 先敲一敲门：「屏幕共享」没开还去打开，系统只会说连不上，人不知道为什么。
    /// - Parameter sayWhyNot: 没去打开的话，原因说在人点的那个地方。
    private func openScreenSharing(_ id: DeviceID, sayWhyNot: @escaping (String) -> Void) {
        guard let host = book[id], !openingScreenSharing.contains(id) else { return }
        // 画面正走着的地址最可靠：眼前的 Wi-Fi 和家里是同一个网段时，光看地址会选错。带网卡编号的只有在家才会用到，那时按网段挑不会错。
        let session = desktops[id]?.model, working = session?.phase == .connected ? session?.route.flatMap { HostAddress($0.address) } : nil
        let others = (strangers[id] ?? []).compactMap { endpoint -> NWEndpoint.Host? in if case .hostPort(let host, _) = endpoint { host } else { nil } }
        let addresses = working.flatMap { $0.isLinkLocal ? nil : [$0.host] } ?? host.systemAddresses(isAtHome: false).filter { !others.contains(NWEndpoint.Host($0)) }
        guard let likeliest = addresses.first else { return sayWhyNot(Self.noAddress) }
        // 只敲它自己的门。私有网络里的地址只属于它，先问它们。家里的地址要人在家才是它：在别处，出声的是别人的机器，公司的防火墙还会替不在的机器回一句「拒绝」。
        let isOnPrivateNetwork = inspector.isOnPrivateNetwork()
        var own = working != nil ? [] : addresses.filter { HostAddress($0).map { $0.isOnPrivateNetwork && ($0.isName || isOnPrivateNetwork) } ?? false }
        if own.isEmpty, likeliest == working?.host || HostAddress(likeliest).map({ $0.isOnThisNetwork || $0.isName }) == true { own = [likeliest] }
        openingScreenSharing.insert(id)
        Task {
            defer { openingScreenSharing.remove(id) }
            let (answering, isOff) = await knockOnScreenSharing(at: own)
            if isOff { return sayWhyNot(Self.screenSharingIsOff) }
            // 都没有回音说明不了什么，照样打开：它重启后停在登录窗口时，私有网络还没连上，在家只有局域网的能用。
            openScreenSharing(at: answering ?? likeliest)
        }
    }

    /// 有一个地址应了就是它，不等其余的。一个都没应、又有明说没人在等的，就是没开。
    private func knockOnScreenSharing(at addresses: [String]) async -> (answering: String?, isOff: Bool) {
        await withTaskGroup(of: (String, HostInspector.Echo).self) { group in
            for address in addresses {
                group.addTask { [knock = inspector.knock] in (address, await knock(.hostPort(host: NWEndpoint.Host(address), port: 5_900))) }
            }
            defer { group.cancelAll() }
            var isOff = false
            for await (address, echo) in group {
                if echo == .answers { return (address, false) }
                isOff = isOff || echo == .refused
            }
            return (nil, isOff)
        }
    }

    /// 只写地址，不带用户名：换了地方，那个地址上可能是别人的机器。
    private func openScreenSharing(at address: String) {
        var link = URLComponents()
        (link.scheme, link.host) = ("vnc", address.contains(":") ? "[\(address)]" : address)
        if let url = link.url { system.open(url) }
    }

    /// 还不知道地址时拷不成，返回 false。
    private func copyUnlockCommand(_ id: DeviceID) -> Bool {
        guard let host = book[id], let address = host.systemAddress(isAtHome: true) else { return false }
        // 存下的也要再查一遍：可能是以前没查时存的。
        system.copy("ssh " + (RemoteShell.usableUserName(host.terminal?.userName).map { "\($0)@" } ?? "") + address)
        return true
    }

    private static let noAddress = String(localized: "还不知道那台 Mac 的地址。先连上一次，或者在「我的 Mac」的「⋯ → 地址…」里填一个")
    static let screenSharingIsOff = String(localized: "那台 Mac 的「屏幕共享」没开，从这里进不去。要到它前面，在「系统设置 → 通用 → 共享」里打开，只允许你自己的账号。")

    // MARK: 配对

    private func makePairingDesk(port: UInt16) -> ControllerPairingDesk {
        ControllerPairingDesk(name: system.computerName, port: port,
                              identity: { [identity, credential] in
                                  let unlocked = try await identity.current().identity
                                  // 配好就直接连上。等那台开始配对可能过了好几分钟，那时这次指纹已经不作数了，所以连接用的证书现在就签好。
                                  _ = try await credential.current()
                                  return unlocked
                              },
                              onChange: { [weak self] in self?.model.pairing = $0 },
                              onPaired: { [weak self] peer, address in
                                  guard let self else { return }
                                  try book.add(peer, address: address)
                                  model.hosts = book.hosts
                                  // 上次被拒的窗口还开着的话，说的已经不对了，列表也会跟着它一直说要重新配对。
                                  if case .ended = desktops[peer.id]?.model.phase { close(peer.id) }
                              })
    }
}

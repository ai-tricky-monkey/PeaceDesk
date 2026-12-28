import CryptoKit
import PeaceDeskControlKit
import PeaceDeskCore
@testable import PeaceDeskHostKit
@testable import PeaceDeskLink
import PeaceDeskTestKit
import Foundation
import Network
import Synchronization
import XCTest

/// 被控端的菜单和窗口点下去之后，真的发生了什么。只监听 127.0.0.1，系统能力都是替身。
@MainActor final class HostRuntimeTests: XCTestCase {
    private var stops: [() async -> Void] = []

    override func tearDown() async throws {
        for stop in stops { await stop() }
        stops = []
    }

    @MainActor private final class SystemCalls {
        var isLocalNetworkAllowed: Bool? = true, localNetworkAsks = 0
        var launchAgent = HostLaunchAgent.Status.loaded, launchAgentHangs = false
        var canStartAtLogin = true, startsAtLogin: [Bool] = []
        var facts = HostFacts.good, surroundings = HostSurroundings(power: .init(isOnAC: true, batteryPercent: nil))
        /// 每次取画面的结果。没安排就都取得到。
        var pictures: [Bool] = [], picturesTaken = 0
        /// 弹窗没人点，取画面一直没有结果。
        var picturesHang = false
        var folders = HostCheck(title: "文件夹授权", status: .needsAttention, detail: "打不开「文稿」。")
        var requested: [HostPermission] = [], pages: [SystemSettingsPage] = [], webPages: [WebPage] = [], airDropped: [WebPage] = [], copied: [String] = [], exports: [String] = [], failures: [String] = [], quits = 0, windowRequests = 0
        var asked: [Confirmation] = [], answers: [CheckedContinuation<Bool, Never>] = []
        var probe: [HostProbeStep] = []
        var terminals: [RunningTerminal] = [], terminalLooks = 0, askedAbout: Set<DeviceID> = [], continued: [RunningTerminal] = []
        /// 没安排就什么都碰不到：主目录是个不存在的文件夹。
        var uninstaller = HostUninstaller(home: FileManager.default.temporaryDirectory.appending(path: "peacedesk-nobody"), app: nil, refusesPasswords: { false }, devicesWithKeys: { [] },
                                          forgetPreferences: {}, trash: { _ in }, removeLaunchAgent: {})
        var addresses = ["192.168.1.20"]

        var system: HostRuntime.System {
            .init(launchAgent: {
                      while self.launchAgentHangs { try? await Task.sleep(for: .milliseconds(20)) }
                      return self.launchAgent
                  },
                  setStartsAtLogin: { starts in
                      guard self.canStartAtLogin else { throw LinkError.identity("登录项被关掉了") }
                      self.startsAtLogin.append(starts)
                      self.launchAgent = starts ? .loaded : .notInstalled
                  },
                  facts: { self.facts }, surroundings: { self.surroundings }, probe: probe,
                  takesPicture: {
                      self.picturesTaken += 1
                      while self.picturesHang { try? await Task.sleep(for: .milliseconds(20)) }
                      return self.pictures.isEmpty ? true : self.pictures.removeFirst()
                  },
                  openFolders: { self.folders },
                  runningTerminals: { devices in
                      self.terminalLooks += 1
                      self.askedAbout.formUnion(devices)
                      return self.terminals
                  },
                  continueTerminal: { terminal in
                      guard self.terminals.contains(terminal) else { throw RunningTerminals.Gone() }
                      self.continued.append(terminal)
                  },
                  isLocalNetworkAllowed: {
                      self.localNetworkAsks += 1
                      return self.isLocalNetworkAllowed
                  },
                  requestPermission: { self.requested.append($0) }, openSettings: { self.pages.append($0) }, openWebPage: { self.webPages.append($0) }, sendByAirDrop: { self.airDropped.append($0) }, addresses: { self.addresses }, copy: { self.copied.append($0) },
                  export: { self.exports.append($1) },
                  confirm: { question in
                      self.asked.append(question)
                      return await withCheckedContinuation { self.answers.append($0) }
                  },
                  showFailure: { self.failures.append($0) }, showWindowNextTime: { self.windowRequests += 1 }, quit: { self.quits += 1 }, uninstaller: uninstaller)
        }

        func answer(_ agrees: Bool) { answers.removeFirst().resume(returning: agrees) }
    }

    private struct Host {
        let runtime: HostRuntime, machine: FakeHostMachine, calls: SystemCalls, port: UInt16, folder: URL, identity: DeviceIdentity
        @MainActor var model: HostModel { runtime.model }
        var peer: PairedPeer { PairedPeer(id: identity.id, name: "被控", certificate: identity.certificate) }
    }

    private func makeFolder(trusting controllers: [DeviceIdentity] = []) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "peacedesk-runtime-\(UUID().uuidString)")
        let peers = try PeerStore(url: HostRuntime.peers(in: folder))
        for (index, controller) in controllers.enumerated() { try peers.add(PairedPeer(id: controller.id, name: "主控 \(index + 1)", certificate: controller.certificate)) }
        stops.append { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    /// - Parameter machine: 授权之类的状况要在启动之前安排好时才传。
    private func start(in folder: URL, identity: DeviceIdentity? = nil, port: UInt16? = nil, pairingPort: UInt16 = 0, calls: SystemCalls = SystemCalls(), machine: FakeHostMachine = FakeHostMachine(),
                       terminal: (any TerminalGranting)? = nil, patience: HostSession.Patience = .init(), refreshInterval: Duration = .milliseconds(100)) async throws -> Host {
        let identity = try identity ?? .temporary(), port = try port ?? freePort()
        var options = HostServer.Options(), services = machine.services()
        (options.port, options.isLoopbackOnly) = (port, true)
        if let terminal { services.terminal = terminal }
        let runtime = try HostRuntime(folder: folder, identity: identity, services: services, log: HostLog(url: folder.appending(path: "log")), system: calls.system,
                                      options: options, patience: patience, pairingPort: pairingPort, refreshInterval: refreshInterval)
        stops.insert({
            while !calls.answers.isEmpty { calls.answer(false) }
            await runtime.shutDown()
        }, at: 0)
        await runtime.start()
        return Host(runtime: runtime, machine: machine, calls: calls, port: port, folder: folder, identity: identity)
    }

    private func dial(_ controller: DeviceIdentity, to host: Host) async throws -> SecureChannel {
        let channel = try await SecureChannel.connect(to: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: host.port)!), as: controller.issueConnectionIdentity(validFor: 3_600),
                                                      host: host.peer, timeout: .seconds(2))
        stops.insert({ channel.close() }, at: 0)
        return channel
    }

    private func connect(_ controller: DeviceIdentity, to host: Host, opening: ChannelOpening = ChannelOpening(purpose: .session), request: StreamRequest = StreamRequest()) async throws -> SecureChannel {
        let channel = try await dial(controller, to: host)
        try await channel.send(json: opening)
        try await channel.send(json: ControllerMessage.show(request))
        return channel
    }

    /// 连上去看着，和真的主控端一样开着实时通道。它一直不出声，被控端就当它断着，也不知道画面往哪里发。
    private func watch(_ host: Host, as controller: DeviceIdentity) async throws -> SecureChannel {
        let channel = try await connect(controller, to: host)
        guard case .welcome(let welcome) = try await channel.receive(json: HostMessage.self) else { throw LinkError.closed }
        let link = try RealtimeLink.controller(to: XCTUnwrap(channel.remoteAddress(port: welcome.realtimePort)), secret: welcome.realtimeSecret), receiver = VideoReceiver(link: link, isLocal: true) { _ in }
        link.start { _ = receiver.handle($0) }
        stops.insert({
            receiver.stop()
            link.close()
        }, at: 0)
        return channel
    }

    // MARK: 测试

    /// 丢了主控端的人在本机点了停止，重启一下就又开门等于没停。
    func testStoppingIsRememberedAcrossRestarts() async throws {
        let me = try DeviceIdentity.temporary(), folder = try makeFolder(trusting: [me])
        let first = try await start(in: folder)
        await expect("开始监听") { first.model.isAccepting && first.model.listeningFailure == nil }
        _ = try await connect(me, to: first)
        await expect("有人在控制") { first.model.controller?.name == "主控 1" }
        first.model.perform(.stopAccepting)
        await expect("先问一句") { first.calls.answers.count == 1 }
        first.calls.answer(true)
        await expect("停下并断开") { !first.model.isAccepting && first.model.controller == nil }
        await first.runtime.shutDown()

        let second = try await start(in: folder, identity: first.identity, port: first.port)
        XCTAssertFalse(second.model.isAccepting)
        await assertUnreachable(me, second)
        second.model.perform(.resumeAccepting)
        await expect("恢复") { second.model.isAccepting }
        await expectReachable(me, second)
    }

    func testPressingStopAndResumeQuicklyEndsWithTheLastOne() async throws {
        let me = try DeviceIdentity.temporary(), host = try await start(in: makeFolder(trusting: [me]))
        for _ in 0..<5 {
            host.model.perform(.stopAccepting)
            host.model.perform(.resumeAccepting)
        }
        await pause(300)
        XCTAssertTrue(host.model.isAccepting)
        await expectReachable(me, host)
    }

    func testTheDeviceListFollowsConnectionsAndRemoval() async throws {
        let me = try DeviceIdentity.temporary(), host = try await start(in: makeFolder(trusting: [me]))
        host.machine.arrange { $0.terminalKeys[me.id] = "ssh-ed25519 AAAA" }
        await expect("名单") { host.model.devices.count == 1 && host.model.addresses == ["192.168.1.20"] }
        XCTAssertNil(host.model.devices[0].lastConnectedAt)
        let channel = try await connect(me, to: host)
        await expect("记下连接时间") { host.model.devices.first?.lastConnectedAt != nil }
        host.model.perform(.removeDevice(me.id))
        await expect("从名单消失") { host.model.devices.isEmpty }
        var last: HostMessage?
        while let message = try? await channel.receive(json: HostMessage.self) { last = message }
        XCTAssertEqual(last, .goodbye(.unpaired))
        XCTAssertNil(host.machine.now.terminalKeys[me.id])
        await assertUnreachable(me, host)
    }

    /// 那台 Mac 开的终端还在跑，不用人去问，菜单里就有；点了就接，接不上要说。
    func testTerminalsLeftRunningAreOfferedAndContinued() async throws {
        let me = try DeviceIdentity.temporary(), host = try await start(in: makeFolder(trusting: [me]))
        let terminal = RunningTerminal(device: me.id, number: 1, session: .screen(name: "4321.peacedesk-\(me.id)-1."))
        await expect("只问配对过的") { host.calls.askedAbout == [me.id] }
        XCTAssertEqual(host.model.terminals, [])
        host.calls.terminals = [terminal]
        await expect("自己查到") { host.model.terminals == [terminal] }
        host.model.perform(.continueTerminal(terminal))
        await expect("接上") { host.calls.continued == [terminal] }
        XCTAssertEqual(host.calls.failures, [])

        host.calls.terminals = []
        host.model.perform(.continueTerminal(terminal))
        await expect("说清楚") { host.calls.failures == ["没能接上：那个终端找不到了，多半已经结束。"] }
        await expect("没了的不再列") { host.model.terminals == [] }
        // 打开菜单时马上再查，不等下一轮：平时一轮 0.6 秒，等不出这么多次。
        let looks = host.calls.terminalLooks
        for _ in 0..<100 { host.model.perform(.lookForTerminals) }
        await expect("马上再查") { host.calls.terminalLooks >= looks + 100 }
    }

    /// 界面上的名单每几秒才更新一次，点第二下时它可能已经不在了。
    func testRemovingADeviceTwiceIsNotAFailure() async throws {
        let me = try DeviceIdentity.temporary(), host = try await start(in: makeFolder(trusting: [me]))
        await expect("名单") { host.model.devices.count == 1 }
        for _ in 0..<2 { host.model.perform(.removeDevice(me.id)) }
        await expect("从名单消失") { host.model.devices.isEmpty }
        await pause(200)
        XCTAssertEqual(host.calls.failures, [])
        for _ in 0..<2 { host.model.perform(.closePairing) }
        XCTAssertEqual(host.model.pairing, .closed)
    }

    /// 菜单和窗口在启动完成后才出现。第一眼就要是对的，不能先说「都好了」再改口。
    func testTheFirstLookIsAlreadyRight() async throws {
        let calls = SystemCalls(), machine = FakeHostMachine()
        calls.launchAgent = .notLoaded
        machine.arrange { ($0.missingPermissions, $0.controlsOnlyChosenApps) = ([.accessibilityDenied], true) }
        let host = try await start(in: makeFolder(), calls: calls, machine: machine)
        XCTAssertTrue(host.model.controlsOnlyChosenApps)
        XCTAssertEqual(host.model.installation, .notStartedAtLogin)
        XCTAssertEqual(host.model.addresses, ["192.168.1.20"])
        XCTAssertEqual(host.model.problems, [.accessibilityDenied])
        XCTAssertEqual(host.model.macModel, "Mac16,10")
        XCTAssertEqual(host.model.version, "1.2")
        XCTAssertTrue(host.model.isFirstSetup)
    }

    /// 从没给变成只放行几个，问题还是同一个，会话那边不会再说一遍。界面要自己发现，不然人照着做了，还是那句「还没给」。
    func testAllowingOnlyAFewAppsIsNoticed() async throws {
        let machine = FakeHostMachine()
        machine.arrange { $0.missingPermissions = [.accessibilityDenied] }
        let host = try await start(in: makeFolder(trusting: [.temporary()]), machine: machine)
        host.model.systemVersion = OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 0)
        XCTAssertFalse(host.model.controlsOnlyChosenApps)
        XCTAssertTrue(host.runtime.reportText().contains("「系统与 App 保护覆盖」授权：还没给。"), host.runtime.reportText())
        machine.arrange { $0.controlsOnlyChosenApps = true }
        await expect("看出来了") { host.model.controlsOnlyChosenApps }
        XCTAssertTrue(host.runtime.reportText().contains("「系统与 App 保护覆盖」授权：只放行了几个 App。"), host.runtime.reportText())
        machine.arrange { $0.missingPermissions = [] }
        await expect("全部放行") { host.model.problems.isEmpty && !host.model.controlsOnlyChosenApps }
        XCTAssertTrue(host.runtime.reportText().contains("「系统与 App 保护覆盖」授权：给了。"), host.runtime.reportText())
    }

    /// 27.3 上，应用开着的时候给的授权，给全了也读成「只放行了几个」，重新打开才读得对。不重开，人照着做对了，还会被说成点错了。
    func testControlAllowedWhileRunningIsReadAgainByReopeningOnce() async throws {
        let me = try DeviceIdentity.temporary(), machine = FakeHostMachine(), folder = try makeFolder(trusting: [me])
        machine.arrange { $0.missingPermissions = [.accessibilityDenied] }
        let first = try await start(in: folder, machine: machine)
        await pause(300)
        XCTAssertEqual(machine.now.relaunches, 0, "没给的时候不重开")
        machine.arrange { $0.controlsOnlyChosenApps = true }
        await expect("重新打开") { machine.now.relaunches == 1 }
        await expect("没能重开的话，照读到的说") { first.model.controlsOnlyChosenApps }
        XCTAssertEqual(machine.now.relaunches, 1)
        await first.runtime.shutDown()

        // 真的只放行了几个：重开以后还是这样，不能没完没了。
        let second = try await start(in: folder, identity: first.identity, machine: machine)
        XCTAssertTrue(second.model.controlsOnlyChosenApps, "第一眼就说清楚")
        await pause(300)
        XCTAssertEqual(machine.now.relaunches, 1)
        // 系统的说法来回变，也不能跟着一遍遍重开。
        machine.arrange { $0.controlsOnlyChosenApps = false }
        await expect("又没给了") { !second.model.controlsOnlyChosenApps }
        machine.arrange { $0.controlsOnlyChosenApps = true }
        await expect("看出来了") { second.model.controlsOnlyChosenApps }
        XCTAssertEqual(machine.now.relaunches, 1, "刚为这件事重开过")
        let channel = try await connect(me, to: second)
        await expect("有人在控制") { second.model.controller != nil }
        machine.arrange { $0.controlsOnlyChosenApps = false }
        await expect("又没给了") { !second.model.controlsOnlyChosenApps }
        machine.arrange { $0.controlsOnlyChosenApps = true }
        await expect("看出来了") { second.model.controlsOnlyChosenApps }
        try await channel.send(json: ControllerMessage.goodbye)
        await expect("走了") { second.model.controller == nil }
        await pause(300)
        XCTAssertEqual(machine.now.relaunches, 1, "刚重开过的，也不欠着")
    }

    /// 有人正在用，或者正在配对，重开会把他断开。
    func testReopeningNeverInterruptsAnyone() async throws {
        let me = try DeviceIdentity.temporary(), machine = FakeHostMachine()
        machine.arrange { $0.missingPermissions = [.accessibilityDenied] }
        let host = try await start(in: makeFolder(trusting: [me]), machine: machine)
        let channel = try await connect(me, to: host)
        await expect("有人在控制") { host.model.controller != nil }
        machine.arrange { $0.controlsOnlyChosenApps = true }
        await expect("看出来了") { host.model.controlsOnlyChosenApps }
        XCTAssertEqual(machine.now.relaunches, 0)
        withExtendedLifetime(channel) {}

        let other = FakeHostMachine()
        other.arrange { $0.missingPermissions = [.accessibilityDenied] }
        let pairing = try await start(in: makeFolder(), machine: other)
        pairing.model.perform(.openPairing)
        await expect("等着配对") { if case .waiting = pairing.model.pairing { true } else { false } }
        other.arrange { $0.controlsOnlyChosenApps = true }
        await expect("看出来了") { pairing.model.controlsOnlyChosenApps }
        XCTAssertEqual(other.now.relaunches, 0)
        pairing.model.perform(.closePairing)
    }

    /// 从外面连着的时候给全了授权，那一次重开先欠着。不补的话，他断开再连多少遍，读到的都是「只放行了几个」，照着说的移除再加也没用。
    func testTheReopeningIsMadeUpForOnceHeHasLeft() async throws {
        let me = try DeviceIdentity.temporary(), machine = FakeHostMachine(), calls = SystemCalls()
        machine.arrange { $0.missingPermissions = [.accessibilityDenied] }
        // 看得慢一些，断开再连回来总赶在下一次之前。
        let host = try await start(in: makeFolder(trusting: [me]), calls: calls, machine: machine, refreshInterval: .seconds(2))
        /// 换一个地址，它显示出来就是又看过一次了。
        func waitForAnotherLook(_ number: Int) async {
            calls.addresses = ["192.0.2.\(number)"]
            await expect("又看了一次") { host.model.addresses == calls.addresses }
            await pause(50)
        }
        var channel = try await connect(me, to: host)
        await expect("有人在控制") { host.model.controller != nil }
        machine.arrange { $0.controlsOnlyChosenApps = true }
        await expect("看出来了") { host.model.controlsOnlyChosenApps }
        // 断了又连回来，接连两次去看都正好赶上空着的那一瞬间。
        for number in 1...2 {
            try await channel.send(json: ControllerMessage.goodbye)
            await expect("空着") { host.model.controller == nil }
            await waitForAnotherLook(number)
            channel = try await connect(me, to: host)
            await expect("又连回来了") { host.model.controller != nil }
        }
        XCTAssertEqual(machine.now.relaunches, 0, "他还在用")
        try await channel.send(json: ControllerMessage.goodbye)
        await expect("走了就补上", within: 10) { machine.now.relaunches == 1 }
        XCTAssertNil(host.model.controller)
    }

    /// 正在配对、正在实测、问他的话还没回答，也都等完了再补。
    func testTheReopeningWaitsForWhateverIsGoingOn() async throws {
        let me = try DeviceIdentity.temporary()
        func check(_ what: String, _ calls: SystemCalls = SystemCalls(), begin: (Host) async throws -> Void, finish: (Host) -> Void) async throws {
            let machine = FakeHostMachine()
            machine.arrange { $0.missingPermissions = [.accessibilityDenied] }
            let host = try await start(in: makeFolder(trusting: [me]), calls: calls, machine: machine)
            try await begin(host)
            machine.arrange { $0.controlsOnlyChosenApps = true }
            await expect("\(what)：看出来了") { host.model.controlsOnlyChosenApps }
            await pause(500)
            XCTAssertEqual(machine.now.relaunches, 0, what)
            finish(host)
            await expect("\(what)：完了就补上") { machine.now.relaunches == 1 }
            await pause(500)
            XCTAssertEqual(machine.now.relaunches, 1, "\(what)：只补一次")
        }
        try await check("配对", begin: { host in
            host.model.perform(.openPairing)
            await expect("等着配对") { if case .waiting = host.model.pairing { true } else { false } }
        }, finish: { $0.model.perform(.closePairing) })

        let rehearsal = SystemCalls()
        var isRehearsing = true
        rehearsal.probe = [HostProbeStep(title: "慢慢来") { while isRehearsing { try? await Task.sleep(for: .milliseconds(5)) }; return [] }]
        try await check("实测", rehearsal, begin: { host in
            host.model.perform(.runProbe)
            await expect("在做") { if case .running = host.model.probe { true } else { false } }
        }, finish: { _ in isRehearsing = false })

        try await check("问话", begin: { host in
            let channel = try await connect(me, to: host)
            await expect("有人在控制") { host.model.controller != nil }
            host.model.perform(.quit)
            await expect("问一句") { host.calls.answers.count == 1 }
            try await channel.send(json: ControllerMessage.goodbye)
            await expect("他走了，话还没回答") { host.model.controller == nil }
        }, finish: { $0.calls.answer(false) })
    }

    /// 配完没关那一页，人就走了。结果摆着不算正在配对：一直等它的话，从外面给全了授权，读到的也永远是「只放行了几个」。
    func testAPairingThatIsOverDoesNotHoldUpTheReopening() async throws {
        let machine = FakeHostMachine()
        machine.arrange { $0.missingPermissions = [.accessibilityDenied] }
        let host = try await start(in: makeFolder(), machine: machine)
        await host.runtime.pairing.open(for: 0.1)
        await expect("没等到人") { host.model.pairing == .nobodyCame }
        machine.arrange { $0.controlsOnlyChosenApps = true }
        await expect("照样重新打开") { machine.now.relaunches == 1 }
        XCTAssertEqual(host.model.pairing, .nobodyCame, "那一页还没有人关")
    }

    /// 他走之前就读对了，没有什么要补的。
    func testNothingIsOwedOnceTheControlIsReadRight() async throws {
        let me = try DeviceIdentity.temporary(), machine = FakeHostMachine()
        machine.arrange { $0.missingPermissions = [.accessibilityDenied] }
        let host = try await start(in: makeFolder(trusting: [me]), machine: machine), channel = try await connect(me, to: host)
        await expect("有人在控制") { host.model.controller != nil }
        machine.arrange { $0.controlsOnlyChosenApps = true }
        await expect("看出来了") { host.model.controlsOnlyChosenApps }
        machine.arrange { ($0.missingPermissions, $0.controlsOnlyChosenApps) = ([], false) }
        await expect("全部放行") { host.model.problems.isEmpty && !host.model.controlsOnlyChosenApps }
        try await channel.send(json: ControllerMessage.goodbye)
        await expect("走了") { host.model.controller == nil }
        await pause(500)
        XCTAssertEqual(machine.now.relaunches, 0)
    }

    /// 硬盘满了，刚点的「停止接受连接」还没存下来。这时替他重开，关上的门自己又开了。
    func testReopeningNeverUndoesADecisionThatCouldNotBeSaved() async throws {
        let machine = FakeHostMachine()
        machine.arrange { $0.missingPermissions = [.accessibilityDenied] }
        let host = try await start(in: makeFolder(trusting: [.temporary()]), machine: machine)
        chmod(host.folder.path, 0o500)
        defer { chmod(host.folder.path, 0o700) }
        host.model.perform(.stopAccepting)
        XCTAssertTrue(settings(of: host).isAccepting, "没存下来")
        machine.arrange { $0.controlsOnlyChosenApps = true }
        await expect("照读到的说") { host.model.controlsOnlyChosenApps }
        await pause(500)
        XCTAssertEqual(machine.now.relaunches, 0)
        XCTAssertFalse(host.model.isAccepting)
    }

    /// 「反馈问题…」会公开贴在网上。谁连过来、从哪里来，名单里、日志里都有，一样都不能带出去。
    func testTheProblemReportSaysNothingAboutWhoConnects() async throws {
        let me = try DeviceIdentity.temporary(), calls = SystemCalls(), host = try await start(in: makeFolder(trusting: [me]), calls: calls)
        let channel = try await connect(me, to: host)
        await expect("有人在控制") { host.model.controller?.name == "主控 1" }
        _ = channel
        (host.model.hostName, host.model.addresses, host.model.listeningFailure) = ("张三的 Mac mini", ["192.0.2.10", "100.64.0.12"], "zhangsan@example.com")
        host.model.checks = [HostCheck(title: "「张三远程」也在运行", status: .needsAttention, detail: "192.0.2.10")]
        host.model.pairing = .comparing(code: "481926", deviceName: "张三的 iMac")
        host.model.perform(.refreshConnectionHistory)
        await expect("记录里有他") { host.model.connectionHistory?.entries.first?.name == "主控 1" }
        let text = host.runtime.problemReportText()
        XCTAssertTrue(text.hasPrefix("这台 Mac：PeaceDeskHost "), text)
        XCTAssertTrue(text.contains("，macOS ") && text.contains("授权：给了。"), text)
        XCTAssertTrue(text.contains("「帮助 → 反馈问题…」"), "连接的快慢在另一台那里：\(text)")
        for secret in ["主控 1", "张三", "zhangsan", "example.com", "127.0.0.1", "192.0.2.10", "100.64.0.12", "481926"] { XCTAssertFalse(text.contains(secret), "「\(secret)」在里面：\n\(text)") }
        XCTAssertEqual(calls.copied, [])
    }

    /// 记录是从日志里认出来的。日志的说法改了一个字，这里就少一条。
    func testTheHistoryRecognisesWhatTheServerWrites() async throws {
        let one = try DeviceIdentity.temporary(), two = try DeviceIdentity.temporary(), host = try await start(in: makeFolder(trusting: [one, two]))
        func history(_ count: Int) async -> [ConnectionHistory.Entry] {
            await expect("有 \(count) 条") {
                host.model.perform(.refreshConnectionHistory)
                return host.model.connectionHistory?.entries.count == count
            }
            return (host.model.connectionHistory?.entries ?? []).sorted { $0.id < $1.id }
        }
        XCTAssertNil(host.model.connectionHistory, "没打开那一页就不读")
        await assertUnreachable(try .temporary(), host)
        _ = await history(1)
        let first = try await connect(one, to: host)
        await expect("第一台") { host.model.controller?.name == "主控 1" }
        // 刚说过话的才算正在控制。机器忙的时候，等上面那句等得到，它可能已经几秒没出声了。
        try await first.send(json: ControllerMessage.show(StreamRequest()))
        _ = try await connect(two, to: host, opening: ChannelOpening(purpose: .session, isAutomatic: true))
        _ = await history(3)
        _ = try await connect(two, to: host)
        await expect("第二台") { host.model.controller?.name == "主控 2" }
        host.model.perform(.disconnectController)
        await expect("断开") { host.model.controller == nil }
        _ = try await connect(two, to: host, opening: ChannelOpening(purpose: .session, isAutomatic: true))
        _ = await history(5)
        _ = try await connect(one, to: host, opening: ChannelOpening(purpose: .session, version: 0))
        let entries = await history(6)
        XCTAssertEqual(entries.map(\.name), [nil, "主控 1", "主控 2", "主控 2", "主控 2", "主控 1"])
        XCTAssertEqual(Set(entries.map(\.address)), ["127.0.0.1"])
        let outcomes = entries.map(\.outcome)
        XCTAssertEqual([outcomes[0], outcomes[2], outcomes[4], outcomes[5]], [.refused(.unrecognized, times: 1), .refused(.anotherInControl, times: 1), .refused(.disconnectedHere, times: 1), .refused(.versionMismatch, times: 1)])
        for index in [1, 3] { if case .ended(after: _?) = outcomes[index] {} else { XCTFail("没认出是什么时候断开的：\(outcomes[index])") } }
        XCTAssertEqual(host.calls.copied + host.calls.exports, [], "只在这台 Mac 上看")
    }

    /// 清空的时候有人正在控制，多半就是他点的。等他断开，还是要知道他连了多久。
    func testClearingTheHistoryKeepsTheVisitThatIsStillGoing() async throws {
        let one = try DeviceIdentity.temporary(), two = try DeviceIdentity.temporary(), host = try await start(in: makeFolder(trusting: [one, two]))
        _ = try await connect(one, to: host)
        await expect("第一台") { host.model.controller?.name == "主控 1" }
        _ = try await connect(two, to: host)
        await expect("第二台") { host.model.controller?.name == "主控 2" }
        let since = try XCTUnwrap(host.model.controller?.since)
        host.model.perform(.clearConnectionHistory)
        await expect("清空了") { host.model.connectionHistory?.isCleared == true }
        let entry = try XCTUnwrap(host.model.connectionHistory?.entries.first)
        XCTAssertEqual(host.model.connectionHistory?.entries.count, 1)
        XCTAssertEqual([entry.name, entry.address], ["主控 2", "127.0.0.1"])
        XCTAssertEqual(entry.outcome, .open)
        XCTAssertEqual(entry.time.timeIntervalSince(since), 0, accuracy: 1)
        let log = try String(contentsOf: host.folder.appending(path: "log"), encoding: .utf8)
        XCTAssertFalse(log.contains("主控 1"), "文件里也没有了：\(log)")
        host.model.perform(.disconnectController)
        await expect("知道连了多久") {
            host.model.perform(.refreshConnectionHistory)
            guard case .ended(after: _?)? = host.model.connectionHistory?.entries.first?.outcome else { return false }
            return true
        }
        XCTAssertEqual(host.calls.failures, [])
    }

    func testActionsReachTheSystem() async throws {
        let host = try await start(in: makeFolder())
        host.model.perform(.setLocksWhenDisconnected(false))
        XCTAssertFalse(host.model.locksWhenDisconnected)
        XCTAssertFalse(settings(of: host).locksWhenDisconnected)
        host.model.perform(.requestPermission(.accessibility))
        XCTAssertEqual(host.calls.requested, [.accessibility])
        host.model.perform(.openSettings(.sharing))
        XCTAssertEqual(host.calls.pages, [.sharing])
        host.model.perform(.openWebPage(.awayFromHome))
        XCTAssertEqual(host.calls.webPages, [.awayFromHome])
        host.model.perform(.sendAddressByAirDrop(.guide))
        XCTAssertEqual(host.calls.airDropped, [.guide])
        host.model.perform(.copy("100.64.0.10"))
        XCTAssertEqual(host.calls.copied, ["100.64.0.10"])
        host.model.perform(.reopen)
        XCTAssertEqual(host.machine.now.relaunches, 1)
        XCTAssertEqual(host.calls.windowRequests, 1, "新的一份要把窗口带回来，不然看着像闪退")
        host.machine.arrange { $0.canLock = false }
        host.model.perform(.lockScreen)
        await expect("没锁上要说") { host.calls.failures.count == 1 }
        host.model.perform(.quit)
        XCTAssertEqual(host.calls.quits, 1)
        XCTAssertEqual(host.calls.asked, [], "没有人在控制，不用问")
    }

    func testOpeningAtLoginFollowsTheSwitch() async throws {
        let host = try await start(in: makeFolder())
        XCTAssertTrue(host.model.startsAtLogin)
        host.model.perform(.setStartsAtLogin(false))
        XCTAssertFalse(host.model.startsAtLogin)
        await expect("关掉") { host.model.installation == .notStartedAtLogin }
        XCTAssertEqual(settings(of: host).startsAtLogin, false)
        // 从访达里再打开一次，会重新写上自启文件。人关掉过的，要自己再关上。
        host.calls.launchAgent = .loaded
        await expect("再关一次") { host.calls.launchAgent == .notInstalled }
        XCTAssertFalse(host.calls.startsAtLogin.contains(true))

        host.calls.canStartAtLogin = false
        host.model.perform(.setStartsAtLogin(true))
        await expect("说明原因") { host.calls.failures.count == 1 }
        host.calls.canStartAtLogin = true
        host.model.perform(.setStartsAtLogin(true))
        await expect("装好") { host.model.installation == .ready && host.model.startsAtLogin }
    }

    /// 硬盘满了，「停止接受连接」只记在内存里，重新打开以后又自己开了门，以前谁都没被告知。
    func testADecisionThatCouldNotBeSavedIsSaid() async throws {
        let host = try await start(in: makeFolder(trusting: [.temporary()]))
        await expect("开始监听") { self.isListening(host.port) }
        chmod(host.folder.path, 0o500)
        defer { chmod(host.folder.path, 0o700) }
        host.model.perform(.stopAccepting)
        XCTAssertFalse(host.model.isAccepting)
        XCTAssertEqual(host.calls.failures.count, 1)
        XCTAssertTrue(host.calls.failures.first?.contains("没能存下来") ?? false)
        await pause(300)
        XCTAssertEqual(host.calls.failures.count, 1, "说一遍就够")
        chmod(host.folder.path, 0o700)
        await expect("能写了就补上") { !self.settings(of: host).isAccepting }
        host.model.perform(.setLocksWhenDisconnected(false))
        XCTAssertEqual(host.calls.failures.count, 1)
    }

    /// launchd 不肯时直接打开的那一份，崩了就没人再拉起来。人刚在「登录项与扩展」里打开了它，回到窗口就该接着装上，不用再拨一次开关。
    func testComingBackFromSettingsHandsItToLaunchd() async throws {
        let calls = SystemCalls()
        calls.launchAgent = .notLoaded
        let host = try await start(in: makeFolder(), calls: calls)
        XCTAssertEqual(calls.startsAtLogin, [])
        host.model.perform(.refreshChecks)
        await expect("装上了") { host.model.installation == .ready }
        XCTAssertEqual(calls.startsAtLogin, [true])
        host.model.perform(.refreshChecks)
        await pause(200)
        XCTAssertEqual(calls.startsAtLogin, [true], "归它管了就不再装")

        host.model.perform(.setStartsAtLogin(false))
        await expect("关掉") { host.model.installation == .notStartedAtLogin }
        calls.launchAgent = .notLoaded
        host.model.perform(.refreshChecks)
        await pause(200)
        XCTAssertFalse(calls.startsAtLogin.dropFirst().contains(true), "人自己关掉的不替他打开")
    }

    // MARK: 别把自己关在外面

    /// 正在被控制时，点的人多半就在远处。停下来以后只能到这台 Mac 前面恢复。
    func testClosingTheDoorWhileControlledAsksFirst() async throws {
        let me = try DeviceIdentity.temporary(), host = try await start(in: makeFolder(trusting: [me])), channel = try await connect(me, to: host)
        await expect("有人在控制") { host.model.controller != nil }
        for (action, word) in [(HostAction.stopAccepting, "停止接受连接"), (.quit, "退出")] {
            for _ in 0..<2 { host.model.perform(action) }
            await expect("问一句") { host.calls.answers.count == 1 }
            XCTAssertEqual(host.calls.asked.last, .closingTheDoor(action: word))
            host.calls.answer(false)
            await pause(200)
            XCTAssertTrue(host.model.isAccepting)
            XCTAssertNotNil(host.model.controller, "没同意就什么都不变")
            XCTAssertEqual(host.calls.quits, 0)
        }
        XCTAssertEqual(host.calls.asked.count, 2, "连点两下只问一次")
        host.model.perform(.quit)
        await expect("再问") { host.calls.answers.count == 1 }
        host.calls.answer(true)
        await expect("同意了才退出") { host.calls.quits == 1 }
        withExtendedLifetime(channel) {}
    }

    /// 能自己恢复的，和只是少锁一次屏的，都不打断他。
    func testHarmlessActionsAreNotQuestioned() async throws {
        let me = try DeviceIdentity.temporary(), host = try await start(in: makeFolder(trusting: [me])), channel = try await connect(me, to: host)
        await expect("有人在控制") { host.model.controller != nil }
        host.model.perform(.setLocksWhenDisconnected(false))
        XCTAssertFalse(host.model.locksWhenDisconnected)
        host.model.perform(.disconnectController)
        await expect("断开") { host.model.controller == nil }
        XCTAssertTrue(host.model.isAccepting)
        host.model.perform(.stopAccepting)
        XCTAssertFalse(host.model.isAccepting, "没有人在控制，也不用问")
        XCTAssertEqual(host.calls.asked, [])
        withExtendedLifetime(channel) {}
    }

    // MARK: 第一次设置

    /// 监听和查「本地网络」都会让系统弹窗。还没走到那一步时弹出来，人不知道是为了什么。
    func testSetupLeavesTheNetworkAloneUntilItsTurn() async throws {
        let host = try await start(in: makeFolder())
        await pause(300)
        XCTAssertEqual(host.calls.localNetworkAsks, 0)
        XCTAssertFalse(isListening(host.port))
        host.model.perform(.askForLocalNetwork)
        await expect("问过了") { host.model.isLocalNetworkAllowed == true }
        await expect("开始监听") { self.isListening(host.port) }
        XCTAssertTrue(host.model.isAccepting)
    }

    /// 跳过了「本地网络」那一步，也要能配对，配好马上能连。
    func testPairingDuringSetupStartsListening() async throws {
        let host = try await start(in: makeFolder())
        host.model.perform(.openPairing)
        await expect("开始监听") { self.isListening(host.port) }
        host.model.perform(.closePairing)
    }

    /// 走完别的几步，配对的门还关着，要人点了才开，关了就真的关上。没给键盘和鼠标的授权也能配对。
    func testNobodyCanPairUntilItIsAskedFor() async throws {
        let machine = FakeHostMachine(), pairingPort = try freePort()
        machine.arrange { $0.missingPermissions = [.accessibilityDenied] }
        let host = try await start(in: makeFolder(), pairingPort: pairingPort, machine: machine)
        host.model.perform(.askForLocalNetwork)
        host.model.perform(.askForFolders)
        await expect("别的几步都做完了") { self.isListening(host.port) && host.model.pictureTrial == .succeeded && host.model.isLocalNetworkAllowed == true && host.model.folderAccess == .asked }
        XCTAssertEqual(host.model.pairing, .closed)
        XCTAssertFalse(isListening(pairingPort))
        host.model.perform(.openPairing)
        await expect("开始等") { if case .waiting = host.model.pairing { true } else { false } }
        XCTAssertEqual(host.model.problems, [.accessibilityDenied])
        XCTAssertTrue(isListening(pairingPort))
        host.model.perform(.closePairing)
        await expect("关上") { !self.isListening(pairingPort) }
    }

    /// 停过的，不能因为走了一遍设置就自己打开。
    func testSetupDoesNotUndoStopping() async throws {
        let folder = try makeFolder()
        HostSettings(isAccepting: false).save(to: folder.appending(path: "settings.json"))
        let host = try await start(in: folder)
        host.model.perform(.askForLocalNetwork)
        await expect("问过了") { host.model.isLocalNetworkAllowed == true }
        await pause(200)
        XCTAssertFalse(isListening(host.port))
        XCTAssertFalse(host.model.isAccepting)
    }

    func testLocalNetworkIsAProblemUntilItIsAllowed() async throws {
        let me = try DeviceIdentity.temporary(), calls = SystemCalls()
        calls.isLocalNetworkAllowed = false
        let host = try await start(in: makeFolder(trusting: [me]), calls: calls)
        await expect("说出来") { host.model.problems == [.localNetworkDenied] }
        calls.isLocalNetworkAllowed = true
        await expect("给了以后自己消失") { host.model.problems.isEmpty }
        let asks = calls.localNetworkAsks
        await pause(300)
        XCTAssertEqual(calls.localNetworkAsks, asks, "给了就不再反复问")
    }

    func testAskingForTheFoldersOnce() async throws {
        let host = try await start(in: makeFolder())
        host.model.perform(.askForFolders)
        await expect("问完了") { host.model.folderAccess == .asked }
        XCTAssertTrue(host.model.checks.contains { $0.detail == "打不开「文稿」。" })
    }

    /// 在系统设置里改完回到窗口，看到的不能还是旧的。以前要等应用重启才变。
    func testComingBackFromSettingsLooksAgain() async throws {
        let me = try DeviceIdentity.temporary(), host = try await start(in: makeFolder(trusting: [me]))
        await expect("本地网络给过了") { host.model.isLocalNetworkAllowed == true }
        host.model.perform(.askForFolders)
        await expect("说出来") { host.model.checks.contains { $0.detail == "打不开「文稿」。" } }

        host.calls.folders = HostCheck(title: "文件夹授权", status: .good, detail: "都打得开。")
        host.calls.isLocalNetworkAllowed = false
        host.model.perform(.refreshChecks)
        await expect("打开了的不再说") { !host.model.worthDoing.contains { $0.title == "文件夹授权" } && host.model.checks.contains { $0.detail == "都打得开。" } }
        await expect("被关掉的要说") { host.model.problems == [.localNetworkDenied] }
        XCTAssertEqual(host.model.folderAccess, .asked, "第一次设置不能因此退回去一步")

        host.calls.isLocalNetworkAllowed = nil
        host.model.perform(.refreshChecks)
        await pause(200)
        XCTAssertEqual(host.model.isLocalNetworkAllowed, false, "没问出来，不等于变了")
    }

    /// 回到窗口时顺便再查一遍，查的是问过的。没问过的要等人点，不能突然弹窗。
    func testComingBackAsksNothingNew() async throws {
        let host = try await start(in: makeFolder())
        host.model.perform(.refreshChecks)
        await pause(200)
        XCTAssertEqual(host.calls.localNetworkAsks, 0)
        XCTAssertFalse(host.model.checks.contains { $0.title == "文件夹授权" })
    }

    // MARK: 录屏授权

    /// 授权给了以后，第一次真的取画面时系统还要再问一次。趁人还在就引出来，留到第一次连接时就没人点了。
    func testAPictureIsTakenAsSoonAsRecordingIsAllowed() async throws {
        let calls = SystemCalls(), machine = FakeHostMachine()
        machine.arrange { $0.missingPermissions = [.screenRecordingDenied] }
        calls.pictures = [false, true]
        let host = try await start(in: makeFolder(), calls: calls, machine: machine)
        await pause(200)
        XCTAssertEqual(calls.picturesTaken, 0)
        machine.arrange { $0.missingPermissions = [] }
        await expect("授权一给就取一帧") { host.model.pictureTrial == .failed }
        await pause(200)
        XCTAssertEqual(calls.picturesTaken, 1, "没取到就等人点，不自己反复弹")
        host.model.perform(.takePicture)
        await expect("取到了才算") { host.model.pictureTrial == .succeeded }
        XCTAssertNotNil(settings(of: host).recordingApproval)
    }

    /// 系统要「退出并重新打开」才让新授权生效。重开以后还欠着的那一帧不能忘；平常的重启不要去取。
    func testTheFirstPictureIsStillOwedAfterReopening() async throws {
        let me = try DeviceIdentity.temporary(), folder = try makeFolder(trusting: [me]), denied = FakeHostMachine()
        denied.arrange { $0.missingPermissions = [.screenRecordingDenied] }
        let first = try await start(in: folder, machine: denied)
        XCTAssertEqual(first.model.problems, [.screenRecordingDenied])
        await first.runtime.shutDown()

        let second = try await start(in: folder, identity: first.identity)
        await expect("补上") { second.model.pictureTrial == .succeeded }
        XCTAssertEqual(second.calls.picturesTaken, 1)
        await second.runtime.shutDown()

        let third = try await start(in: folder, identity: first.identity)
        await pause(200)
        XCTAssertEqual(third.calls.picturesTaken, 0)
        XCTAssertEqual(third.model.pictureTrial, .succeeded)
    }

    /// 授权隔一阵就要重新确认，系统不会提前说。人在外面时到了期，就没人点「允许」了。
    func testRecordingApprovalIsRenewedBeforeItRunsOut() async throws {
        let me = try DeviceIdentity.temporary(), folder = try makeFolder(trusting: [me]), url = folder.appending(path: "settings.json")
        func daysAgo(_ days: Double) -> Date { .now - days * 86_400 }
        func renewal(_ host: Host) -> HostCheck? { host.model.checks.first { $0.title.contains("录屏授权") } }
        HostSettings(recordingApproval: RecordingApproval(confirmedAt: daysAgo(10))).save(to: url)
        let early = try await start(in: folder)
        XCTAssertNil(renewal(early))
        await early.runtime.shutDown()

        HostSettings(recordingApproval: RecordingApproval(confirmedAt: daysAgo(25))).save(to: url)
        let soon = try await start(in: folder, identity: early.identity)
        XCTAssertEqual(renewal(soon)?.title, "出门前打开一次，把录屏授权续上")
        XCTAssertEqual(renewal(soon)?.buttons.map(\.action), [.takePicture])
        soon.model.perform(.takePicture)
        await expect("试过了，但还没到日子") { renewal(soon)?.buttons.isEmpty == true }
        await soon.runtime.shutDown()

        HostSettings(recordingApproval: RecordingApproval(confirmedAt: daysAgo(31))).save(to: url)
        let due = try await start(in: folder, identity: early.identity)
        XCTAssertEqual(renewal(due)?.status, .needsAttention)
        due.model.perform(.takePicture)
        await expect("续上了") { renewal(due) == nil }
        XCTAssertEqual(settings(of: due).recordingApproval?.isRenewed, true)
    }

    /// 明知取不到画面，最上面那句以前仍是「可以连接」。点了「再试一次」，连那条问题都先消失一分钟，看着像修好了。
    func testAMissingPictureIsPartOfTheVerdictUntilItComes() async throws {
        let me = try DeviceIdentity.temporary(), folder = try makeFolder(trusting: [me]), calls = SystemCalls()
        HostSettings(recordingApproval: RecordingApproval(confirmedAt: .now - 25 * 86_400)).save(to: folder.appending(path: "settings.json"))
        calls.pictures = [false]
        let host = try await start(in: folder, calls: calls)
        func problem() -> HostCheck? { host.model.checks.first { $0.title == "授权给了，还是取不到画面" } }
        func headline() -> String { PeaceDeskHostKit.HostStanding(host.model).title }
        await expect("名单") { host.model.devices.count == 1 }
        XCTAssertEqual(headline(), "可以连接")
        let displays = host.machine.now.displays
        host.model.perform(.takePicture)
        await expect("没取到") { host.model.pictureTrial == .failed && problem() != nil }
        XCTAssertEqual(headline(), "现在能连，但看不到画面")

        host.machine.setDisplays([])
        await expect("没接显示器的本来就录不到，连上以后会补一块") { headline() == "可以连接" }
        XCTAssertEqual(host.model.issues.map(\.title), ["授权给了，还是取不到画面"], "最上面那句不说它，首页照样要列着")
        host.machine.setDisplays(displays)
        await expect("接上了照旧") { headline() == "现在能连，但看不到画面" }

        calls.picturesHang = true
        host.model.perform(.takePicture)
        await pause(300)
        XCTAssertEqual(host.model.pictureTrial, .trying)
        XCTAssertEqual(headline(), "现在能连，但看不到画面", "还没取到就不能改口")
        calls.picturesHang = false
        await expect("取到了才算好") { host.model.pictureTrial == .succeeded && problem() == nil }
        XCTAssertEqual(headline(), "可以连接")
    }

    /// 正在被控制时取不了画面。以前按钮照样摆着，点了没有任何反应。
    func testNoButtonThatDoesNothingWhileControlled() async throws {
        let me = try DeviceIdentity.temporary(), folder = try makeFolder(trusting: [me])
        HostSettings(recordingApproval: RecordingApproval(confirmedAt: .now - 25 * 86_400)).save(to: folder.appending(path: "settings.json"))
        let host = try await start(in: folder)
        func renewal() -> HostCheck? { host.model.checks.first { $0.title == "出门前打开一次，把录屏授权续上" } }
        XCTAssertEqual(renewal()?.buttons.map(\.action), [.takePicture])
        let channel = try await connect(me, to: host)
        await expect("按钮收起来") { host.model.controller != nil && renewal()?.buttons == [] }
        XCTAssertTrue(renewal()?.detail.contains("断开以后再试") ?? false)
        host.model.perform(.disconnectController)
        await expect("断开后回来") { renewal()?.buttons.count == 1 }
        withExtendedLifetime(channel) {}
    }

    /// 实测里真的取到了画面，首页不能还说取不到；实测里没取到，首页也不能说没事。
    func testTheRehearsalSettlesWhetherThereIsAPicture() async throws {
        let me = try DeviceIdentity.temporary(), calls = SystemCalls()
        final class Screen { var status = HostCheck.Status.good }
        let screen = Screen()
        calls.probe = [HostProbeStep(title: "录屏") { [HostCheck(title: HostProbe.pictureTitle, status: screen.status, detail: "。")] }]
        calls.pictures = [false]
        let host = try await start(in: makeFolder(trusting: [me]), calls: calls)
        func problem() -> HostCheck? { host.model.checks.first { $0.title == "授权给了，还是取不到画面" } }
        host.model.perform(.takePicture)
        await expect("没取到") { host.model.pictureTrial == .failed }
        host.model.perform(.runProbe)
        await expect("取到了") { host.model.pictureTrial == .succeeded && problem() == nil }
        screen.status = .needsAttention
        host.model.perform(.runProbe)
        await expect("又没取到") { host.model.pictureTrial == .failed && problem() != nil }
    }

    /// 坐在这台 Mac 前的人点了系统的「停止共享」。授权其实还在，不能叫人去打开，更不能把哪天给的忘掉：到期提醒会跟着晚二十多天。
    func testStoppingTheSharingIsNotLosingThePermission() async throws {
        // 系统问「要不要继续允许」时点了不允许，授权也还在，系统却说录不了。
        for state in [CaptureState.stoppedByPerson, .failed(.screenRecordingDenied)] {
            let me = try DeviceIdentity.temporary(), folder = try makeFolder(trusting: [me]), given = Date(timeIntervalSinceReferenceDate: (Date.now.timeIntervalSinceReferenceDate - 20 * 86_400).rounded())
            HostSettings(recordingApproval: RecordingApproval(confirmedAt: given)).save(to: folder.appending(path: "settings.json"))
            let host = try await start(in: folder), channel = try await connect(me, to: host)
            await expect("在取画面") { host.model.controller != nil && host.machine.now.captureTarget != nil }
            host.machine.report(state)
            await expect("说取不到画面") { host.model.problems == [.captureFailed] }
            XCTAssertEqual(settings(of: host).recordingApproval?.confirmedAt, given)
            channel.close()
            host.model.perform(.disconnectController)
            await expect("断开") { host.model.controller == nil && host.model.problems.isEmpty }
            await expect("自己再试一次，看是不是真的还能用") { host.calls.picturesTaken == 1 && host.model.pictureTrial == .succeeded }
            XCTAssertEqual(settings(of: host).recordingApproval?.confirmedAt, given)
        }
    }

    /// 1.1 没有记下是哪天给的授权，只知道不会晚于第一次配对。
    func testUpgradingCountsFromTheFirstPairing() async throws {
        let me = try DeviceIdentity.temporary(), folder = try makeFolder(), peers = try PeerStore(url: HostRuntime.peers(in: folder))
        try peers.add(PairedPeer(id: me.id, name: "随身的 Mac", certificate: me.certificate, pairedAt: .now - 25 * 86_400))
        let host = try await start(in: folder)
        XCTAssertFalse(host.model.isFirstSetup)
        XCTAssertTrue(host.model.checks.contains { $0.title == "出门前打开一次，把录屏授权续上" })

        await expect("名单") { host.model.devices.count == 1 }
        host.model.perform(.removeDevice(me.id))
        await expect("取消配对") { host.model.devices.isEmpty }
        await host.runtime.shutDown()
        let again = try await start(in: folder, identity: host.identity)
        XCTAssertFalse(again.model.isFirstSetup, "1.1 里配对过也算，名单删空了不再从头引导")
    }

    // MARK: 检查

    /// 钥匙还没用过就劝人关掉密码，等于让他把自己关在外面。
    func testPasswordLoginIsOnlyRaisedOnceAKeyWorks() async throws {
        let me = try DeviceIdentity.temporary(), calls = SystemCalls()
        calls.facts.remoteLogin = .acceptsPassword
        let host = try await start(in: makeFolder(trusting: [me]), calls: calls)
        func isRaised() -> Bool { host.model.checks.contains { $0.title == "「远程登录」还能用密码进来" } }
        await expect("查完了") { host.model.checks.contains { $0.title == "远程登录" } }
        XCTAssertFalse(isRaised())
        host.machine.arrange { $0.terminalKeys[me.id] = "ssh-ed25519 AAAA" }
        await expect("能用钥匙登录以后才提") { isRaised() }
    }

    /// 拔掉电源、合上盖子，系统都不会来说。
    func testUnpluggingShowsUpByItself() async throws {
        let host = try await start(in: makeFolder(trusting: [.temporary()]))
        XCTAssertEqual(host.model.checks.compactMap(\.caveat), [])
        host.calls.surroundings.power = .init(isOnAC: false, batteryPercent: 40)
        await expect("说出来") { host.model.checks.compactMap(\.caveat) == ["电池用完就断"] }
    }

    /// 录屏授权过期时系统不会通知，只有「上次送出画面」不再往前走。
    func testTheReportTellsPermissionsAndTheLastPicture() async throws {
        let me = try DeviceIdentity.temporary(), host = try await start(in: makeFolder(trusting: [me]))
        await expect("授权都查过") { host.runtime.reportText().contains("[正常] 「本地网络」授权：给了。") }
        XCTAssertTrue(host.runtime.reportText().contains("上次送出画面：还没有过。"))

        let channel = try await watch(host, as: me)
        await expect("送出过画面") { host.runtime.reportText().contains("[正常] 上次送出画面") }
        withExtendedLifetime(channel) {}
        XCTAssertNotNil(settings(of: host).lastPictureAt)
        host.model.perform(.exportReport)
        XCTAssertTrue(host.calls.exports.first?.contains("上次送出画面") ?? false)
    }

    func testRemovingADeviceSaysWhenItsTerminalStaysOpen() async throws {
        let me = try DeviceIdentity.temporary(), host = try await start(in: makeFolder(trusting: [me]))
        host.machine.arrange { ($0.terminalKeys[me.id], $0.canRevokeTerminals) = ("ssh-ed25519 AAAA", false) }
        await expect("名单") { host.model.devices.count == 1 }
        host.model.perform(.removeDevice(me.id))
        await expect("说明原因") { host.calls.failures.count == 1 && host.model.devices.isEmpty }
        XCTAssertTrue(host.calls.failures[0].contains("authorized_keys，删掉带「peacedesk:\(me.id)」的那一行"), host.calls.failures[0])
        XCTAssertFalse(host.calls.failures[0].contains("没能取消配对"))
        await assertUnreachable(me, host)
    }

    // MARK: 出门前实测

    func testTheRehearsalRunsInOrderAndTheExportIsWhatWasShown() async throws {
        let calls = SystemCalls()
        var order: [String] = []
        calls.probe = ["甲", "乙"].map { name in HostProbeStep(title: name) { order.append(name); return [HostCheck(title: name, status: .good, detail: "\(name)没问题。")] } }
        let host = try await start(in: makeFolder(), calls: calls)
        for _ in 0..<2 { host.model.perform(.runProbe) }
        await expect("做完") { if case .finished = host.model.probe { true } else { false } }
        XCTAssertEqual(order, ["甲", "乙"], "连点两下也只做一遍")
        XCTAssertEqual(host.model.probe.results.map(\.title), ["甲", "乙"])
        host.model.perform(.exportReport)
        XCTAssertEqual(host.calls.exports.first?.split(separator: "\n").suffix(2).map(String.init), ["[正常] 甲：甲没问题。", "[正常] 乙：乙没问题。"])
        func lines(_ text: String?) -> ArraySlice<Substring>? { text?.split(separator: "\n").dropFirst() }
        XCTAssertEqual(lines(host.calls.exports.first), lines(host.runtime.reportText()), "给人过目的和存下来的是同一份")
        host.model.perform(.runProbe)
        await expect("再做一遍") { order.count == 4 }
    }

    /// 实测会锁屏、会模拟按键。远端的人连进来了就不能再继续，也不能开始。
    func testAConnectingControllerStopsTheRehearsal() async throws {
        let me = try DeviceIdentity.temporary(), calls = SystemCalls()
        var hasReachedTheLock = false
        calls.probe = [HostProbeStep(title: "看看") { [HostCheck(title: "看看", status: .good, detail: "好。")] },
                       HostProbeStep(title: "慢慢来") {
                           try? await Task.sleep(for: .seconds(30))
                           return [HostCheck(title: "慢慢来", status: .needsAttention, detail: "被打断的结果不能算。")]
                       },
                       HostProbeStep(title: "锁屏") { hasReachedTheLock = true; return [] }]
        let host = try await start(in: makeFolder(trusting: [me]), calls: calls)
        host.model.perform(.runProbe)
        await expect("第二步") { if case .running("慢慢来", _) = host.model.probe { true } else { false } }
        _ = try await connect(me, to: host)
        await expect("停下") { if case .finished = host.model.probe { true } else { false } }
        XCTAssertEqual(host.model.probe.results.map(\.title), ["看看", "没有做完"])
        XCTAssertFalse(hasReachedTheLock)
        host.model.perform(.runProbe)
        await pause(100)
        guard case .finished = host.model.probe else { return XCTFail("有人在控制时不能开始") }
    }

    /// 实测正在建虚拟屏，有人连上来也要了一块。这时再说「过一会儿撤掉」，撤掉的就是他正用着的。人自己停下来的，才由这边撤。
    func testStoppingTheRehearsalNeverTakesAwayTheDisplayInUse() async throws {
        let me = try DeviceIdentity.temporary()
        for isConnecting in [true, false] {
            let calls = SystemCalls(), machine = FakeHostMachine()
            machine.arrange { $0.makingVirtualDisplayTakes = .milliseconds(400) }
            calls.probe = HostProbe(services: machine.services()).steps.filter { $0.title == "换成另一块屏幕的大小" }
            XCTAssertEqual(calls.probe.count, 1)
            let host = try await start(in: makeFolder(trusting: [me]), calls: calls, machine: machine)
            host.model.perform(.runProbe)
            await expect("正在建") { machine.now.virtualDisplaysAsked.count == 1 }
            let shape = VirtualDisplayShape(width: 800, height: 500, scale: 1)
            if isConnecting { _ = try await connect(me, to: host, request: StreamRequest(virtualDisplay: shape)) } else { host.model.perform(.cancelProbe) }
            await expect("停下") { if case .finished = host.model.probe { true } else { false } }
            if isConnecting { await expect("他要的那块") { machine.now.virtualDisplay?.shape == shape } }
            XCTAssertEqual(machine.now.virtualDisplayRemovalsPlanned, isConnecting ? 0 : 1)
        }
    }

    /// 锁屏以后看不看得到，只有实测才知道，要一直记着，直到人选好锁还是不锁。
    func testABlankLockScreenIsRememberedUntilItIsDecided() async throws {
        let me = try DeviceIdentity.temporary()
        for choice in [HostAction.keepLocking, .setLocksWhenDisconnected(false)] {
            let calls = SystemCalls(), folder = try makeFolder(trusting: [me])
            calls.probe = [HostProbeStep(title: "锁屏") { [.blankWhenLocked(title: HostProbe.lockedPictureTitle, "看不到。")] }]
            let first = try await start(in: folder, calls: calls)
            func asks(_ host: Host) -> Bool { host.model.checks.contains { $0.buttons.map(\.action) == [.keepLocking, .setLocksWhenDisconnected(false)] } }
            XCTAssertNil(first.model.isBlankWhenLocked, "还没试过")
            first.model.perform(.runProbe)
            await expect("记下来") { first.model.isBlankWhenLocked == true && asks(first) }
            await first.runtime.shutDown()

            let second = try await start(in: folder, identity: first.identity, calls: calls)
            XCTAssertTrue(second.model.isBlankWhenLocked == true && asks(second), "重启以后还记得")
            XCTAssertTrue(second.model.locksWhenDisconnected, "没有替人决定")
            second.model.perform(.runProbe)
            await expect("又测了一遍") { second.model.probe.results.first?.buttons.count == 2 }
            second.model.perform(choice)
            XCTAssertFalse(asks(second), "选过就不再问")
            XCTAssertEqual(second.model.probe.results.first?.buttons, [])
            XCTAssertEqual(second.model.locksWhenDisconnected, choice == .keepLocking)
            await second.runtime.shutDown()
        }
    }

    func testAnUnclearRehearsalDoesNotOverwriteWhatIsKnown() async throws {
        let me = try DeviceIdentity.temporary(), calls = SystemCalls(), folder = try makeFolder(trusting: [me])
        HostSettings(isBlankWhenLocked: true).save(to: folder.appending(path: "settings.json"))
        calls.probe = [HostProbeStep(title: "锁屏") { [HostCheck(title: HostProbe.wokenPictureTitle, status: .unknown, detail: "没有试成。")] }]
        let host = try await start(in: folder, calls: calls)
        host.model.perform(.runProbe)
        await expect("测完了") { if case .finished = host.model.probe { true } else { false } }
        XCTAssertEqual(host.model.isBlankWhenLocked, true)
    }

    // MARK: 平时连过来，顺手看锁屏以后有没有画面

    private static let quick = HostSession.Patience(untilLockIsCertain: 100_000, untilBlank: 400_000, checkInterval: .milliseconds(50))

    /// 连上去看着，等 `isDone` 了再断开。
    private func visit(_ host: Host, as me: DeviceIdentity, _ what: String, until isDone: () -> Bool) async throws {
        let channel = try await watch(host, as: me)
        await expect("在取画面") { host.machine.now.captureTarget != nil }
        if host.machine.now.isDisplayAsleep { host.machine.report(.recovering) }
        await expect(what, isDone)
        host.model.perform(.disconnectController)
        await expect("断开") { host.model.controller == nil && host.model.problems.isEmpty }
        withExtendedLifetime(channel) {}
    }

    /// 一次没有画面，可能正好是采集出了毛病，不能就说锁了屏看不到。连着两次才算，中间重新打开过也接着数。
    func testItTakesTwoVisitsInARowToCallTheLockScreenBlank() async throws {
        let me = try DeviceIdentity.temporary(), folder = try makeFolder(trusting: [me]), machine = FakeHostMachine.locked(isBlank: true)
        let first = try await start(in: folder, machine: machine, patience: Self.quick)
        try await visit(first, as: me, "记下这一次") { self.settings(of: first).lastBlankSessionAt != nil }
        XCTAssertNil(first.model.isBlankWhenLocked, "一次不下结论")
        XCTAssertEqual(first.model.issues, [])
        await first.runtime.shutDown()

        let second = try await start(in: folder, identity: first.identity, machine: machine, patience: Self.quick)
        XCTAssertNil(second.model.isBlankWhenLocked)
        try await visit(second, as: me, "又是这样") { second.model.isBlankWhenLocked == true }
        XCTAssertEqual(second.model.issues.map(\.title), ["锁屏后，从外面看不到画面"])
        XCTAssertEqual(second.model.issues.first?.buttons.map(\.action), [.keepLocking, .setLocksWhenDisconnected(false)])

        // 选了「继续锁屏」，以后每次连过来照样没有画面，不能一遍遍再问。
        second.model.perform(.keepLocking)
        let end = Date.now.addingTimeInterval(1)
        try await visit(second, as: me, "又看了一秒") { Date.now > end }
        XCTAssertEqual(second.model.issues, [])
        XCTAssertEqual(second.model.isBlankWhenLocked, true)
    }

    func testOneLookAtTheLockScreenSettlesIt() async throws {
        let me = try DeviceIdentity.temporary(), machine = FakeHostMachine.locked(isBlank: true), host = try await start(in: makeFolder(trusting: [me]), machine: machine, patience: Self.quick)
        try await visit(host, as: me, "没有画面") { self.settings(of: host).lastBlankSessionAt != nil }
        machine.arrange { $0.isDisplayAsleep = false }
        try await visit(host, as: me, "看得到") { host.model.isBlankWhenLocked == false }
        XCTAssertNil(settings(of: host).lastBlankSessionAt)
        machine.arrange { $0.isDisplayAsleep = true }
        try await visit(host, as: me, "又没有画面") { self.settings(of: host).lastBlankSessionAt != nil }
        XCTAssertEqual(host.model.isBlankWhenLocked, false, "中间看到过，就要重新数")
    }

    /// 实测的时候没看到，后来真的连过来看到了，就照后来的。
    func testSeeingItOverrulesAnEarlierRehearsal() async throws {
        let me = try DeviceIdentity.temporary(), folder = try makeFolder(trusting: [me])
        HostSettings(isBlankWhenLocked: true).save(to: folder.appending(path: "settings.json"))
        let host = try await start(in: folder, machine: .locked(isBlank: false), patience: Self.quick)
        XCTAssertEqual(host.model.issues.map(\.title), ["锁屏后，从外面看不到画面"])
        try await visit(host, as: me, "看得到") { host.model.isBlankWhenLocked == false }
        XCTAssertEqual(host.model.issues, [])
    }

    func testARehearsalStartsTheCountOver() async throws {
        let me = try DeviceIdentity.temporary(), folder = try makeFolder(trusting: [me]), calls = SystemCalls()
        HostSettings(lastBlankSessionAt: .now).save(to: folder.appending(path: "settings.json"))
        calls.probe = [HostProbeStep(title: "锁屏") { [HostCheck(title: HostProbe.lockedPictureTitle, status: .good, detail: "有画面。")] }]
        let host = try await start(in: folder, calls: calls)
        host.model.perform(.runProbe)
        await expect("看得到") { host.model.isBlankWhenLocked == false }
        XCTAssertNil(settings(of: host).lastBlankSessionAt)
    }

    /// 录屏授权到了期，系统的弹窗在等人点，这时也没有画面，和锁屏没有关系。
    func testAPictureMissingAfterTheApprovalRanOutDoesNotCount() async throws {
        let me = try DeviceIdentity.temporary(), folder = try makeFolder(trusting: [me])
        HostSettings(recordingApproval: RecordingApproval(confirmedAt: .now - 31 * 86_400)).save(to: folder.appending(path: "settings.json"))
        let host = try await start(in: folder, machine: .locked(isBlank: true), patience: Self.quick), end = Date.now.addingTimeInterval(1)
        try await visit(host, as: me, "看了一秒") { Date.now > end }
        XCTAssertNil(settings(of: host).lastBlankSessionAt)
        XCTAssertNil(host.model.isBlankWhenLocked)
    }

    func testAPairedDeviceShowsUpInTheList() async throws {
        let host = try await start(in: makeFolder()), me = try DeviceIdentity.temporary()
        let opened = await host.runtime.pairing.open()
        let port = try XCTUnwrap(opened)
        guard case .waiting = host.model.pairing else { return XCTFail("\(host.model.pairing)") }
        let attempt = try await PairingAttempt.start(to: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!), identity: me, name: "随身的 Mac")
        await expect("两边同一个数字") { host.model.pairing == .comparing(code: attempt.code.digits, deviceName: "随身的 Mac") }
        host.model.perform(.answerPairing(matches: true))
        let isAgreed = try await attempt.confirm(true)
        XCTAssertTrue(isAgreed)
        await expect("进了名单") { host.model.devices.first?.name == "随身的 Mac" && host.model.pairing == .paired(deviceName: "随身的 Mac") }
        XCTAssertFalse(host.model.isFirstSetup, "配对成功，第一次设置才算完")
        host.model.perform(.removeDevice(me.id))
        await expect("取消配对") { host.model.devices.isEmpty }
        await host.runtime.shutDown()
        let again = try await start(in: host.folder, identity: host.identity)
        XCTAssertFalse(again.model.isFirstSetup, "名单删空了，也不再从头引导")
    }

    // MARK: 卸载

    /// 装好、用过一阵的一台。主目录、应用、废纸篓和登录钥匙都在临时文件夹里，launchctl 只记一笔。
    private final class Disk: Sendable {
        /// 真的去改（临时的）authorized_keys，只有「结束它开着的终端」是假的。
        struct Terminals: TerminalGranting {
            let keys: AuthorizedKeys, machine: FakeHostMachine
            func access(for device: DeviceID) async -> TerminalAccess { await machine.services().terminal.access(for: device) }
            func isAuthorized(_ device: DeviceID) async -> Bool { (try? keys.authorizedKey(for: device)) != nil }
            func authorize(_ publicKey: String, for device: DeviceID) async throws { try keys.authorize(publicKey, for: device) }
            func revoke(_ device: DeviceID) async throws {
                try keys.revoke(device)
                guard machine.now.canRevokeTerminals else { throw LinkError.timedOut }
            }
        }

        /// 用户自己的钥匙，格式五花八门。
        static let others = Data("# peacedesk: 自己记的\nssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIB home\r\n\nssh-rsa AAAAB3NzaC1yc2E \n".utf8) + [0xC4, 0xE3, 0x0A]

        let machine = FakeHostMachine()
        /// 走到的每一步，后面跟着那时还没收走、还占着的。
        private let steps = Mutex<[String]>([]), refusesTrash = Mutex(false)
        private let root = FileManager.default.temporaryDirectory.appending(path: "peacedesk-uninstall-\(UUID().uuidString)")
        private var home: URL { root.appending(path: "home") }
        private var app: URL { root.appending(path: "PeaceDeskHost.app") }
        var folder: URL { HostData.records.url(in: home) }
        var keysFile: URL { home.appending(path: ".ssh/authorized_keys") }
        var keys: AuthorizedKeys { AuthorizedKeys(url: keysFile) }
        var taken: [String] { steps.withLock { $0 } }
        var hasRecords: Bool { FileManager.default.fileExists(atPath: folder.path) }
        var isTrashRefusing: Bool {
            get { refusesTrash.withLock { $0 } }
            set { refusesTrash.withLock { $0 = newValue } }
        }

        /// - Parameter forgotten: 名单里早就没有了，钥匙当时没收回来的。
        init(paired: [DeviceIdentity], forgotten: [DeviceIdentity] = []) throws {
            let peers = try PeerStore(url: HostRuntime.peers(in: folder))
            for (index, controller) in paired.enumerated() { try peers.add(PairedPeer(id: controller.id, name: "主控 \(index + 1)", certificate: controller.certificate)) }
            for url in [app.appending(path: "Contents/MacOS/PeaceDeskHost"), HostData.preferences.url(in: home), HostData.caches.url(in: home).appending(path: "合同.pdf"), keysFile] {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Self.others.write(to: url)
            }
            for controller in paired + forgotten { try keys.authorize(Self.publicKeyLine(), for: controller.id) }
        }

        private static func publicKeyLine() -> String {
            func field(_ data: Data) -> Data { Data([0, 0, 0, UInt8(data.count)]) + data }
            let blob = field(Data("ecdsa-sha2-nistp256".utf8)) + field(Data("nistp256".utf8)) + field(P256.Signing.PrivateKey().publicKey.x963Representation)
            return "ecdsa-sha2-nistp256 \(blob.base64EncodedString())"
        }

        func remove() { try? FileManager.default.removeItem(at: root) }

        /// 开关「~/.ssh 能不能改」。
        func setKeysWritable(_ isWritable: Bool) { chmod(keysFile.deletingLastPathComponent().path, isWritable ? 0o700 : 0o500) }

        private func note(_ step: String) {
            let now = machine.now, left = HostData.allCases.filter { FileManager.default.fileExists(atPath: $0.url(in: home).path) }.map(\.rawValue)
            let held = [("不让睡", now.isSystemKeptAwake), ("不让灭屏", now.isDisplayKeptAwake), ("静音", now.isMuted), ("虚拟屏", now.virtualDisplay != nil), ("录屏", now.captureTarget != nil)].filter(\.1).map(\.0)
            steps.withLock { $0.append(([step] + left + held).joined(separator: " ")) }
        }

        var uninstaller: HostUninstaller {
            HostUninstaller(home: home, app: app, refusesPasswords: { false }, devicesWithKeys: { [keys] in try keys.devices() }, forgetPreferences: {},
                            trash: { [self] in
                                guard !isTrashRefusing else { throw CocoaError(.fileWriteNoPermission) }
                                note("应用进废纸篓")
                                try FileManager.default.removeItem(at: $0)
                            },
                            removeLaunchAgent: { [self] in note("撤掉自启") })
        }
    }

    private func start(on disk: Disk, calls: SystemCalls = SystemCalls()) async throws -> Host {
        calls.uninstaller = disk.uninstaller
        stops.append { disk.remove() }
        return try await start(in: disk.folder, calls: calls, machine: disk.machine, terminal: Disk.Terminals(keys: disk.keys, machine: disk.machine))
    }

    private func agreeToUninstall(_ host: Host) async {
        host.model.perform(.uninstall)
        await expect("问一句") { host.calls.answers.count == 1 }
        XCTAssertEqual(host.calls.asked.last?.title, "卸载 PeaceDeskHost？")
        guard !host.calls.answers.isEmpty else { return }
        host.calls.answer(true)
    }

    /// 停下来说了哪一句。
    private func unfinished(_ host: Host) async throws -> Confirmation {
        await expect("停下来说") { host.calls.answers.count == 1 && host.calls.asked.last?.title == "没有卸完" }
        return try XCTUnwrap(host.calls.asked.last)
    }

    /// 一次收拾干净：断开，收回每一把钥匙，放开占着的，删掉自己的东西，最后才结束自己。
    func testUninstallingLeavesNothingBehind() async throws {
        let me = try DeviceIdentity.temporary(), disk = try Disk(paired: [me, .temporary()], forgotten: [.temporary()]), host = try await start(on: disk), machine = disk.machine
        let channel = try await connect(me, to: host, request: StreamRequest(virtualDisplay: VirtualDisplayShape(width: 800, height: 500, scale: 1)))
        await expect("都占着") {
            let now = machine.now
            return host.model.controller != nil && now.virtualDisplay != nil && now.captureTarget != nil && now.isMuted && now.isDisplayKeptAwake && now.isSystemKeptAwake
        }
        for _ in 0..<2 { host.model.perform(.uninstall) }
        await expect("问一句") { host.calls.answers.count == 1 }
        XCTAssertEqual(host.calls.asked, [.uninstalling(interrupting: host.model.controller, on: host.model.systemVersion, refusesPasswords: false)], "连点两下只问一次")
        XCTAssertEqual(try disk.keys.devices().count, 3)
        guard !host.calls.answers.isEmpty else { return }
        host.calls.answer(true)
        await expect("走完") { host.calls.quits == 1 }
        XCTAssertEqual(disk.taken, ["应用进废纸篓", "撤掉自启"], "轮到它们的时候，前面的都收走了")
        XCTAssertEqual(try Data(contentsOf: disk.keysFile), Disk.others, "别人的钥匙一个字节都不变")
        var last: HostMessage?
        while let message = try? await channel.receive(json: HostMessage.self) { last = message }
        XCTAssertEqual(last, .goodbye(.stoppedAtHost), "那台不会自己一直重连")
        await assertUnreachable(me, host)

        // 退出还要一小会儿。这时谁都不能再把删掉的写回来，也不能再做别的。
        for action in [HostAction.setLocksWhenDisconnected(false), .resumeAccepting, .openPairing, .refreshChecks, .uninstall, .quit] { host.model.perform(action) }
        await pause(300)
        XCTAssertFalse(disk.hasRecords)
        XCTAssertEqual([host.calls.quits, host.calls.asked.count, host.calls.failures.count], [1, 1, 0])
    }

    func testSayingNoToUninstallingChangesNothing() async throws {
        let me = try DeviceIdentity.temporary(), disk = try Disk(paired: [me]), host = try await start(on: disk), channel = try await connect(me, to: host)
        await expect("有人在控制") { host.model.controller != nil }
        let files = [disk.keysFile, HostRuntime.peers(in: disk.folder)], before = try files.map { try Data(contentsOf: $0) }
        for _ in 0..<2 {
            host.model.perform(.uninstall)
            await expect("问一句") { host.calls.answers.count == 1 }
            guard !host.calls.answers.isEmpty else { return }
            host.calls.answer(false)
            await pause(200)
            XCTAssertNotNil(host.model.controller)
            XCTAssertTrue(host.model.isAccepting)
            XCTAssertEqual(try files.map { try Data(contentsOf: $0) }, before)
            XCTAssertEqual(disk.taken, [])
            XCTAssertEqual(host.calls.quits, 0)
        }
        withExtendedLifetime(channel) {}
    }

    /// 那台 Mac 开的终端断了线也还在跑，卸载会把它们一起结束。同意之前要让人知道。
    func testUninstallingAsksAboutTerminalsLeftRunning() async throws {
        let me = try DeviceIdentity.temporary(), disk = try Disk(paired: [me]), calls = SystemCalls()
        calls.terminals = [RunningTerminal(device: me.id, number: 1, session: .screen(name: "4321.peacedesk-\(me.id)-1."))]
        let host = try await start(on: disk, calls: calls)
        await expect("查到了") { host.model.terminals.count == 1 }
        await agreeToUninstall(host)
        XCTAssertTrue(calls.asked[0].message.contains("打开的终端还开着，卸载会结束它们"), calls.asked[0].message)
        await expect("走完") { calls.quits == 1 }
    }

    /// 人在外面点错了，桌面不能敞着。没锁上要先说：应用一删，就再没有谁会提醒他。
    func testUninstallingFromAwayLocksTheScreenFirst() async throws {
        for canLock in [true, false] {
            let me = try DeviceIdentity.temporary(), disk = try Disk(paired: [me]), machine = disk.machine
            machine.arrange { $0.canLock = canLock }
            let host = try await start(on: disk), controller = try await HostServerTests.Controller(dial(me, to: host), request: StreamRequest(), version: SessionProtocol.version, isAutomatic: nil)
            stops.insert({ controller.leave() }, at: 0)
            await expect("画面") { controller.pictures > 0 }
            controller.input?.send(.button(0, isDown: true, clickCount: 1, at: PointerPosition(sequence: 1, x: 0.5, y: 0.5), flags: []))
            await expect("点的是他") { !machine.now.events.isEmpty }
            await agreeToUninstall(host)
            if !canLock {
                let notice = try await unfinished(host)
                XCTAssertTrue(notice.message.contains("没有锁上屏幕") && notice.message.contains("⌃⌘Q"), notice.message)
                XCTAssertNil(host.model.controller)
                XCTAssertEqual(try PeerStore(url: HostRuntime.peers(in: disk.folder)).all.count, 1, "先停在这里，后面的都没有动")
                XCTAssertEqual(disk.taken, [])
                host.calls.answer(false)
            }
            await expect("走完") { host.calls.quits == 1 }
            XCTAssertEqual(machine.now.locks, canLock ? 1 : 0)
            XCTAssertEqual(host.calls.asked.count, canLock ? 1 : 2, "还来点「再试一次」的，就坐在这台 Mac 前面，不再拦他")
            XCTAssertFalse(disk.hasRecords)
        }
    }

    /// 钥匙收不回来，配对过的 Mac 就还能登录这台的终端。这时把应用删掉，再没有谁会说。
    func testAKeyThatCannotBeTakenBackStopsTheUninstall() async throws {
        let me = try DeviceIdentity.temporary(), disk = try Disk(paired: [me]), host = try await start(on: disk)
        defer { disk.setKeysWritable(true) }
        disk.setKeysWritable(false)
        await agreeToUninstall(host)
        let notice = try await unfinished(host)
        for text in ["现在还能登录这台的终端", "~/.ssh/authorized_keys", "已经做完：停止接受连接、取消所有配对。\n还剩：收回登录终端的钥匙、"] { XCTAssertTrue(notice.message.contains(text), "「\(text)」：\(notice.message)") }
        XCTAssertEqual([notice.refusal, notice.action], ["再试一次", "先不卸了"])
        XCTAssertEqual(disk.taken, [])
        XCTAssertTrue(disk.hasRecords)
        XCTAssertEqual(try disk.keys.devices(), [me.id])

        host.calls.answer(true)
        await expect("先不卸了，应用照样能用") {
            host.model.perform(.resumeAccepting)
            return host.model.isAccepting && self.isListening(host.port)
        }
        // 名单已经空了，那一把还在，再点一次要找得到它。
        await agreeToUninstall(host)
        _ = try await unfinished(host)
        disk.setKeysWritable(true)
        host.calls.answer(false)
        await expect("走完") { host.calls.quits == 1 }
        XCTAssertEqual(disk.taken, ["应用进废纸篓", "撤掉自启"])
        XCTAssertEqual(try Data(contentsOf: disk.keysFile), Disk.others)
    }

    /// 钥匙收回来了，早先开着的终端却没能结束，那边的人还在用。
    func testATerminalThatIsStillOpenStopsTheUninstall() async throws {
        let disk = try Disk(paired: [.temporary(), .temporary()]), host = try await start(on: disk)
        disk.machine.arrange { $0.canRevokeTerminals = false }
        await agreeToUninstall(host)
        for _ in 0..<2 {
            let notice = try await unfinished(host)
            XCTAssertTrue(notice.message.contains("没能都结束") && notice.message.contains("重启这台 Mac"), notice.message)
            XCTAssertEqual(try Data(contentsOf: disk.keysFile), Disk.others, "一台没成，别的也要收")
            XCTAssertTrue(disk.hasRecords)
            host.calls.answer(false)
        }
        _ = try await unfinished(host)
        disk.machine.arrange { $0.canRevokeTerminals = true }
        host.calls.answer(false)
        await expect("走完") { host.calls.quits == 1 }
        XCTAssertEqual(disk.taken, ["应用进废纸篓", "撤掉自启"])
    }

    /// 设置和记录都删了才停下的，应用已经不能用了：要么再试一次，要么退出，不能看着还好好的。
    func testStoppingHalfwayThroughDeletingLeavesNoLivingApp() async throws {
        for triesAgain in [true, false] {
            let disk = try Disk(paired: [.temporary()]), host = try await start(on: disk)
            var isPutAway = false
            host.runtime.onWoundDown = { isPutAway = true }
            disk.isTrashRefusing = true
            await agreeToUninstall(host)
            let notice = try await unfinished(host)
            for text in ["没能把应用放进废纸篓", "自己把 PeaceDeskHost 拖进废纸篓", "删掉设置和记录。\n还剩：把应用放进废纸篓、关掉「登录时自动打开」。"] { XCTAssertTrue(notice.message.contains(text), "「\(text)」：\(notice.message)") }
            XCTAssertEqual([notice.refusal, notice.action], ["再试一次", "退出"])
            XCTAssertTrue(isPutAway, "窗口和菜单栏图标都收起来")
            await pause(300)
            XCTAssertFalse(disk.hasRecords, "停着等人的时候也不能写回来")
            XCTAssertEqual(host.calls.quits, 0)
            disk.isTrashRefusing = false
            host.calls.answer(!triesAgain)
            await expect("走完") { host.calls.quits == 1 }
            XCTAssertEqual(disk.taken, triesAgain ? ["应用进废纸篓", "撤掉自启"] : [])
        }
    }

    /// 刚从系统设置回来，它正要替人装上自启。这时卸载，不能前脚删掉，后脚又装上。
    func testNothingSetsItToOpenAgain() async throws {
        let disk = try Disk(paired: [.temporary()]), host = try await start(on: disk), calls = host.calls
        (calls.launchAgent, calls.launchAgentHangs) = (.notLoaded, true)
        host.model.perform(.refreshChecks)
        await agreeToUninstall(host)
        await expect("走完") { calls.quits == 1 }
        calls.launchAgentHangs = false
        await pause(200)
        XCTAssertEqual(calls.startsAtLogin, [])
    }

    // MARK: 从 SSH 里取消配对

    private struct Terminal: TerminalGranting {
        let machine: FakeHostMachine
        func access(for device: DeviceID) async -> TerminalAccess { await machine.services().terminal.access(for: device) }
        func isAuthorized(_ device: DeviceID) async -> Bool { await machine.services().terminal.isAuthorized(device) }
        func authorize(_ publicKey: String, for device: DeviceID) async throws { try await machine.services().terminal.authorize(publicKey, for: device) }
        func revoke(_ device: DeviceID) async throws { try await machine.services().terminal.revoke(device) }
    }

    func testRemovingADeviceFromTheCommandLine() async throws {
        let first = try DeviceIdentity.temporary(), second = try DeviceIdentity.temporary(), folder = try makeFolder(trusting: [first, second]), machine = FakeHostMachine()
        machine.arrange { $0.terminalKeys[first.id] = "ssh-ed25519 AAAA" }
        var restarts = 0
        func run(_ arguments: String...) async -> (output: String, exitCode: Int32)? {
            await HostCommandLine.run(["PeaceDeskHost"] + arguments, folder: folder, terminal: Terminal(machine: machine), restart: {
                restarts += 1
                // 正在跑的那一份还不知道取消了配对，退出之前可能又给它授权了一次。
                machine.arrange { $0.terminalKeys[first.id] = "ssh-ed25519 AAAA" }
            })
        }
        let ordinary = await run("--agent")
        XCTAssertNil(ordinary, "平常的启动参数不归它管")
        let usage = await run("--remove-device")
        XCTAssertEqual(usage?.exitCode, 2)
        XCTAssertTrue(usage?.output.contains("主控 2") ?? false, "没写名字时列出有哪些")
        let unknown = await run("--remove-device", "别的")
        XCTAssertEqual(unknown?.exitCode, 1)
        XCTAssertEqual(restarts, 0)
        let removed = await run("--remove-device", "主控 1")
        XCTAssertEqual(removed?.exitCode, 0)
        XCTAssertEqual(restarts, 1)
        XCTAssertNil(machine.now.terminalKeys[first.id])
        XCTAssertEqual(try PeerStore(url: HostRuntime.peers(in: folder)).all.map(\.id), [second.id])
        // 配对取消了但终端还能登录，这种一定要说出来。
        machine.arrange { $0.canRevokeTerminals = false }
        let byNumber = await run("--remove-device", second.id.description)
        XCTAssertEqual(byNumber?.exitCode, 1)
        XCTAssertTrue(byNumber?.output.contains("authorized_keys 里带「peacedesk:\(second.id)」的那一行") ?? false, byNumber?.output ?? "")
        XCTAssertEqual(restarts, 2)
        XCTAssertTrue(try PeerStore(url: HostRuntime.peers(in: folder)).all.isEmpty)
    }

    func testTwoDevicesWithTheSameNameNeedTheirNumber() async throws {
        let folder = try makeFolder(), peers = try PeerStore(url: HostRuntime.peers(in: folder))
        for _ in 0..<2 {
            let device = try DeviceIdentity.temporary()
            try peers.add(PairedPeer(id: device.id, name: "同名", certificate: device.certificate))
        }
        let result = await HostCommandLine.run(["PeaceDeskHost", "--remove-device", "同名"], folder: folder, terminal: Terminal(machine: FakeHostMachine()), restart: {})
        XCTAssertEqual(result?.exitCode, 2)
        XCTAssertEqual(try PeerStore(url: HostRuntime.peers(in: folder)).all.count, 2)
    }

    // MARK: 工具

    private func settings(of host: Host) -> HostSettings { .load(from: host.folder.appending(path: "settings.json")) }

    private func isListening(_ port: UInt16) -> Bool {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(descriptor) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 }
        }
    }

    private func expectReachable(_ controller: DeviceIdentity, _ host: Host) async {
        for _ in 0..<20 {
            if (try? await connect(controller, to: host)) != nil { return }
            await pause(100)
        }
        XCTFail("一直连不上")
    }

    private func assertUnreachable(_ controller: DeviceIdentity, _ host: Host) async {
        do {
            _ = try await connect(controller, to: host)
            XCTFail("不应该连得上")
        } catch {}
    }
}

private extension HostFacts {
    static let good = HostFacts(idleSleepMinutesOnAC: 0, isFileVaultOn: true, isAutoLoginOn: false, isLockCallAvailable: true, remoteLogin: .keysOnly, isScreenSharingListening: true,
                                publicIPv6: [], system: "macOS 26.7", freeDiskBytes: 200_000_000_000)
}

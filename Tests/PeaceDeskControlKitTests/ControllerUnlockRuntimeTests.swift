import AppKit
import PeaceDeskCore
@testable import PeaceDeskLink
import PeaceDeskListener
import LocalAuthentication
import Synchronization
import XCTest
@testable import PeaceDeskControlKit

/// 从点「连接」到那台 Mac 解开：连接、指纹和存着的密码接在一起。那台 Mac 在 127.0.0.1 上照剧本回话。
@MainActor final class ControllerUnlockRuntimeTests: XCTestCase {
    private var stops: [() async -> Void] = []

    override func setUp() async throws { Offscreen.prepare() }

    override func tearDown() async throws {
        for stop in stops.reversed() { await stop() }
        stops = []
    }

    private struct Rig {
        let runtime: ControllerRuntime, host: LockedHost, passwords: SavedPasswords, owner: StandInOwner
        /// 为连接弹过几次指纹。
        let prompts: Prompts
        @MainActor var session: RemoteSessionModel? { runtime.model.sessions[host.peer.id] }
        var record: SavedPasswords.Record { passwords.record(of: host.peer.id) }
    }

    private final class Prompts: Sendable {
        let count = Atomic(0)
        var total: Int { count.load(ordering: .relaxed) }
    }

    /// 已经配对好、存着密码的一台。
    private func start() async throws -> Rig {
        let me = try DeviceIdentity.temporary(), host = try await LockedHost(trusting: me), local = StandInDevices(), owner = StandInOwner(), prompts = Prompts()
        let passwords = SavedPasswords(folder: local.folder, system: owner.system), book = try HostBook(url: nil)
        try book.add(host.peer, address: "127.0.0.1")
        try passwords.save(.init(userName: "demo", password: await passwords.seal(XCTUnwrap(HostPassword("open sesame")), of: "demo", on: host.peer.id), wasAsked: true), of: host.peer.id)
        let system = ControllerRuntime.System(computerName: "随身的 Mac", unlockIdentity: {
            prompts.count.add(1, ordering: .relaxed)
            passwords.ownerConfirmed(OwnerConfirmation(context: LAContext()))
            return me
        }, isAccessibilityGranted: { false }, requestAccessibility: {}, open: { _ in }, copy: { _ in }, showFailure: { XCTFail($0) }, show: { _ in }, showDevices: {}, capturesSystemShortcuts: false,
        saveCapturesSystemShortcuts: { _ in }, passwords: passwords)
        let runtime = ControllerRuntime(book: book, system: system, terminals: RemoteTerminals(folder: local.folder, sshPath: TerminalStandIn.path, makeKey: { _ in .temporary() }), devices: local.devices,
                                        sessionPort: host.port, pairingPort: 1, patience: .init(betweenAttempts: .milliseconds(100), checkInterval: .milliseconds(20)))
        stops.append {
            await runtime.shutDown()
            host.stop()
            local.remove()
        }
        return Rig(runtime: runtime, host: host, passwords: passwords, owner: owner, prompts: prompts)
    }

    func testOneClickAndOneFingerprintReachTheDesktop() async throws {
        let rig = try await start(), id = rig.host.peer.id
        rig.runtime.model.perform(.connect(id))
        await expect("解开了", within: 10) { rig.session?.screen == .unlocked && rig.host.typed == ["open sesame"] }
        XCTAssertEqual(rig.prompts.total, 1)
        XCTAssertEqual(rig.owner.timesAsked, 0, "一共只按一次")
        await expect("记下它管用") { rig.record.isProven }

        // 又锁上了，网络断了一下，自己连回来：不解锁，也不弹指纹。
        rig.host.lock()
        await expect("锁上了") { rig.session?.screen == .locked }
        rig.host.isSilent = true
        await expect("断了") { if case .reconnecting = rig.session?.phase { true } else { false } }
        rig.host.isSilent = false
        await expect("自己连回来") { rig.session?.phase == .connected }
        await pause(300)
        XCTAssertEqual(rig.host.typed.count, 1)
        XCTAssertEqual(rig.owner.timesAsked, 0)

        // 人点了按钮才弹。
        await expect("按钮在") { rig.session?.phase == .connected && rig.session?.unlock.hasPassword == true && rig.session?.unlock.stage == .idle }
        rig.session?.unlock.perform(.unlock)
        await expect("又解开了") { rig.session?.screen == .unlocked }
        XCTAssertEqual(rig.owner.timesAsked, 1)
    }

    /// 不对的密码只打一遍，然后就停用。
    func testAWrongPasswordIsTypedOnce() async throws {
        let rig = try await start(), id = rig.host.peer.id
        rig.host.changePassword("something else")
        rig.runtime.model.perform(.connect(id))
        await expect("知道不对了", within: 10) { rig.session?.unlock.stage == .failed(.neverWorked) }
        rig.session?.unlock.perform(.unlock)
        await pause(200)
        XCTAssertEqual(rig.host.typed, ["open sesame"])
        XCTAssertTrue(rig.record.wasRejected)
        XCTAssertEqual(rig.owner.timesAsked, 0)
    }

    /// 取消配对，密码跟着删。
    func testRemovingAMacRemovesItsPassword() async throws {
        let rig = try await start(), id = rig.host.peer.id
        XCTAssertNotNil(rig.record.password)
        rig.runtime.model.perform(.connect(id))
        await expect("连上", within: 10) { rig.session?.phase == .connected }
        rig.runtime.model.perform(.removeHost(id))
        XCTAssertEqual(rig.record, .init())
        XCTAssertNil(rig.session)
        await pause(200)
        XCTAssertEqual(rig.record, .init(), "窗口关掉以后，没做完的事也不能再写回来")
    }
}

/// 一台锁着的、会替人解锁的被控机。只说锁屏这点事。
private final class LockedHost: Sendable {
    private struct State {
        var isLocked = true, password = "open sesame", typed: [String] = []
        var channels: [SecureChannel] = [], links: [RealtimeLink] = [], isSilent = false
    }
    private final class Script: Sendable { let state = Mutex(State()) }

    let peer: PairedPeer, port: UInt16
    private let script = Script(), listener: SecureListener, ticking: any DispatchSourceTimer

    init(trusting controller: DeviceIdentity) async throws {
        let identity = try DeviceIdentity.temporary(), peers = try PeerStore(url: nil)
        try peers.add(PairedPeer(id: controller.id, name: "主控", certificate: controller.certificate))
        peer = PairedPeer(id: identity.id, name: "书房的 Mac mini", certificate: identity.certificate)
        listener = try SecureListener.session(port: freePort(), loopbackOnly: true, identity: identity.issueConnectionIdentity(validFor: 3_600), peers: peers)
        port = try await listener.start(onChannel: { [script] channel in _ = Task { try await Self.talk(on: channel, script) } }, onFailure: { _ in })
        ticking = DispatchSource.makeTimerSource(flags: .strict, queue: DispatchQueue(label: "peacedesk.test.locked-host"))
        ticking.schedule(deadline: .now(), repeating: .milliseconds(20), leeway: .nanoseconds(0))
        ticking.setEventHandler { @Sendable [script] in
            let links = script.state.withLock { $0.isSilent ? [] : $0.links }
            for link in links { link.send(.ping(sentAt: LinkClock.now(), latestFrame: FrameID(0), epoch: 0)) }
        }
        ticking.activate()
    }

    private static func talk(on channel: SecureChannel, _ script: Script) async throws {
        defer { channel.close() }
        guard try await channel.receive(json: ChannelOpening.self)?.purpose == .session, try await channel.receive(json: ControllerMessage.self) != nil else { return }
        // 和真的一样，每次会话新开一个实时通道，换一把新钥匙。
        let secret = RealtimeLink.makeSecret(), link = try RealtimeLink.host(on: XCTUnwrap(SocketAddress(host: "127.0.0.1", port: 0)), secret: secret)
        defer { link.close() }
        link.start { _ in }
        try await channel.send(json: HostMessage.welcome(HostWelcome(name: "书房的 Mac mini", system: "", realtimePort: link.localPort, realtimeSecret: secret, features: [], abilities: [.unlock])))
        try await channel.send(json: HostMessage.terminal(TerminalAccess(userName: "demo", hostKeys: [], isRemoteLoginOn: true, isKeyAuthorized: false)))
        let isLocked = script.state.withLock { state in
            state.channels.append(channel)
            state.links.append(link)
            return state.isLocked
        }
        try await channel.send(json: HostMessage.screen(isLocked ? .locked : .unlocked))
        while let message = try await channel.receive(json: ControllerMessage.self) {
            guard case .unlock(let password) = message else { continue }
            let isRight = script.state.withLock { state in
                state.typed.append(String(decoding: password, as: UTF8.self))
                if state.typed.last == state.password { state.isLocked = false }
                return !state.isLocked
            }
            if isRight { try await channel.send(json: HostMessage.screen(.unlocked)) }
            try await channel.send(json: HostMessage.unlock(isRight ? .unlocked : .rejected))
        }
    }

    /// 替人打过的密码。
    var typed: [String] { script.state.withLock { $0.typed } }
    /// 实时通道不说话，像断了网。
    var isSilent: Bool {
        get { script.state.withLock { $0.isSilent } }
        set { script.state.withLock { $0.isSilent = newValue } }
    }

    func changePassword(_ password: String) { script.state.withLock { $0.password = password } }

    func lock() {
        let channels = script.state.withLock { state in
            state.isLocked = true
            return state.channels
        }
        for channel in channels { Task { try? await channel.send(json: HostMessage.screen(.locked)) } }
    }

    func stop() {
        ticking.cancel()
        listener.stop()
        for channel in script.state.withLock({ $0.channels }) { channel.close() }
    }
}

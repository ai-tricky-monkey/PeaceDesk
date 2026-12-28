@testable import PeaceDeskControlKit
import PeaceDeskCore
@testable import PeaceDeskHostKit
@testable import PeaceDeskLink
import PeaceDeskTestKit
import Foundation
import Network
import Synchronization
import XCTest

/// 只监听 127.0.0.1 的被控端，系统能力都是替身。
final class LoopbackHost: Sendable {
    let server: HostServer, machine: FakeHostMachine, port: UInt16, peer: PairedPeer, folder: URL
    private let identity: DeviceIdentity, peers: PeerStore, statuses: Statuses

    private final class Statuses: Sendable { let latest = Mutex(HostServer.Status()) }

    /// 等待时间都缩短，测试才跑得快。
    private static func impatient(_ machine: FakeHostMachine) -> HostSession.Patience {
        HostSession.Patience(untilKeysReleased: 250_000, untilLost: 500_000, untilEnded: 2_500_000, untilVirtualDisplay: 200_000, untilLocked: 700_000,
                             untilEncoderStuck: 1_000_000, untilPasswordChecked: 800_000, untilLockIsCertain: 100_000, untilBlank: 400_000, untilStuck: .seconds(2),
                             checkInterval: .milliseconds(50), now: { LinkClock.now() + machine.now.sleptFor })
    }

    /// - Parameter keepsKeysHeld: 断线后不自己抬起按住的键。真机上它查得比主控端慢，断流刚过门槛就恢复时就是这样。
    static func start(trusting controllers: [DeviceIdentity], machine: FakeHostMachine = FakeHostMachine(), unfinished: Bool = false,
                      keepsKeysHeld: Bool = false) async throws -> LoopbackHost {
        let peers = try PeerStore(url: nil)
        for (index, controller) in controllers.enumerated() { try peers.add(PairedPeer(id: controller.id, name: "主控 \(index + 1)", certificate: controller.certificate)) }
        var patience = impatient(machine)
        if keepsKeysHeld { patience.untilKeysReleased = .max }
        return try await LoopbackHost(identity: .temporary(), peers: peers, machine: machine, port: freePort(), patience: patience, unfinished: unfinished)
    }

    private init(identity: DeviceIdentity, peers: PeerStore, machine: FakeHostMachine, port wanted: UInt16, patience: HostSession.Patience? = nil,
                 unfinished: Bool) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "peacedesk-host-\(UUID().uuidString)"), statuses = Statuses()
        let marker = SessionMarker(url: folder.appending(path: "session"))
        if unfinished { try marker.sessionStarted() }
        var options = HostServer.Options()
        options.port = wanted
        options.isLoopbackOnly = true
        server = HostServer(identity: identity, peers: peers, services: machine.services(), marker: marker, log: HostLog(url: folder.appending(path: "log")),
                            options: options, patience: patience ?? Self.impatient(machine), onStatus: { status in statuses.latest.withLock { $0 = status } })
        (self.identity, self.peers, self.machine, self.folder, self.statuses) = (identity, peers, machine, folder, statuses)
        peer = PairedPeer(id: identity.id, name: "被控", certificate: identity.certificate)
        await server.recoverFromUnfinishedSession()
        let started = await server.startAccepting()
        port = try XCTUnwrap(started)
    }

    /// 同一台机器重启后的样子：身份、名单和端口都不变。
    func restarted() async throws -> LoopbackHost { try await LoopbackHost(identity: identity, peers: peers, machine: machine, port: port, unfinished: false) }

    /// 和它共用身份和名单的配对窗口。
    @MainActor func pairingDesk() throws -> HostPairingDesk { try HostPairingDesk(identity: identity, peers: peers, name: "书房的 Mac", port: freePort(), isLoopbackOnly: true, onChange: { _ in }) }

    var status: HostServer.Status { statuses.latest.withLock { $0 } }
    var log: String { (try? String(contentsOf: folder.appending(path: "log"), encoding: .utf8)) ?? "" }
    var endpoint: NWEndpoint { .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!) }

    func stop() async {
        await server.shutDown()
        try? FileManager.default.removeItem(at: folder)
    }
}

/// 主控端到被控端的路，可以整个断掉，也可以只断一种。
final class TestNetwork: Sendable {
    private struct State {
        var isDown = false, blocksRealtime = false
        var channels: [SecureChannel] = [], realtime: [WeakNetwork] = []
        var attempts = 0, holdsDials = false, dialTimeout = Duration.milliseconds(50), dialError: LinkError?
        var needsOwner = false, askingTakes = Duration.zero, ownerDeclines = false, prompts = 0
        var unreachableReason: UnreachableReason? = .silent, inspections = 0
    }
    private let state = Mutex(State())
    private let host: LoopbackHost, identity: ConnectionIdentity

    init(to host: LoopbackHost, as controller: DeviceIdentity) throws {
        self.host = host
        identity = try controller.issueConnectionIdentity(validFor: 3_600)
    }

    var path: RemoteSession.Path {
        RemoteSession.Path(connect: { [self] _ in
            state.withLock { $0.attempts += 1 }
            while holdsDials { try await Task.sleep(for: .milliseconds(10)) }
            if let error = dialError { throw error }
            guard !state.withLock({ $0.isDown }) else {
                try await Task.sleep(for: state.withLock { $0.dialTimeout })
                throw LinkError.timedOut
            }
            let channel = try await SecureChannel.connect(to: host.endpoint, as: identity, host: host.peer)
            state.withLock { $0.channels.append(channel) }
            return channel
        }, realtime: { [self] address in
            let isDown = state.withLock { $0.isDown || $0.blocksRealtime }
            guard let network = try? WeakNetwork(to: address.port, conditions: .init(isDown: isDown)) else { return nil }
            state.withLock { $0.realtime.append(network) }
            return SocketAddress(host: "127.0.0.1", port: network.port)
        }, needsOwner: { [self] in
            try? await Task.sleep(for: askingTakes)
            return needsOwner
        }, confirmOwner: { [self] in
            try state.withLock {
                $0.prompts += 1
                guard !$0.ownerDeclines else { throw LinkError.ownerDeclined }
                $0.needsOwner = false
            }
        }, inspect: { [self] in
            state.withLock {
                $0.inspections += 1
                return $0.unreachableReason
            }
        })
    }

    var attempts: Int { state.withLock { $0.attempts } }
    /// 弹了几次指纹框，查了几次为什么连不上。
    var prompts: Int { state.withLock { $0.prompts } }
    var inspections: Int { state.withLock { $0.inspections } }

    /// 连接用的证书过期了。人确认过一次就好。
    var needsOwner: Bool {
        get { state.withLock { $0.needsOwner } }
        set { state.withLock { $0.needsOwner = newValue } }
    }

    /// 问一声要不要按指纹，多久才有回答。
    var askingTakes: Duration {
        get { state.withLock { $0.askingTakes } }
        set { state.withLock { $0.askingTakes = newValue } }
    }

    /// 弹出指纹框时，人点取消。
    var ownerDeclines: Bool {
        get { state.withLock { $0.ownerDeclines } }
        set { state.withLock { $0.ownerDeclines = newValue } }
    }

    /// 敲那台 Mac 的端口看出来的。nil 是有回音了。
    var unreachableReason: UnreachableReason? {
        get { state.withLock { $0.unreachableReason } }
        set { state.withLock { $0.unreachableReason = newValue } }
    }

    /// 断网期间拨出去的，过多久才报连不上。真的网络上要等好几秒，这期间网络恢复了它也不知道。
    var dialTimeout: Duration {
        get { state.withLock { $0.dialTimeout } }
        set { state.withLock { $0.dialTimeout = newValue } }
    }

    /// 往后的拨号都停在这里，像弹着指纹框等人按。
    var holdsDials: Bool {
        get { state.withLock { $0.holdsDials } }
        set { state.withLock { $0.holdsDials = newValue } }
    }

    /// 往后每次拨号都报这个错。
    var dialError: LinkError? {
        get { state.withLock { $0.dialError } }
        set { state.withLock { $0.dialError = newValue } }
    }

    var isDown: Bool {
        get { state.withLock { $0.isDown } }
        set {
            for network in state.withLock({ state in state.isDown = newValue; return state.realtime }) { network.conditions.isDown = newValue }
        }
    }

    func blockRealtime() { state.withLock { $0.blocksRealtime = true } }

    /// 现在这些实时通道往后都慢这么多，新开的不受影响。
    func slowRealtime(roundTrip milliseconds: Double) { for network in state.withLock({ $0.realtime }) { network.conditions.roundTrip = milliseconds } }

    /// 实时通道先恢复，控制通道还拨不通。
    func restoreRealtime() {
        for network in state.withLock({ $0.blocksRealtime = false; return $0.realtime }) { network.conditions.isDown = false }
    }

    /// 只断控制通道，像 NAT 忘了这条 TCP 连接。
    func cutControlChannels() { for channel in state.withLock({ $0.channels }) { channel.close() } }

    /// 换了网络：旧的连接全作废，新拨的能通。
    func moveToAnotherNetwork() {
        cutControlChannels()
        state.withLock { $0.isDown = false }
    }

    func stop() { for network in state.withLock({ $0.realtime }) { network.stop() } }
}

/// 等到了马上往下走，所以给足时间也不会变慢。机器正忙时，本机的一条新连接偶尔要好几秒才通。
func expect(_ what: String, within seconds: Double = 20, isolation: isolated (any Actor)? = #isolation, file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) async {
    let deadline = Date(timeIntervalSinceNow: seconds)
    while !condition() {
        guard Date() < deadline else { return XCTFail("没等到：\(what)", file: file, line: line) }
        try? await Task.sleep(for: .milliseconds(5))
    }
}

func pause(_ milliseconds: Int) async { try? await Task.sleep(for: .milliseconds(milliseconds)) }

/// 避开系统随手分配的那一段（49152 起）：测试中途会放开端口再占回来，不能被同时在跑的别的测试拿走。
/// 那一段隔一阵还有十几秒，新开的监听谁都连不上，一律报 EADDRINUSE。
func freePort() throws -> UInt16 {
    for _ in 0..<50 {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0), port = UInt16.random(in: 20_000..<45_000)
        defer { close(descriptor) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        let isFree = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 }
        }
        if isFree { return port }
    }
    throw LinkError.socket("找空闲端口", EADDRINUSE)
}

/// 只顾着说，不听对方说什么。按钟表算，不按次数：没人用电脑时，系统会把十毫秒的等待拖到近百毫秒。
func keepTalking(for milliseconds: Int, _ say: () async throws -> Void) async rethrows {
    let end = ContinuousClock.now + .milliseconds(milliseconds)
    while ContinuousClock.now < end {
        try await say()
        await pause(10)
    }
}

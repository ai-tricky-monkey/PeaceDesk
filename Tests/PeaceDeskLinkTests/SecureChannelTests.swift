import PeaceDeskCore
import LocalAuthentication
import Network
import Synchronization
import XCTest
@testable import PeaceDeskLink
@testable import PeaceDeskListener

/// 全部只走 127.0.0.1。
final class SecureChannelTests: XCTestCase {
    private struct Host {
        let identity: DeviceIdentity
        let peers: PeerStore
        let listener: SecureListener
        let endpoint: NWEndpoint
        let accepted: Inbox<SecureChannel>
        func asPeer(_ name: String = "host") -> PairedPeer { PairedPeer(id: identity.id, name: name, certificate: identity.certificate) }
    }

    private func startHost(trusting controllers: [DeviceIdentity]) async throws -> Host {
        let identity = try DeviceIdentity.temporary(), peers = try PeerStore(url: nil), accepted = Inbox<SecureChannel>()
        for controller in controllers { try peers.add(PairedPeer(id: controller.id, name: "controller", certificate: controller.certificate)) }
        let listener = try SecureListener.session(port: freePort(), loopbackOnly: true, identity: identity.issueConnectionIdentity(validFor: 3_600), peers: peers)
        let port = try await listener.start(onChannel: { accepted.put($0) })
        addTeardownBlock { listener.stop() }
        return Host(identity: identity, peers: peers, listener: listener, endpoint: .loopback(port), accepted: accepted)
    }

    /// 不守规矩的对端，收下连接以后做什么由 `onConnection` 决定。
    private func listen(using parameters: NWParameters, _ onConnection: @escaping @Sendable (NWConnection) -> Void) async throws -> NWEndpoint {
        parameters.requiredLocalEndpoint = try .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: freePort())!)
        let listener = try NWListener(using: parameters), (ports, port) = AsyncStream<UInt16>.makeStream()
        listener.newConnectionHandler = onConnection
        listener.stateUpdateHandler = { [weak listener] in if case .ready = $0 { port.yield(listener?.port?.rawValue ?? 0) } }
        listener.start(queue: .global())
        addTeardownBlock { listener.cancel() }
        return .loopback(await ports.first { _ in true } ?? 0)
    }

    func testPairedDevicesExchangeFramesOfEverySize() async throws {
        let controller = try DeviceIdentity.temporary(), host = try await startHost(trusting: [controller])
        let client = try await SecureChannel.connect(to: host.endpoint, as: controller.issueConnectionIdentity(validFor: 3_600), host: host.asPeer())
        let server = try await host.accepted.next()
        XCTAssertEqual(host.peers.peer(on: server)?.id, controller.id, "被控端要认得出是哪台设备")
        XCTAssertEqual(server.remoteAddress, "127.0.0.1")
        let frames: [ChannelFrame] = [.message(Data()), .message(Data("你好".utf8)), .bytes(Data([1])), .bytes(Data(repeating: 9, count: ChannelFrame.maxBytes)), .message(Data(repeating: 1, count: 300_000))]
        let sending = Task { for frame in frames { try await client.send(frame) } }
        for frame in frames {
            let received = try await server.receive()
            XCTAssertEqual(received, frame)
        }
        try await sending.value
        client.close()
        let end = try? await server.receive()
        XCTAssertNil(end ?? nil)
    }

    /// A4：陌生设备在握手阶段就被拒，应用收不到任何东西；主控端也要明确知道自己被拒，而不是以为连上了。
    func testUnpairedControllerNeverReachesTheApplication() async throws {
        let controller = try DeviceIdentity.temporary(), stranger = try DeviceIdentity.temporary()
        let host = try await startHost(trusting: [controller])
        await assertUnpaired { try await SecureChannel.connect(to: host.endpoint, as: stranger.issueConnectionIdentity(validFor: 3_600), host: host.asPeer()) }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(host.accepted.count, 0)
    }

    /// A4：冒充的被控端。主控端不能把任何内容发给它。
    func testControllerRefusesAnImpostorHost() async throws {
        let controller = try DeviceIdentity.temporary(), impostor = try await startHost(trusting: [controller])
        let real = try DeviceIdentity.temporary()
        do {
            _ = try await SecureChannel.connect(to: impostor.endpoint, as: controller.issueConnectionIdentity(validFor: 3_600), host: PairedPeer(id: real.id, name: "host", certificate: real.certificate))
            XCTFail("本应被拒绝")
        } catch { XCTAssertEqual(error as? LinkError, .wrongDevice, "要和「对方不认我们」区分开，否则会误以为配对被取消") }
    }

    /// 撤销配对后，下一次连接就必须失败。TLS 会话恢复会绕过证书检查，所以必须关掉。
    func testRevokedControllerCannotReconnect() async throws {
        let controller = try DeviceIdentity.temporary(), host = try await startHost(trusting: [controller])
        let identity = try controller.issueConnectionIdentity(validFor: 3_600)
        let first = try await SecureChannel.connect(to: host.endpoint, as: identity, host: host.asPeer())
        _ = try await host.accepted.next()
        first.close()
        try host.peers.remove(controller.id)
        for _ in 0..<20 { await assertUnpaired { try await SecureChannel.connect(to: host.endpoint, as: identity, host: host.asPeer()) } }
        XCTAssertEqual(host.accepted.count, 0)
    }

    /// 握手完成、被控端还没点头时线路断了，不是对方不认我们：说成被拒，人会去重新配对，也不再自动重连。
    func testLosingTheLineBeforeAdmissionIsNotARefusal() async throws {
        let controller = try DeviceIdentity.temporary(), host = try DeviceIdentity.temporary(), identity = try controller.issueConnectionIdentity(validFor: 3_600)
        let parameters = SecureChannel.parameters(identity: try host.issueConnectionIdentity(validFor: 3_600), protocolName: LinkPorts.sessionProtocol) { _ in true }
        let connections = Atomic(0), endpoint = try await listen(using: parameters) { connection in
            let isAbrupt = connections.add(1, ordering: .relaxed).newValue.isMultiple(of: 2)
            connection.stateUpdateHandler = { if case .ready = $0 { isAbrupt ? connection.forceCancel() : connection.cancel() } }
            connection.start(queue: .global())
        }
        for _ in 0..<6 {
            do {
                _ = try await SecureChannel.connect(to: endpoint, as: identity, host: PairedPeer(id: host.id, name: "host", certificate: host.certificate))
                XCTFail("对方没有点头，不能算连上")
            } catch { XCTAssertEqual(error as? LinkError, .closed) }
        }
    }

    /// 握手做到一半就断了，例如被挤掉、对面正在重启，也只是线路断了。说成那里是别的设备，正在续传的文件就不再重连了。
    func testALineCutDuringTheHandshakeIsNotTakenForAnotherDevice() async throws {
        let controller = try DeviceIdentity.temporary(), host = try DeviceIdentity.temporary()
        let endpoint = try await listen(using: .tcp) { connection in
            connection.start(queue: .global())
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { _, _, _, _ in connection.cancel() }
        }
        do {
            _ = try await SecureChannel.connect(to: endpoint, as: controller.issueConnectionIdentity(validFor: 3_600),
                                                host: PairedPeer(id: host.id, name: "host", certificate: host.certificate))
            XCTFail("握手没有做完，不能算连上")
        } catch { XCTAssertEqual(error as? LinkError, .closed) }
    }

    /// 连接证书过期后必须被拒，哪怕签发它的设备仍在名单里；两台 Mac 差几个小时则不受影响。
    func testConnectionCertificateIsOnlyGoodForItsLifetime() async throws {
        let controller = try DeviceIdentity.temporary(), host = try await startHost(trusting: [controller]), day = 86_400.0
        for (start, isAccepted) in [(-8 * day, false), (2 * day, false), (-6.5 * day, true), (0.5 * day, true)] {
            let identity = try controller.issueConnectionIdentity(validFor: 7 * day, from: .now.addingTimeInterval(start))
            let channel = try? await SecureChannel.connect(to: host.endpoint, as: identity, host: host.asPeer())
            XCTAssertEqual(channel != nil, isAccepted, "从 \(start / day) 天开始有效")
            channel?.close()
        }
    }

    /// 有人占着握手不动时，配对过的设备仍要连得上。
    func testStalledHandshakesDoNotKeepThePairedControllerOut() async throws {
        let controller = try DeviceIdentity.temporary(), host = try await startHost(trusting: [controller])
        let squatters = (0..<60).map { _ in NWConnection(to: host.endpoint, using: .tcp) }
        for squatter in squatters { squatter.start(queue: .global()) }
        defer { for squatter in squatters { squatter.cancel() } }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(host.listener.pendingHandshakes, HandshakeQueue<SecureChannel>.limit)
        let channel = try await SecureChannel.connect(to: host.endpoint, as: controller.issueConnectionIdentity(validFor: 3_600), host: host.asPeer(), timeout: .seconds(2))
        channel.close()
    }

    /// 同一个网络里有人不停地换新连接来占位子。原来不看是谁、满了就丢最早的，人在外面时握一次手要 90 毫秒，每秒一百多条就一直连不上。
    func testSomeoneHoggingTheDoorOnlyCrowdsOutHimself() {
        let intruder: [UInt8] = [192, 168, 1, 66], controller: [UInt8] = [100, 64, 0, 2], other: [UInt8] = [192, 168, 1, 67]
        var queue = HandshakeQueue<String>()
        for i in 0..<100 { XCTAssertEqual(queue.add("捣乱 \(i)", from: intruder), i < 32 ? nil : "捣乱 \(i - 32)") }
        // 主控端把几个地址一起拨，剪贴板和文件也各拨一条。
        let mine = (0..<8).map { "主控端 \($0)" }
        for connection in mine { XCTAssertEqual(queue.add(connection, from: controller)?.hasPrefix("捣乱"), true) }
        for i in 100..<1_000 { XCTAssertEqual(queue.add("捣乱 \(i)", from: i % 3 == 0 ? other : intruder)?.hasPrefix("捣乱"), true) }
        XCTAssertEqual(queue.waiting.filter { $0.source == controller }.map { $0.connection }, mine)
        XCTAssertEqual(queue.waiting.count, 32)
        queue.remove { $0.hasPrefix("捣乱") }
        XCTAssertEqual(queue.waiting.map { $0.connection }, mine)
    }

    /// 看看这台在不在的，连上就挂断，不握手。它不是没通过认证，也不能一直占着握手的位子。
    func testSomeoneWhoOnlyChecksThePortIsNotARefusal() async throws {
        let host = try DeviceIdentity.temporary(), stranger = try DeviceIdentity.temporary(), refusals = Mutex(0)
        let listener = try SecureListener.session(port: freePort(), loopbackOnly: true, identity: host.issueConnectionIdentity(validFor: 3_600), peers: PeerStore(url: nil))
        defer { listener.stop() }
        let port = try await listener.start(onChannel: { _ in XCTFail("没握过手") }, onRefusal: { _ in refusals.withLock { $0 += 1 } })
        for attempt in 0..<80 { try checkPort(port, resets: attempt % 2 == 0) }
        for _ in 0..<400 where listener.pendingHandshakes > 0 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(listener.pendingHandshakes, 0)
        XCTAssertEqual(refusals.withLock { $0 }, 0)

        let unpaired = try? await SecureChannel.connect(to: .loopback(port), as: stranger.issueConnectionIdentity(validFor: 3_600),
                                                        host: PairedPeer(id: host.id, name: "host", certificate: host.certificate))
        XCTAssertNil(unpaired)
        for _ in 0..<400 where refusals.withLock({ $0 }) == 0 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(refusals.withLock { $0 }, 1, "没配对的还是要算")
    }

    /// - Parameter resets: 不好好道别，直接复位。
    private func checkPort(_ port: UInt16, resets: Bool) throws {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(descriptor) }
        if resets {
            var abruptly = linger(l_onoff: 1, l_linger: 0)
            setsockopt(descriptor, SOL_SOCKET, SO_LINGER, &abruptly, socklen_t(MemoryLayout<linger>.size))
        }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard result == 0 else { throw LinkError.socket("连接", errno) }
    }

    /// 占着握手的太多时，自己的主控端也可能被挤掉。它要当成线路断了再连一次；说成对方不认，就会停止重连，还让人去白白重新配对。
    func testBeingCrowdedOutOfTheHandshakeIsNotARefusal() async throws {
        let controller = try DeviceIdentity.temporary(), host = try DeviceIdentity.temporary(), isVerifying = Atomic(false), mayFinish = Atomic(false)
        // 停在被控端核对证书的时候：主控端这时已经握完手，在等对方点头，最容易把断开错当成被拒。
        let parameters = SecureChannel.parameters(identity: try host.issueConnectionIdentity(validFor: 3_600), protocolName: LinkPorts.sessionProtocol) { _ in
            isVerifying.store(true, ordering: .relaxed)
            for _ in 0..<1_000 where !mayFinish.load(ordering: .relaxed) { usleep(5_000) }
            return true
        }
        let listener = try SecureListener(port: freePort(), loopbackOnly: true, parameters: parameters, advertiser: nil), crowdedOut = Inbox<String?>()
        defer { listener.stop() }
        let port = try await listener.start(onChannel: { _ in XCTFail("已经被挤掉了") }, onRefusal: { crowdedOut.put($0) })
        let dialing = Task {
            try await SecureChannel.connect(to: .loopback(port), as: controller.issueConnectionIdentity(validFor: 3_600),
                                            host: PairedPeer(id: host.id, name: "host", certificate: host.certificate), timeout: .seconds(2))
        }
        for _ in 0..<400 where !isVerifying.load(ordering: .relaxed) { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(isVerifying.load(ordering: .relaxed))
        let squatters = (0..<HandshakeQueue<SecureChannel>.limit).map { _ in NWConnection(to: .loopback(port), using: .tcp) }
        for squatter in squatters { squatter.start(queue: .global()) }
        defer { for squatter in squatters { squatter.cancel() } }
        _ = try await crowdedOut.next()
        mayFinish.store(true, ordering: .relaxed)
        let result = await dialing.result
        XCTAssertThrowsError(try result.get()) { XCTAssertEqual($0 as? LinkError, .closed) }
    }

    /// 广播要「本地网络」授权，没给时系统会拒绝。它只是让人不用手填地址，不能连累监听：不需要授权的私有网络地址照样要能连。
    func testARefusedAdvertisementLeavesTheDoorOpenAndIsTriedAgain() async throws {
        let controller = try DeviceIdentity.temporary(), host = try DeviceIdentity.temporary(), tries = Inbox<UInt16>(), isAllowed = Atomic(false), isShown = Atomic(false)
        // 替身，测试不往局域网里广播。
        let advertiser = NearbyAdvertiser(retryAfter: .milliseconds(20)) { port, _, _ in
            tries.put(port)
            guard isAllowed.load(ordering: .relaxed) else { return nil }
            isShown.store(true, ordering: .relaxed)
            return { isShown.store(false, ordering: .relaxed) }
        }
        let parameters = SecureChannel.parameters(identity: try host.issueConnectionIdentity(validFor: 3_600), protocolName: LinkPorts.sessionProtocol) { _ in true }
        let listener = try SecureListener(port: freePort(), loopbackOnly: true, parameters: parameters, advertiser: advertiser)
        defer { listener.stop() }
        let port = try await listener.start(onChannel: { _ in }, onFailure: { XCTFail("监听不该停：\($0)") })
        for _ in 0..<3 {
            let tried = try await tries.next()
            XCTAssertEqual(tried, port)
        }
        try await SecureChannel.connect(to: .loopback(port), as: controller.issueConnectionIdentity(validFor: 3_600),
                                        host: PairedPeer(id: host.id, name: "host", certificate: host.certificate)).close()

        isAllowed.store(true, ordering: .relaxed)
        for _ in 0..<200 where !isShown.load(ordering: .relaxed) { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(isShown.load(ordering: .relaxed), "给了授权以后自己补上")
        while tries.count > 0 { _ = try await tries.next() }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(tries.count, 0, "登记上了就不再试")
        listener.stop()
        for _ in 0..<200 where isShown.load(ordering: .relaxed) { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(isShown.load(ordering: .relaxed), "不监听了就不能还挂着")
    }

    /// 系统的广播服务重启、授权被收回时，先前的登记就作废了。不撤干净会和自己重名，不重来就再也找不到这台 Mac。
    func testALostAdvertisementIsWithdrawnAndMadeAgainOnce() async throws {
        let losses = Inbox<@Sendable () -> Void>(), shown = Atomic(0)
        let advertiser = NearbyAdvertiser(retryAfter: .milliseconds(20)) { _, queue, onLoss in
            shown.add(1, ordering: .relaxed)
            losses.put { queue.async(execute: onLoss) }
            return { shown.subtract(1, ordering: .relaxed) }
        }
        advertiser.start(port: 1)
        let lose = try await losses.next()
        lose()
        _ = try await losses.next()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(shown.load(ordering: .relaxed), 1)
        XCTAssertEqual(losses.count, 0)
        advertiser.stop()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(shown.load(ordering: .relaxed), 0)
        XCTAssertEqual(losses.count, 0, "停了就不再登记")
    }

    func testUnreachableAddressFailsQuicklyAndCancelStopsWaiting() async throws {
        let controller = try DeviceIdentity.temporary(), other = try DeviceIdentity.temporary()
        let peer = PairedPeer(id: other.id, name: "x", certificate: other.certificate), identity = try controller.issueConnectionIdentity(validFor: 3_600)
        let start = ContinuousClock.now
        await assertRefused { try await SecureChannel.connect(to: .loopback(1), as: identity, host: peer) }
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(2))
        // 收下连接但从不完成握手的对端
        let silent = try await listen(using: .tcp) { $0.start(queue: .global()) }
        await assertRefused { try await SecureChannel.connect(to: silent, as: identity, host: peer, timeout: .milliseconds(300)) }
        let task = Task { try await SecureChannel.connect(to: silent, as: identity, host: peer, timeout: .seconds(30)) }
        try await Task.sleep(for: .milliseconds(100))
        task.cancel()
        let result = await task.result
        XCTAssertThrowsError(try result.get())
    }

    /// 那台 Mac 开着、只是程序没在运行，系统会马上说没有人在等这个端口。和没有回音是两回事，人要做的也不一样。
    func testAMacWithoutTheProgramRunningIsToldApartFromOneThatDoesNotAnswer() async throws {
        let controller = try DeviceIdentity.temporary(), other = try DeviceIdentity.temporary()
        do {
            _ = try await SecureChannel.connect(to: .loopback(1), as: controller.issueConnectionIdentity(validFor: 3_600), host: PairedPeer(id: other.id, name: "x", certificate: other.certificate))
            XCTFail("没有人在等这个端口")
        } catch { XCTAssertEqual(error as? LinkError, .notListening) }
    }

    /// 按「.local」名字去连，没给「本地网络」授权时，系统只说名字查不了。当成没连上的话，配对会一声不响地等上十分钟。
    func testBeingDeniedTheLocalNetworkIsNotMistakenForSilence() {
        func reason(_ error: NWError, _ unsatisfied: NWPath.UnsatisfiedReason? = nil) -> LinkError { SecureChannel.reason(for: error, unsatisfied: unsatisfied) }
        XCTAssertEqual(reason(.dns(DNSServiceErrorType(kDNSServiceErr_PolicyDenied))), .localNetworkDenied)
        XCTAssertEqual(reason(.posix(.ENETDOWN), .localNetworkDenied), .localNetworkDenied)
        XCTAssertEqual(reason(.dns(DNSServiceErrorType(kDNSServiceErr_NoSuchRecord))), .closed, "没有这个名字，它可能还没开机")
        XCTAssertEqual(reason(.posix(.ECONNREFUSED)), .notListening)
    }

    /// 被控端窗口会把这句话直接给人看。
    func testAPortTakenByAnotherProgramIsSaidInPlainWords() async throws {
        let first = try await startHost(trusting: []), second = try DeviceIdentity.temporary()
        guard case .hostPort(_, let port) = first.endpoint else { return XCTFail() }
        do {
            let listener = try SecureListener.session(port: port.rawValue, loopbackOnly: true, identity: second.issueConnectionIdentity(validFor: 3_600), peers: PeerStore(url: nil))
            defer { listener.stop() }
            _ = try await listener.start(onChannel: { _ in })
            XCTFail("端口已经被占了")
        } catch { XCTAssertEqual(error.localizedDescription, "PeaceDesk 要用的 \(port) 被别的应用占着") }
    }

    func testOversizedFrameHeaderClosesTheChannel() async throws {
        let controller = try DeviceIdentity.temporary(), host = try await startHost(trusting: [controller])
        let client = try await SecureChannel.connect(to: host.endpoint, as: controller.issueConnectionIdentity(validFor: 3_600), host: host.asPeer())
        let server = try await host.accepted.next()
        await assertThrows { try await client.send(.bytes(Data(count: ChannelFrame.maxBytes + 1))) }
        try await client.sendRaw(Data([0xFF, 0xFF, 0xFF, 0x7F, 1]))
        await assertThrows { _ = try await server.receive() }
        XCTAssertTrue(server.isClosed)
    }

    /// 真正的安全芯片身份：存盘、重新读出、完成握手；文件只有自己能读。
    func testSecureEnclaveIdentitySurvivesRelaunch() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("peacedesk-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("identity.json")
        let first = try DeviceIdentity.loadOrCreate(at: url), second = try DeviceIdentity.loadOrCreate(at: url)
        XCTAssertEqual(first.certificate, second.certificate)
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
        let host = try await startHost(trusting: [first])
        let client = try await SecureChannel.connect(to: host.endpoint, as: second.issueConnectionIdentity(validFor: 3_600), host: host.asPeer())
        client.close()
        try Data("{}".utf8).write(to: url)
        XCTAssertThrowsError(try DeviceIdentity.loadOrCreate(at: url), "损坏时要报错，不能悄悄换身份")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
        XCTAssertThrowsError(try DeviceIdentity.loadOrCreate(at: url), "读不出来不等于没有")
    }

    /// 换了 Mac 或者抹掉重装，身份文件跟着备份回来，钥匙却在原来那块芯片里。别的芯片的钥匙弄不来，改坏一个字节和它一样：读得出来，签不了名。以前照样当作好的，一直说正在重试。
    func testAnIdentityFromAnotherMacIsNamedAtOnce() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("peacedesk-test-\(UUID().uuidString)/identity")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        _ = try DeviceIdentity.loadOrCreate(at: url)
        var stored = try JSONDecoder().decode([String: Data].self, from: Data(contentsOf: url)), key = try XCTUnwrap(stored["key"])
        key[key.count - 10] ^= 0x5A
        stored["key"] = key
        try PrivateFile.write(JSONEncoder().encode(stored), to: url)
        XCTAssertThrowsError(try DeviceIdentity.loadOrCreate(at: url)) { XCTAssertEqual($0 as? LinkError, .foreignIdentity(at: url)) }
        XCTAssertEqual(try JSONDecoder().decode([String: Data].self, from: Data(contentsOf: url)), stored, "只说，不悄悄换")
    }

    /// 主控端的钥匙必须本人验证才能用。这里不许弹窗，所以应当直接失败。
    func testControllerKeyCannotSignWithoutItsOwner() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("peacedesk-test-\(UUID().uuidString)/identity.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let silent = LAContext()
        silent.interactionNotAllowed = true
        XCTAssertThrowsError(try DeviceIdentity.loadOrCreate(at: url, requiresPresence: true, authentication: silent))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertNoThrow(try DeviceIdentity.loadOrCreate(at: url, requiresPresence: false, authentication: silent), "被控端无人值守，不能要求验证")
    }

    /// 主控端的钥匙一用就要按指纹。只想知道编号时不能碰它：这里存的钥匙是坏的，照样说得出来。
    func testTheSavedNumberIsReadWithoutTouchingTheKey() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("peacedesk-test-\(UUID().uuidString)/identity"), identity = try DeviceIdentity.temporary()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        XCTAssertNil(DeviceIdentity.savedID(at: url), "还没有身份")
        try PrivateFile.write(JSONEncoder().encode(["key": Data("坏的".utf8), "certificate": identity.certificate]), to: url)
        XCTAssertEqual(DeviceIdentity.savedID(at: url), identity.id)
        for broken in [Data("{}".utf8), try JSONEncoder().encode(["key": Data(), "certificate": Data("坏的".utf8)])] {
            try PrivateFile.write(broken, to: url)
            XCTAssertNil(DeviceIdentity.savedID(at: url))
        }
    }

    func testPeerListIsSavedAndReloaded() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("peacedesk-peers-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let device = try DeviceIdentity.temporary(), store = try PeerStore(url: url)
        try store.add(PairedPeer(id: device.id, name: "一号机", certificate: device.certificate))
        try store.rename(device.id, to: "家里的 Mac")
        XCTAssertEqual(try PeerStore(url: url).all.map(\.name), ["家里的 Mac"])
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
        XCTAssertThrowsError(try PeerStore(url: url), "读不出来不等于没有，当成空的会在下次保存时盖掉原来的")
        try store.remove(device.id)
        XCTAssertEqual(try PeerStore(url: url).all, [])
    }
}

final class PairingTests: XCTestCase {
    private func openWindow(_ host: DeviceIdentity) async throws -> (window: PairingWindow, endpoint: NWEndpoint, attempts: Inbox<PairingAttempt>) {
        let attempts = Inbox<PairingAttempt>()
        let window = try PairingWindow(identity: host, name: "家里的 Mac", port: freePort(), loopbackOnly: true)
        let port = try await window.open { if case .success(let attempt) = $0 { attempts.put(attempt) } }
        addTeardownBlock { window.close() }
        return (window, .loopback(port), attempts)
    }

    func testBothSidesSeeTheSameCodeAndLearnEachOther() async throws {
        let host = try DeviceIdentity.temporary(), controller = try DeviceIdentity.temporary(), (_, endpoint, attempts) = try await openWindow(host)
        let mine = try await PairingAttempt.start(to: endpoint, identity: controller, name: "办公 Mac\n（伪造的第二行）"), theirs = try await attempts.next()
        XCTAssertEqual(mine.code, theirs.code)
        XCTAssertEqual(mine.code.digits.count, 6)
        XCTAssertEqual(mine.peer.certificate, host.certificate)
        XCTAssertEqual(theirs.peer.certificate, controller.certificate)
        XCTAssertFalse(theirs.peer.name.contains("\n"))
        async let mineAgrees = mine.confirm(true)
        async let theirsAgrees = theirs.confirm(true)
        let agreed = try await (mineAgrees, theirsAgrees)
        XCTAssertTrue(agreed.0 && agreed.1)
    }

    func testOneRefusalMeansNeitherSidePairs() async throws {
        let host = try DeviceIdentity.temporary(), controller = try DeviceIdentity.temporary(), (_, endpoint, attempts) = try await openWindow(host)
        let mine = try await PairingAttempt.start(to: endpoint, identity: controller, name: "a"), theirs = try await attempts.next()
        async let mineAgrees = mine.confirm(true)
        async let theirsAgrees = theirs.confirm(false)
        let agreed = try await (mineAgrees, theirsAgrees)
        XCTAssertFalse(agreed.0 || agreed.1)
    }

    /// 主控端一配好就连过来。那台还没把它写进名单的话，会当成没配对过的拒掉，主控端就说要重新配对。所以那台写好以后才挂断，主控端等到挂断才算配好。
    func testTheControllerHearsWhenTheHostHasRememberedIt() async throws {
        let host = try DeviceIdentity.temporary(), controller = try DeviceIdentity.temporary(), (_, endpoint, attempts) = try await openWindow(host)
        let mine = try await PairingAttempt.start(to: endpoint, identity: controller, name: "a"), theirs = try await attempts.next()
        async let mineAgrees = mine.confirm(true)
        async let theirsAgrees = theirs.confirm(true)
        let agreed = try await (mineAgrees, theirsAgrees)
        XCTAssertTrue(agreed.0 && agreed.1)
        let isRemembered = Mutex(false)
        async let heardAfter = {
            await mine.waitUntilRemembered()
            return isRemembered.withLock { $0 }
        }()
        try await Task.sleep(for: .milliseconds(200))
        isRemembered.withLock { $0 = true }
        theirs.cancel()
        let isInOrder = await heardAfter
        XCTAssertTrue(isInOrder)
    }

    /// 中间人两头各配一次，两边屏幕上的数字必然不同。
    func testManInTheMiddleProducesDifferentCodes() async throws {
        let host = try DeviceIdentity.temporary(), controller = try DeviceIdentity.temporary(), attacker = try DeviceIdentity.temporary()
        let (_, realEndpoint, hostAttempts) = try await openWindow(host), (_, fakeEndpoint, _) = try await openWindow(attacker)
        let victim = try await PairingAttempt.start(to: fakeEndpoint, identity: controller, name: "c")
        _ = try await PairingAttempt.start(to: realEndpoint, identity: attacker, name: "c")
        let hostSide = try await hostAttempts.next()
        XCTAssertNotEqual(victim.code, hostSide.code)
    }

    /// 一个窗口只换一次：反复试就等于把撞出相同数字的机会成倍送给冒充者。
    func testWindowClosesAfterOneDevice() async throws {
        let host = try DeviceIdentity.temporary(), (_, endpoint, attempts) = try await openWindow(host)
        _ = try await PairingAttempt.start(to: endpoint, identity: .temporary(), name: "a")
        _ = try await attempts.next()
        try await Task.sleep(for: .milliseconds(100))
        await assertRefused { try await PairingAttempt.start(to: endpoint, identity: .temporary(), name: "b") }
        XCTAssertEqual(attempts.count, 0)
    }

    /// 承诺和随后公开的随机数对不上，说明有人在看到对方随机数之后改了主意。
    func testChangedNonceIsRejected() async throws {
        struct Greeting: Codable { var name: String; var certificate: Data; var commitment: Data?; var nonce: Data? }
        struct Reveal: Codable { var nonce: Data }
        let host = try DeviceIdentity.temporary(), cheater = try DeviceIdentity.temporary(), (_, endpoint, attempts) = try await openWindow(host)
        let parameters = SecureChannel.parameters(identity: try cheater.issueConnectionIdentity(validFor: 3_600), protocolName: LinkPorts.pairingProtocol) { _ in true }
        let channel = try await SecureChannel.dial(endpoint, using: parameters)
        try await channel.send(json: Greeting(name: "x", certificate: cheater.certificate,
                                              commitment: PairingCode.commitment(controllerKey: cheater.certificate, controllerNonce: PairingCode.makeNonce())))
        _ = try await channel.receive(json: Greeting.self)
        try await channel.send(json: Reveal(nonce: PairingCode.makeNonce()))
        let answer = try? await channel.receive()
        XCTAssertNil(answer ?? nil)
        XCTAssertEqual(attempts.count, 0)
    }

    /// A4：配对窗口关着时连不上；已经打开的会话端口也不接受配对协议。
    func testClosedWindowRefusesPairing() async throws {
        let host = try DeviceIdentity.temporary(), controller = try DeviceIdentity.temporary(), (window, endpoint, _) = try await openWindow(host)
        window.close()
        try await Task.sleep(for: .milliseconds(200))
        await assertRefused { try await PairingAttempt.start(to: endpoint, identity: controller, name: "a") }
        let listener = try SecureListener.session(port: freePort(), loopbackOnly: true, identity: host.issueConnectionIdentity(validFor: 3_600), peers: PeerStore(url: nil))
        defer { listener.stop() }
        let port = try await listener.start(onChannel: { _ in XCTFail("没有配对过的设备不该进来") })
        await assertRefused { try await PairingAttempt.start(to: .loopback(port), identity: controller, name: "a") }
    }
}

// MARK: 工具

/// 等对端送来的东西，超时就失败，不会把测试挂死。
final class Inbox<Item: Sendable>: Sendable {
    private let items = Mutex<[Item]>([])
    var count: Int { items.withLock { $0.count } }
    func put(_ item: Item) { items.withLock { $0.append(item) } }
    func next(within seconds: Double = 5) async throws -> Item {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < deadline {
            if let item = items.withLock({ $0.isEmpty ? nil : $0.removeFirst() }) { return item }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw LinkError.timedOut
    }
}

/// 监听不让系统挑端口：它挑的那一段（49152 起）隔一阵就有十几秒，新开的监听谁都连不上，一律报 EADDRINUSE。
func freePort() throws -> UInt16 {
    for _ in 0..<50 {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0), port = UInt16.random(in: 20_000..<45_000)
        defer { close(descriptor) }
        if SocketAddress(host: "127.0.0.1", port: port)!.withSockaddr({ Darwin.bind(descriptor, $0, $1) }) == 0 { return port }
    }
    throw LinkError.socket("找空闲端口", EADDRINUSE)
}

extension NWEndpoint {
    static func loopback(_ port: UInt16) -> NWEndpoint { .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!) }
}

func assertRefused<T>(_ body: () async throws -> T, file: StaticString = #filePath, line: UInt = #line) async {
    do { _ = try await body(); XCTFail("本应被拒绝", file: file, line: line) } catch {}
}

/// 对方明确说不认识我们，不是随便什么错误。
func assertUnpaired<T>(_ body: () async throws -> T, file: StaticString = #filePath, line: UInt = #line) async {
    do { _ = try await body(); XCTFail("本应被拒绝", file: file, line: line) } catch LinkError.refused { } catch { XCTFail("\(error)", file: file, line: line) }
}

func assertThrows(_ body: () async throws -> Void, file: StaticString = #filePath, line: UInt = #line) async {
    do { try await body(); XCTFail("本应抛错", file: file, line: line) } catch {}
}

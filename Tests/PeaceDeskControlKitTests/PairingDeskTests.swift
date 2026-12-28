@testable import PeaceDeskControlKit
@testable import PeaceDeskHostKit
@testable import PeaceDeskLink
@testable import PeaceDeskListener
import Foundation
import Network
import Synchronization
import XCTest

/// 两端的配对流程对着跑一遍，只走 127.0.0.1。
@MainActor final class PairingDeskTests: XCTestCase {
    private var hostDesk: HostPairingDesk!
    private var controllerDesk: ControllerPairingDesk!
    private var hostPeers: PeerStore!
    private var remembered: [(peer: PairedPeer, address: String)] = []
    private let hostIdentity = try! DeviceIdentity.temporary(), controllerIdentity = try! DeviceIdentity.temporary()

    private final class Fingerprints: Sendable { let asked = Atomic(0) }
    private let fingerprints = Fingerprints()

    /// 两边都准备好，端口也约好了，但那台还没点「开始配对」。返回配对窗口的端口。
    @discardableResult
    private func prepare(giveUpAfter: Duration = .seconds(20)) throws -> UInt16 {
        let port = try freePort()
        hostPeers = try PeerStore(url: nil)
        hostDesk = HostPairingDesk(identity: hostIdentity, peers: hostPeers, name: "书房的 Mac", port: port, isLoopbackOnly: true, onChange: { _ in })
        controllerDesk = ControllerPairingDesk(name: "随身的 Mac", port: port, patience: .init(betweenAttempts: .milliseconds(100), untilGivingUp: giveUpAfter), identity: { [controllerIdentity, fingerprints] in
            fingerprints.asked.add(1, ordering: .relaxed)
            return controllerIdentity
        }, onChange: { _ in }, onPaired: { [unowned self] peer, address in remembered.append((peer, address)) })
        return port
    }

    /// 那台已经点了「开始配对」。返回配对窗口的端口。
    @discardableResult
    private func open(for seconds: TimeInterval = 30) async throws -> UInt16 {
        let port = try prepare(), opened = await hostDesk.open(for: seconds)
        XCTAssertEqual(opened, port)
        return port
    }

    /// 主控端点了「配对」，一直在后台试。
    private func startPairing() -> Task<Void, Never> { Task { [desk = controllerDesk!] in await desk.start(address: "127.0.0.1") } }

    /// 够它再试好几次的。
    private func waitSeveralAttempts() async { await pause(600) }

    override func tearDown() async throws {
        hostDesk?.close()
        controllerDesk?.close()
    }

    private var hostCode: String? { if case .comparing(let code, "随身的 Mac") = hostDesk.state { code } else { nil } }
    private var controllerCode: String? { if case .comparing(let code, "书房的 Mac") = controllerDesk.state { code } else { nil } }

    func testBothSidesRememberEachOtherAfterBothAgree() async throws {
        try await open()
        await controllerDesk.start(address: " 127.0.0.1 ")
        await expect("两边都显示数字") { hostCode != nil && controllerCode != nil }
        XCTAssertEqual(hostCode, controllerCode)
        XCTAssertEqual(hostCode?.count, 6)

        let first = Task { [desk = controllerDesk!] in await desk.answer(matches: true) }
        await expect("等对方") { controllerDesk.state == .waitingForOther(hostName: "书房的 Mac") }
        XCTAssertTrue(hostPeers.all.isEmpty && remembered.isEmpty, "一边点了还不能算")
        await hostDesk.answer(matches: true)
        await first.value
        XCTAssertEqual(hostDesk.state, .paired(deviceName: "随身的 Mac"))
        XCTAssertEqual(controllerDesk.state, .paired(hostIdentity.id, hostName: "书房的 Mac"))
        XCTAssertEqual(hostPeers.all.map(\.id), [controllerIdentity.id])
        XCTAssertEqual(remembered.map(\.peer.id), [hostIdentity.id])
        XCTAssertEqual(remembered.first?.address, "127.0.0.1")
    }

    func testOneRefusalMeansNobodyRemembersAnything() async throws {
        try await open()
        await controllerDesk.start(address: "127.0.0.1")
        await expect("数字") { hostCode != nil }
        let first = Task { [desk = hostDesk!] in await desk.answer(matches: true) }
        await controllerDesk.answer(matches: false)
        await first.value
        guard case .failed = hostDesk.state, case .failed = controllerDesk.state else { return XCTFail("\(hostDesk.state) \(controllerDesk.state)") }
        XCTAssertTrue(hostPeers.all.isEmpty && remembered.isEmpty)
    }

    /// 真有别人夹在中间时，按一下「重试」还是那个网络。两边都要说接着该怎么办。
    func testDifferentCodesSayWhatToDoNext() async throws {
        try await open()
        await controllerDesk.start(address: "127.0.0.1")
        await expect("数字") { hostCode != nil && controllerCode != nil }
        await hostDesk.answer(matches: false)
        await controllerDesk.answer(matches: false)
        guard case .failed(let there) = hostDesk.state, case .failed(let here) = controllerDesk.state else { return XCTFail("\(hostDesk.state) \(controllerDesk.state)") }
        for reason in [there, here] { XCTAssertTrue(reason.contains("换个网络"), reason) }
    }

    func testTheWindowClosesByItself() async throws {
        try await open(for: 0.2)
        await expect("没等到人，和配对失败是两回事") { hostDesk.state == .nobodyCame }
        let again = await hostDesk.open()
        XCTAssertNotNil(again)
        guard case .waiting = hostDesk.state else { return XCTFail("再等两分钟，得真的又在等：\(hostDesk.state)") }
    }

    // MARK: 先在主控端点

    /// 人在哪边先点都行。那台一打开就出现在附近，配对的门却要有人在它上面点了才开：门没开时不算失败，开了自己接上。
    func testTheControllerCanGoFirst() async throws {
        try prepare()
        let pairing = startPairing()
        await expect("停在正在连接") { controllerDesk.state == .connecting(address: "127.0.0.1") }
        await waitSeveralAttempts()
        XCTAssertEqual(controllerDesk.state, .connecting(address: "127.0.0.1"), "那台还没点，一直等着")
        await hostDesk.open()
        await expect("自己接上，两边都显示数字") { hostCode != nil && hostCode == controllerCode }
        await pairing.value
        XCTAssertEqual(fingerprints.asked.load(ordering: .relaxed), 1, "试了好几次，指纹只按一次")
    }

    /// 点了取消还接着试的话，那台一开始配对，唯一的一次机会就被没有人看着的连接用掉了。
    func testCancellingStopsTrying() async throws {
        try prepare()
        let pairing = startPairing()
        await expect("停在正在连接") { controllerDesk.state == .connecting(address: "127.0.0.1") }
        controllerDesk.close()
        await pairing.value
        await hostDesk.open()
        await waitSeveralAttempts()
        guard case .waiting = hostDesk.state else { return XCTFail("取消以后又连了过去：\(hostDesk.state)") }
        XCTAssertEqual(controllerDesk.state, .notStarted)
    }

    /// 那边接了电话却一声不吭，要等好几秒才算没连上。这时点取消，得马上挂断，不能还占着那台的门。
    func testCancellingHangsUpAnUnansweredCall() async throws {
        let silent = socket(AF_INET, SOCK_STREAM, 0), port = try freePort()
        defer { close(silent) }
        XCTAssertEqual(try XCTUnwrap(SocketAddress(host: "127.0.0.1", port: port)).withSockaddr { Darwin.bind(silent, $0, $1) }, 0)
        XCTAssertEqual(listen(silent, 4), 0)
        controllerDesk = ControllerPairingDesk(name: "随身的 Mac", port: port, identity: { [controllerIdentity] in controllerIdentity }, onChange: { _ in }, onPaired: { _, _ in })
        let pairing = startPairing()
        await expect("停在正在连接") { controllerDesk.state == .connecting(address: "127.0.0.1") }
        await pause(200)
        let start = ContinuousClock.now
        controllerDesk.close()
        await pairing.value
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(2))
    }

    /// 一直没有人去点，不能没完没了地试。
    func testItGivesUpAfterAWhile() async throws {
        try prepare(giveUpAfter: .milliseconds(500))
        await controllerDesk.start(address: "127.0.0.1")
        XCTAssertEqual(controllerDesk.state, .gaveUpWaiting)
        await hostDesk.open()
        await controllerDesk.start(address: "127.0.0.1")
        await expect("再等一会儿，就接上了") { hostCode != nil && hostCode == controllerCode }
    }

    /// 数字不一致，中间可能真有别人。自己再连一次，就是又送它一次机会。
    func testADifferentCodeIsNeverTriedAgainByItself() async throws {
        try await open()
        await controllerDesk.start(address: "127.0.0.1")
        await expect("数字") { hostCode != nil && controllerCode != nil }
        await controllerDesk.answer(matches: false)
        await hostDesk.open()
        await waitSeveralAttempts()
        guard case .waiting = hostDesk.state else { return XCTFail("又自己连了过去：\(hostDesk.state)") }
        guard case .failed = controllerDesk.state else { return XCTFail("\(controllerDesk.state)") }
    }

    /// 人在指纹框上点了取消。没确认是本人，再试多少次都一样。
    func testDecliningTheFingerprintEndsItAtOnce() async throws {
        let port = try await open()
        controllerDesk = ControllerPairingDesk(name: "随身的 Mac", port: port, identity: { throw LinkError.ownerDeclined }, onChange: { _ in }, onPaired: { _, _ in })
        await controllerDesk.start(address: "127.0.0.1")
        XCTAssertEqual(controllerDesk.state, .failed(reason: "没有确认是你本人"))
        await pause(100)
        guard case .waiting = hostDesk.state else { return XCTFail("窗口被用掉了：\(hostDesk.state)") }
    }

    // MARK: 出了岔子

    /// 一次只接一台设备。它连上来却不说话，窗口就已经用掉了，自己的主控端再也连不进来，不能还摆着倒计时让人干等。重新开始以后，等着的主控端自己接上。
    func testASilentDeviceThatUsesUpTheWindowIsReportedSoon() async throws {
        let port = try await open(), stranger = try DeviceIdentity.temporary().issueConnectionIdentity(validFor: 600)
        let parameters = SecureChannel.parameters(identity: stranger, protocolName: LinkPorts.pairingProtocol) { _ in true }
        let silent = try await SecureChannel.dial(.hostPort(host: "127.0.0.1", port: XCTUnwrap(NWEndpoint.Port(rawValue: port))), using: parameters)
        defer { silent.close() }
        let pairing = startPairing()
        await expect("说明要重新打开", within: 8) { if case .failed(let reason) = hostDesk.state { reason.contains("没有配完") } else { false } }
        XCTAssertEqual(controllerDesk.state, .connecting(address: "127.0.0.1"), "窗口被占了，接着等")
        await hostDesk.open()
        await expect("自己接上，两边都显示数字") { hostCode != nil && hostCode == controllerCode }
        await pairing.value
    }

    /// 对面点了头就没声了，例如那台 Mac 正好卡住。主控端不能一直转圈，要说没配成。已经连上过，也不能自己再连一次。
    func testAHostThatStopsAnsweringIsReportedSoon() async throws {
        let accepted = Mutex<[SecureChannel]>([])
        let parameters = SecureChannel.parameters(identity: try hostIdentity.issueConnectionIdentity(validFor: 600), protocolName: LinkPorts.pairingProtocol) { _ in true }
        let listener = try SecureListener(port: freePort(), loopbackOnly: true, parameters: parameters, advertiser: nil)
        defer { listener.stop() }
        let port = try await listener.start(onChannel: { channel in accepted.withLock { $0.append(channel) } })
        controllerDesk = ControllerPairingDesk(name: "随身的 Mac", port: port, patience: .init(betweenAttempts: .milliseconds(100)), identity: { [controllerIdentity] in controllerIdentity }, onChange: { _ in }, onPaired: { _, _ in })
        let pairing = startPairing()
        await expect("说明断了", within: 8) { controllerDesk.state == .failed(reason: "连到一半断开了，没有配对") }
        await waitSeveralAttempts()
        XCTAssertEqual(accepted.withLock { $0.count }, 1)
        controllerDesk.close()
        accepted.withLock { $0.forEach { $0.close() } }
        await pairing.value
    }

    /// 系统在等指纹，人先在窗口里点了取消。原来按完指纹照样连过去，把那台 Mac 上只能用一次的配对窗口用掉，得有人回去重新打开。
    func testCancellingWhileWaitingForTheFingerprintLeavesTheWindowUnused() async throws {
        let port = try await open(), finger = Task { try? await Task.sleep(for: .seconds(60)) }
        controllerDesk = ControllerPairingDesk(name: "随身的 Mac", port: port, identity: { [controllerIdentity] in
            await finger.value
            return controllerIdentity
        }, onChange: { _ in }, onPaired: { _, _ in })
        let cancelled = Task { [desk = controllerDesk!] in await desk.start(address: "127.0.0.1") }
        await expect("在等指纹") { controllerDesk.state == .confirmingOwner }
        controllerDesk.close()
        finger.cancel()
        await cancelled.value
        await pause(100)
        guard case .waiting = hostDesk.state else { return XCTFail("窗口被用掉了：\(hostDesk.state)") }
        await controllerDesk.start(address: "127.0.0.1")
        await expect("再点一次就能配") { hostCode != nil && hostCode == controllerCode }
    }

    func testNotAnsweringInTimeCancels() async throws {
        try await open(for: 0.6)
        await controllerDesk.start(address: "127.0.0.1")
        await expect("数字") { hostCode != nil }
        await expect("超时", within: 2) { hostDesk.state == .failed(reason: "等得太久，没有确认。") }
        await controllerDesk.answer(matches: true)
        XCTAssertEqual(controllerDesk.state, .failed(reason: "那台 Mac 上没有确认，没有配对"))
    }

    /// 快等满两分钟才连上的，只剩几秒，来不及在两台上都点。从出数字那一刻重新数。
    func testComparingHasTheWholeTimeToItself() async throws {
        let openedAt = ContinuousClock.now
        try await open(for: 4)
        await expect("等掉一半") { ContinuousClock.now - openedAt > .seconds(2) }
        await controllerDesk.start(address: "127.0.0.1")
        await expect("数字") { hostCode != nil }
        let shownAt = ContinuousClock.now
        await expect("超时", within: 60) { hostDesk.state == .failed(reason: "等得太久，没有确认。") }
        XCTAssertGreaterThan(ContinuousClock.now - shownAt, .seconds(3))
    }

    /// 还没连过去，身份就没取出来，比如硬盘满了。说成断开了，人会去查网络。
    func testNotGettingTheIdentityIsNotCalledADroppedConnection() async throws {
        let port = try await open(), full = CocoaError(.fileWriteOutOfSpace)
        controllerDesk = ControllerPairingDesk(name: "随身的 Mac", port: port, identity: { throw full }, onChange: { _ in }, onPaired: { _, _ in })
        await controllerDesk.start(address: "127.0.0.1")
        XCTAssertEqual(controllerDesk.state, .failed(reason: "取不出这台 Mac 的身份：\(full.localizedDescription)"))
        guard case .waiting = hostDesk.state else { return XCTFail("窗口被用掉了：\(hostDesk.state)") }
    }

    func testABadAddressIsExplainedWithoutConnecting() async throws {
        try await open()
        await controllerDesk.start(address: "http://x")
        guard case .failed(let reason) = controllerDesk.state else { return XCTFail() }
        XCTAssertTrue(reason.contains("地址"))
    }

    /// 两个应用装在了同一台 Mac 上，照它显示的地址填。
    func testThisMacDoesNotPairWithItself() async throws {
        guard let own = LocalNetwork.addresses().first else { throw XCTSkip("这台 Mac 没有连着网络") }
        // 真要往下走，取身份就停住，不会拨过去。
        controllerDesk = ControllerPairingDesk(name: "随身的 Mac", identity: { throw CancellationError() }, onChange: { _ in }, onPaired: { _, _ in })
        await controllerDesk.start(address: own)
        guard case .failed(let reason) = controllerDesk.state else { return XCTFail() }
        XCTAssertTrue(reason.contains("这台 Mac 自己的地址"), reason)
    }
}

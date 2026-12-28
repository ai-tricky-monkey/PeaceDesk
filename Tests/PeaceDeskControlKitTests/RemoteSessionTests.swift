@testable import PeaceDeskControlKit
import PeaceDeskCore
@testable import PeaceDeskLink
import PeaceDeskListener
import PeaceDeskMedia
import PeaceDeskTestKit
import Foundation
import Network
import Synchronization
import XCTest

/// 主控端的会话接上真的被控端总管，只走 127.0.0.1。
@MainActor final class RemoteSessionTests: XCTestCase {
    private final class Pictures: Sendable {
        let count = Atomic(0)
        var total: Int { count.load(ordering: .relaxed) }
    }

    private struct Rig {
        let host: LoopbackHost, network: TestNetwork, session: RemoteSession, pictures: Pictures, player: AudioStreamPlayer
        @MainActor var model: RemoteSessionModel { session.model }
        @MainActor var isReconnecting: Bool { if case .reconnecting = model.phase { true } else { false } }
        @MainActor var ending: ConnectionEnd? { if case .ended(let reason) = model.phase { reason } else { nil } }
        @MainActor var isTakenOver: Bool { if case .byHost(.takenOver(by: "主控 2", address: _, at: _))? = ending { true } else { false } }
    }

    private static let impatient = RemoteSession.Patience(untilReconnecting: 400_000, untilRealtimeBlocked: 1_200_000, untilUnreachable: .milliseconds(700),
                                                          untilRequestIsVoid: .milliseconds(500), betweenAttempts: .milliseconds(100), checkInterval: .milliseconds(20),
                                                          untilInspecting: .milliseconds(100), betweenLooks: .milliseconds(100))
    private var stops: [@Sendable () async -> Void] = []

    override func tearDown() async throws {
        for stop in stops.reversed() { await stop() }
        stops = []
    }

    private func start(trusted: Bool = true, others: [DeviceIdentity] = [], keepsKeysHeld: Bool = false, patience: RemoteSession.Patience = RemoteSessionTests.impatient,
                       _ prepare: (TestNetwork) -> Void = { _ in }) async throws -> Rig {
        let me = try DeviceIdentity.temporary(), host = try await LoopbackHost.start(trusting: (trusted ? [me] : []) + others, keepsKeysHeld: keepsKeysHeld)
        let network = try TestNetwork(to: host, as: me), pictures = Pictures(), player = try AudioStreamPlayer()
        prepare(network)
        let session = RemoteSession(model: RemoteSessionModel(id: host.peer.id, hostName: "被控"), path: network.path, patience: patience,
                                    onPicture: { _ in pictures.count.add(1, ordering: .relaxed) }, onSound: { player.receive($0, at: $1) })
        stops.append {
            await session.disconnect()
            network.stop()
            await host.stop()
        }
        session.start()
        return Rig(host: host, network: network, session: session, pictures: pictures, player: player)
    }

    private func more(_ rig: Rig, than before: Int = 0, _ what: String = "画面", file: StaticString = #filePath, line: UInt = #line) async {
        await expect(what, file: file, line: line) { rig.pictures.total > before + 5 }
    }

    func testConnectingFillsInWhatTheWindowShows() async throws {
        let rig = try await start()
        await more(rig)
        XCTAssertEqual(rig.model.phase, .connected)
        XCTAssertEqual(rig.model.hostName, "书房的 Mac")
        XCTAssertEqual(rig.model.showing, 1)
        XCTAssertEqual(rig.model.route, ConnectionRoute(kind: .localNetwork, address: "127.0.0.1"))
        XCTAssertEqual([rig.model.macModel, rig.model.hostVersion], ["Mac16,10", "1.2"])
        XCTAssertEqual(rig.model.privateNetworkAddresses, [])
        rig.host.machine.arrange { $0.privateNetworkAddresses = ["100.90.1.2"] }
        await expect("私有网络是后来才打开的") { rig.model.privateNetworkAddresses == ["100.90.1.2"] }
        await expect("统计") { rig.model.statistics.host.encodedFrames > 20 && rig.model.statistics.receivedBitsPerSecond > 0 }
        await expect("现在的输入法") { rig.model.inputSource == "ABC" }
        rig.session.send(.switchInputSource)
        await expect("换了输入法") { rig.model.inputSource == "简体拼音" }
        rig.host.machine.setInputSource("五笔")
        await expect("在那边用快捷键换的也知道") { rig.model.inputSource == "五笔" }
        rig.session.input.send(.key(code: 0, isDown: true, isRepeat: false, flags: []))
        await expect("按键") { rig.host.machine.now.events.count == 1 }
    }

    /// 那边放的声音，这边原样听到。不接声音设备，只看解出来的波形。
    func testTheHostsSoundIsHeardHere() async throws {
        let rig = try await start(), machine = rig.host.machine
        await expect("开始采集声音") { machine.now.isCapturingSound }
        var heard: [Float] = []
        for step in 0..<120 {
            machine.play(SyntheticSound.tone(frequency: 440, loudness: 0.5, start: step * 480), capturedAt: LinkClock.now())
            await pause(10)
            var block = [Float](repeating: 0, count: 960)
            block.withUnsafeMutableBufferPointer { rig.player.render(into: $0, at: LinkClock.now()) }
            heard += block
        }
        let settled = stride(from: heard.count / 2, to: heard.count, by: 2).map { heard[$0] }
        XCTAssertEqual(settled.map { abs($0) }.max() ?? 0, 0.5, accuracy: 0.1)
        let crossings = zip(settled, settled.dropFirst()).count { $0 < 0 && $1 >= 0 }
        XCTAssertEqual(Double(crossings) / (Double(settled.count) / 48_000), 440, accuracy: 20)
        XCTAssertEqual(rig.player.stats.damagedPackets, 0)
    }

    /// A11：断网几秒后自己恢复，画面接着动，屏幕没有被锁。
    func testAShortOutageRecoversByItself() async throws {
        let rig = try await start()
        await more(rig)
        rig.network.isDown = true
        await expect("看得出断了", within: 1.5) { rig.isReconnecting }
        rig.session.input.send(.key(code: 0, isDown: true, isRepeat: false, flags: []))
        await pause(400)
        let before = rig.pictures.total
        rig.network.isDown = false
        await more(rig, than: before, "恢复后的画面")
        await expect("恢复连接") { rig.model.phase == .connected }
        await pause(900)
        XCTAssertEqual(rig.host.machine.now.locks, 0)
        XCTAssertTrue(rig.host.machine.now.events.isEmpty, "断网时按的键不能在恢复后突然执行")
    }

    /// 网络恢复时，新的会话已经提出来了，那边正在结束旧的，旧线路上才迟迟来了几个包。以前这时就说连上了，按的键全丢。
    func testKeysAreOnlyTakenOnceTheNewSessionIsThere() async throws {
        let rig = try await start(), machine = rig.host.machine
        await more(rig)
        machine.arrange { $0.unmutingTakes = .milliseconds(600) }
        rig.network.slowRealtime(roundTrip: 600)
        rig.network.isDown = true
        await expect("看得出断了") { rig.isReconnecting }
        let connectedAt = rig.session.connectedAt, key = InputEvent.key(code: 0, isDown: true, isRepeat: false, flags: [])
        rig.network.isDown = false
        await expect("恢复连接") { rig.model.phase == .connected }
        rig.session.input.send(key)
        XCTAssertNotEqual(rig.session.connectedAt, connectedAt, "旧的那条正在结束，不能说连上了")
        await expect("按的键送到了", within: 3) { machine.now.events.contains(key) }
    }

    /// 断流刚过 1 秒就恢复：这边已经当按住的键都松开了，被控端查得慢，还没来得及自己抬起，⌘ 和左键就会一直按着。
    func testWhateverWasHeldWhenTheNetworkDroppedIsReleasedWhenItReturns() async throws {
        let rig = try await start(keepsKeysHeld: true), input = rig.session.input, machine = rig.host.machine, place = PointerPosition(sequence: 1, x: 0.5, y: 0.5)
        await more(rig)
        input.send(.key(code: 0x37, isDown: true, isRepeat: false, flags: .command))
        input.send(.button(0, isDown: true, clickCount: 1, at: place, flags: .command))
        await expect("按住") { machine.now.events.count == 2 }
        rig.network.isDown = true
        await expect("看得出断了") { rig.isReconnecting }
        // 只让实时通道恢复：换成新的会话时，旧的会自己全部抬起，就看不出问题了。
        rig.network.restoreRealtime()
        await expect("恢复连接") { rig.model.phase == .connected }
        let next = InputEvent.key(code: 0, isDown: true, isRepeat: false, flags: [])
        input.send(next)
        await expect("新按的键") { machine.now.events.contains(next) }
        XCTAssertEqual(Array(machine.now.events.dropFirst(2)), [
            .button(0, isDown: false, clickCount: 1, at: place, flags: []), .key(code: 0x37, isDown: false, isRepeat: false, flags: []), next,
        ], "先抬起断线前按住的，再按新的")
    }

    /// 网络断断续续：新的连接刚顶上来就又断了，一个包都没收到过。以前一直写着「已连接」，画面停着不说，几秒后干脆结束，不再重连。
    func testANewConnectionThatHearsNothingIsShownAsReconnecting() async throws {
        let rig = try await start()
        await more(rig)
        rig.network.blockRealtime()
        rig.session.reconnect()
        await expect("看得出断了") { rig.isReconnecting }
        let before = rig.pictures.total
        rig.network.restoreRealtime()
        await more(rig, than: before, "恢复后的画面")
        await expect("恢复连接") { rig.model.phase == .connected }
    }

    /// 断得太久，被控端已经锁屏并结束了会话：网络回来后要开一次新的。
    func testALongOutageStartsANewSession() async throws {
        let rig = try await start()
        await more(rig)
        rig.network.isDown = true
        await expect("被控端结束会话") { rig.host.status.controller == nil }
        XCTAssertEqual(rig.host.machine.now.locks, 1)
        let before = rig.pictures.total
        rig.network.isDown = false
        await more(rig, than: before, "新会话的画面")
        XCTAssertEqual(rig.model.phase, .connected)
        await expect("看得到已经锁屏") { rig.model.screen == .locked }
    }

    /// 控制通道单独断了：画面不停，后台换一条新的。
    func testLosingOnlyTheControlChannelDoesNotInterruptThePicture() async throws {
        let rig = try await start()
        await more(rig)
        let attempts = rig.network.attempts
        rig.network.cutControlChannels()
        var sawReconnecting = false
        for _ in 0..<60 {
            sawReconnecting = sawReconnecting || rig.isReconnecting
            await pause(10)
        }
        XCTAssertFalse(sawReconnecting)
        XCTAssertGreaterThan(rig.network.attempts, attempts)
        let before = rig.pictures.total
        await more(rig, than: before)
        rig.session.send(.switchInputSource)
        await expect("新的控制通道能用") { rig.model.inputSource == "简体拼音" }
        XCTAssertEqual(rig.host.machine.now.locks, 0)
    }

    /// 那边的编码器卡住时，换一次会话最管用。人就在用着，不能让他重新解锁。
    func testReconnectingWhileConnectedStartsAFreshSessionWithoutLocking() async throws {
        let rig = try await start(), machine = rig.host.machine
        await more(rig)
        machine.arrange { $0.encoderHangs = true }
        defer { machine.arrange { $0.encoderHangs = false } }
        await expect("说明压缩不了画面") { rig.model.problems == [.encoderFailed] }
        let before = rig.pictures.total
        rig.session.reconnect()
        await expect("画面回来了") { rig.pictures.total > before && rig.model.problems.isEmpty }
        XCTAssertEqual(rig.model.phase, .connected)
        XCTAssertEqual(machine.now.locks, 0)
    }

    /// 换过会话，上一次说的都不算了：那台 Mac 只在有事时才说，好了就不提。
    func testWhatTheLastSessionSaidAboutPermissionsIsForgotten() async throws {
        let rig = try await start(), machine = rig.host.machine
        await more(rig)
        machine.arrange { ($0.missingPermissions, $0.controlsOnlyChosenApps) = ([.accessibilityDenied], true) }
        await expect("听说了") { rig.model.controlsOnlyChosenApps && rig.model.problems == [.accessibilityDenied] }
        machine.arrange { $0.missingPermissions = [] }
        rig.session.reconnect()
        await expect("新的会话") { rig.model.problems.isEmpty && !rig.model.controlsOnlyChosenApps && rig.model.phase == .connected }
    }

    func testARestartedHostIsFoundAgain() async throws {
        let rig = try await start()
        await more(rig)
        await rig.host.server.shutDown()
        await expect("看得出断了") { rig.isReconnecting }
        await pause(300)
        let again = try await rig.host.restarted()
        stops.append { await again.stop() }
        let before = rig.pictures.total
        await more(rig, than: before, "被控端重启后的画面")
        XCTAssertEqual(rig.model.phase, .connected)
    }

    func testBeingTakenOverEndsWithTheReasonAndDoesNotFightBack() async throws {
        let other = try DeviceIdentity.temporary(), rig = try await start(others: [other])
        await more(rig)
        let rival = try startRival(of: rig, as: other)
        await expect("第二台连上") { rival.model.phase == .connected }
        await expect("第一台知道原因") { rig.isTakenOver }
        await pause(500)
        XCTAssertEqual(rival.model.phase, .connected, "被接替的一方不能自动抢回来")
    }

    /// 第一台断着网的时候，人换了第二台来用。以前第一台的网络一恢复就自己抢回去，它跟前并没有人。
    func testReturningAloneDoesNotTakeOverFromTheOneInUse() async throws {
        let other = try DeviceIdentity.temporary(), rig = try await start(others: [other])
        await more(rig)
        rig.network.isDown = true
        rig.network.cutControlChannels()
        await expect("断线") { rig.isReconnecting }
        let rival = try startRival(of: rig, as: other)
        await expect("第二台连上") { rival.model.phase == .connected }
        rig.network.isDown = false
        await expect("第一台知道有人在用") { rig.isTakenOver }
        await pause(500)
        XCTAssertEqual(rival.model.phase, .connected)
        rig.session.reconnect()
        await expect("人要回来时能要回来") { rig.model.phase == .connected }
        await expect("轮到第二台知道原因") { if case .byHost(.takenOver)? = rival.ending { true } else { false } }
    }

    /// 第二台后来也断了网，没有告别。这时没有人在控制，第一台不能停下，等那边不再等第二台就连上。
    func testReturningAloneKeepsTryingWhileTheOtherOneIsGoneToo() async throws {
        let other = try DeviceIdentity.temporary(), rig = try await start(others: [other])
        await more(rig)
        rig.network.isDown = true
        rig.network.cutControlChannels()
        await expect("断线") { rig.isReconnecting }
        let rival = try startRival(of: rig, as: other)
        await expect("第二台连上") { rival.model.phase == .connected }
        rival.network.isDown = true
        await pause(800)
        rig.network.isDown = false
        await expect("第一台连回来了") { rig.model.phase == .connected }
    }

    /// 窗口还写着「正在重连」时点「立即重连」，是人在要，要能从另一台手里要回来。
    func testAskingWhileReconnectingTakesOver() async throws {
        let other = try DeviceIdentity.temporary(), rig = try await start(others: [other])
        await more(rig)
        rig.network.dialTimeout = .seconds(8)
        rig.network.isDown = true
        rig.network.cutControlChannels()
        await expect("断线") { rig.isReconnecting }
        let rival = try startRival(of: rig, as: other)
        await expect("第二台连上") { rival.model.phase == .connected }
        rig.network.isDown = false
        rig.session.reconnect()
        await expect("要回来了") { rig.model.phase == .connected }
        await expect("第二台知道原因") { if case .byHost(.takenOver)? = rival.ending { true } else { false } }
    }

    /// 那边的应用重启过，第一台又断着网，人换了第二台来用。
    func testReturningAloneToARestartedHostDoesNotTakeOver() async throws {
        let other = try DeviceIdentity.temporary(), rig = try await start(others: [other])
        await more(rig)
        await rig.host.server.shutDown()
        await expect("断线") { rig.isReconnecting }
        rig.network.isDown = true
        let again = try await rig.host.restarted()
        stops.append { await again.stop() }
        let rival = try startRival(of: rig, as: other)
        await expect("第二台连上") { rival.model.phase == .connected }
        rig.network.isDown = false
        await expect("第一台知道有人在用") { rig.isTakenOver }
        XCTAssertEqual(rival.model.phase, .connected)
    }

    /// 断着网的时候，坐在那边的人点了断开，这边没听到。以前网络一恢复，它就自己又控制起来。
    func testReturningAloneAfterBeingDismissedEndsWithTheReason() async throws {
        let rig = try await start()
        await more(rig)
        rig.network.isDown = true
        rig.network.cutControlChannels()
        await expect("断线") { rig.isReconnecting }
        await rig.host.server.disconnectController()
        rig.network.isDown = false
        await expect("知道是那边断开的") { rig.ending == .byHost(.stoppedAtHost) }
        rig.session.reconnect()
        await expect("人要连时能连") { rig.model.phase == .connected }
    }

    /// 新的会话刚开好网络就断了，一个实时的包都没等到。这时换了第二台来用，也不能抢回去。
    func testReturningAloneBeforeHearingAnythingDoesNotTakeOver() async throws {
        let other = try DeviceIdentity.temporary(), rig = try await start(others: [other])
        await more(rig)
        rig.network.blockRealtime()
        rig.session.reconnect()
        await expect("看得出断了") { rig.isReconnecting }
        rig.network.isDown = true
        rig.network.cutControlChannels()
        let rival = try startRival(of: rig, as: other)
        await expect("第二台连上") { rival.model.phase == .connected }
        rig.network.isDown = false
        await expect("第一台知道有人在用") { rig.isTakenOver }
        await pause(500)
        XCTAssertEqual(rival.model.phase, .connected, "把正在用的踢掉了")
    }

    /// 正换新的会话时，被控端为了更新自己重启。它不是不让连，过一会儿就回来。
    func testAHostThatRestartsWhileANewSessionWaitsIsFoundAgain() async throws {
        let rig = try await start(), machine = rig.host.machine
        await more(rig)
        machine.arrange { $0.unmutingTakes = .milliseconds(400) }
        rig.model.request.mutesHost = true
        rig.session.send(.show(rig.model.request))
        await expect("静音") { machine.now.isMuted }
        rig.session.reconnect()
        await expect("正在收尾旧的") { machine.now.captureTarget == nil }
        await rig.host.server.shutDown()
        await expect("接着重连") { rig.isReconnecting }
        let again = try await rig.host.restarted()
        stops.append { await again.stop() }
        await expect("接回来了") { rig.model.phase == .connected }
    }

    /// 配过对的另一台主控端，马上开始连。
    private func startRival(of rig: Rig, as identity: DeviceIdentity) throws -> Rig {
        let network = try TestNetwork(to: rig.host, as: identity), pictures = Pictures()
        let session = RemoteSession(model: RemoteSessionModel(id: rig.host.peer.id, hostName: "被控"), path: network.path, patience: Self.impatient,
                                    onPicture: { _ in pictures.count.add(1, ordering: .relaxed) })
        stops.append {
            await session.disconnect()
            network.stop()
        }
        session.start()
        return Rig(host: rig.host, network: network, session: session, pictures: pictures, player: rig.player)
    }

    func testLeavingLocksTheHostAtOnce() async throws {
        let rig = try await start()
        await more(rig)
        await rig.session.disconnect()
        XCTAssertEqual(rig.ending, .disconnected)
        await expect("锁屏", within: 0.6) { rig.host.machine.now.locks == 1 }
    }

    /// 换了网络，被控端已经受理新的会话、还在收尾旧的，这时关掉远程窗口。旧的通道已经作废，要在新的上面告别。
    func testLeavingWhileReconnectingLocksTheHostAtOnce() async throws {
        let rig = try await start(), machine = rig.host.machine
        await more(rig)
        rig.model.request.mutesHost = true
        rig.session.send(.show(rig.model.request))
        await expect("静音") { machine.now.isMuted }
        machine.arrange { $0.unmutingTakes = .milliseconds(300) }
        rig.network.isDown = true
        await expect("断线") { rig.isReconnecting }
        rig.network.moveToAnotherNetwork()
        await expect("被控端正在收尾旧的") { machine.now.captureTarget == nil }
        await rig.session.disconnect()
        XCTAssertEqual(rig.ending, .disconnected)
        await expect("锁屏") { machine.now.locks == 1 }
        await expect("记下为什么结束") { rig.host.log.contains("主控端断开") || rig.host.log.contains("连接中断") }
        XCTAssertFalse(rig.host.log.contains("连接中断"), "没听到告别，等到断线超时才锁")
    }

    /// 新的会话还没开好时人改了要求，比如点开最小化的窗口。以前只送给了旧的连接，新会话照先前的要求来，窗口写着「已连接」，画面一直不来。
    func testChangingTheRequestWhileANewSessionOpensReachesIt() async throws {
        let rig = try await start(), machine = rig.host.machine
        rig.model.perform = { action in if case .show(let request) = action { rig.session.send(.show(request)) } }
        await more(rig)
        rig.model.request.mutesHost = true
        rig.model.request.isWatching = false
        await expect("静音，也停了采集") { machine.now.isMuted && machine.now.captureTarget == nil }
        machine.arrange { $0.unmutingTakes = .milliseconds(300) }
        rig.session.reconnect()
        await expect("被控端正在收尾旧的") { !machine.now.isDisplayKeptAwake }
        rig.model.request.isWatching = true
        await expect("新会话照新的要求来") { machine.now.captureTarget != nil }
    }

    /// 连着时点了「重新连接」，新的还没开好又点断开。以前旧通道一上来就关了，没法告别，那边当成断线，三十多秒后才锁屏。
    func testLeavingRightAfterReconnectingLocksTheHostAtOnce() async throws {
        let rig = try await start()
        await more(rig)
        rig.session.reconnect()
        await rig.session.disconnect()
        XCTAssertEqual(rig.ending, .disconnected)
        await expect("锁屏", within: 0.6) { rig.host.machine.now.locks == 1 }
    }

    // MARK: 指纹

    /// 换会话要按指纹，人改主意点了取消。原来的还好好的：不能断，也不能一遍遍弹框。
    func testCancellingTheFingerprintWhileReconnectingKeepsTheConnection() async throws {
        let rig = try await start()
        await more(rig)
        (rig.network.needsOwner, rig.network.ownerDeclines) = (true, true)
        let attempts = rig.network.attempts
        rig.session.reconnect()
        await pause(400)
        XCTAssertEqual(rig.network.prompts, 1)
        XCTAssertEqual(rig.network.attempts, attempts)
        XCTAssertEqual(rig.model.phase, .connected)
        let before = rig.pictures.total
        await more(rig, than: before)
        rig.session.send(.switchInputSource)
        await expect("旧的控制通道还能用") { rig.model.inputSource == "简体拼音" }
        rig.network.ownerDeclines = false
        rig.session.reconnect()
        await expect("想换时还能换") { rig.network.attempts == attempts + 1 }
        XCTAssertEqual(rig.network.prompts, 2)
    }

    /// 早上连的，晚上断了一下，证书已经过期。以前屏幕上突然跳出指纹框，人不在或者点了取消，连接就结束了，等着续传的文件跟着失败。
    func testReconnectingAloneNeverAsksForTheFingerprint() async throws {
        let rig = try await start()
        await more(rig)
        rig.network.isDown = true
        await expect("断线") { rig.isReconnecting }
        (rig.network.needsOwner, rig.network.ownerDeclines) = (true, true)
        rig.network.moveToAnotherNetwork()
        await expect("说明要人确认") { rig.model.waitsForOwner }
        await pause(300)
        XCTAssertTrue(rig.isReconnecting)
        XCTAssertEqual(rig.network.prompts, 0)

        rig.session.reconnect()
        await expect("人点了才弹") { rig.network.prompts == 1 }
        await pause(300)
        XCTAssertTrue(rig.isReconnecting && rig.model.waitsForOwner, "取消了还停在那里，等人再点")
        XCTAssertEqual(rig.network.prompts, 1)

        rig.network.ownerDeclines = false
        let before = rig.pictures.total
        rig.session.reconnect()
        await more(rig, than: before, "接回来的画面")
        XCTAssertEqual(rig.model.phase, .connected)
        XCTAssertFalse(rig.model.waitsForOwner)
        XCTAssertEqual(rig.network.prompts, 2)
    }

    /// 在另一个窗口里刚确认过，这边不用再点。
    func testReconnectingGoesOnOnceTheOwnerHasConfirmedElsewhere() async throws {
        let rig = try await start()
        await more(rig)
        rig.network.isDown = true
        await expect("断线") { rig.isReconnecting }
        rig.network.needsOwner = true
        rig.network.moveToAnotherNetwork()
        await expect("等人确认") { rig.model.waitsForOwner }
        rig.network.needsOwner = false
        await expect("接回来了") { rig.model.phase == .connected && !rig.model.waitsForOwner }
        XCTAssertEqual(rig.network.prompts, 0)
    }

    func testDecliningTheFirstTimeEnds() async throws {
        let rig = try await start { ($0.needsOwner, $0.ownerDeclines) = (true, true) }
        await expect("说明没确认") { rig.ending == .notAuthenticated }
        XCTAssertEqual(rig.network.attempts, 0, "没确认之前，一个地址都不拨")
    }

    // MARK: 走到哪一步，为什么连不上

    /// 窗口里要说得出正在做什么。人按指纹花多久都不算「连不上」。
    func testEachStepOnTheWayToThePictureIsShown() async throws {
        let rig = try await start { $0.needsOwner = true }
        var steps: [ConnectionStep] = []
        let follower = ModelFollower { [model = rig.model] in if steps.last != model.step { steps.append(model.step) } }
        await expect("等第一张画面") { steps.last == .waitingForPicture }
        withExtendedLifetime(follower) {}
        XCTAssertEqual(steps, [.finding, .confirmingOwner, .finding, .opening, .waitingForPicture])
        // 一个包都还没收到就断的话，控制通道还通着，算实时通道被挡住，不算断线。
        await expect("连上") { rig.model.phase == .connected }
        rig.network.isDown = true
        await expect("断线") { rig.isReconnecting }
        rig.network.moveToAnotherNetwork()
        await expect("接回来") { rig.model.phase == .connected }
        XCTAssertEqual(rig.network.prompts, 1, "按过一次就不再有这一步")
    }

    func testTheReasonIsShownWhileStillTryingAndStaysAfterGivingUp() async throws {
        var patience = Self.impatient
        patience.untilUnreachable = .seconds(2)
        let rig = try await start(patience: patience) { ($0.isDown, $0.unreachableReason) = (true, .hostNotRunning) }
        XCTAssertNil(rig.model.unreachableReason)
        await expect("说得出原因") { rig.model.unreachableReason == .hostNotRunning }
        XCTAssertEqual(rig.model.phase, .connecting)
        await expect("放弃") { rig.ending == .unreachable }
        XCTAssertEqual(rig.model.unreachableReason, .hostNotRunning)
        rig.network.unreachableReason = .silent
        await expect("那台 Mac 后来关机了") { rig.model.unreachableReason == .silent }
    }

    /// 用着用着断了也一样要说原因：PeaceDeskHost 崩了，和那边断网，人要做的事不一样。
    func testTheReasonIsShownWhileReconnectingAndGoesAwayWithTheOutage() async throws {
        let rig = try await start { $0.unreachableReason = .hostNotRunning }
        await more(rig)
        // 机器忙的时候画面会真的停一下，那一下去敲是对的。要一段从头到尾都连着的。
        var isSteady = false
        for _ in 0..<20 where !isSteady {
            let since = rig.session.connectedAt, knocks = rig.network.inspections
            isSteady = true
            for _ in 0..<15 {
                await pause(20)
                if rig.isReconnecting || rig.session.connectedAt != since { isSteady = false }
            }
            if isSteady {
                XCTAssertNil(rig.model.unreachableReason)
                XCTAssertEqual(rig.network.inspections, knocks, "连着的时候不去敲")
            }
        }
        XCTAssertTrue(isSteady, "一直连不稳")
        rig.network.isDown = true
        await expect("说得出原因") { rig.isReconnecting && rig.model.unreachableReason == .hostNotRunning }
        rig.network.isDown = false
        await expect("接回来了") { rig.model.phase == .connected && rig.model.unreachableReason == nil }
    }

    /// 这台 Mac 没给「本地网络」授权时，敲哪里都没有回音。这时说「那台 Mac 多半关机了」是错的。
    func testNoReasonIsGuessedWithoutLocalNetworkPermission() async throws {
        let rig = try await start { ($0.dialError, $0.unreachableReason) = (.localNetworkDenied, .silent) }
        await expect("查过") { rig.network.inspections > 0 }
        XCTAssertNil(rig.model.unreachableReason)
        await expect("说清是授权") { rig.ending == .localNetworkDenied }
        let inspections = rig.network.inspections
        await pause(300)
        XCTAssertEqual(rig.network.inspections, inspections, "授权的事，等也等不来")
    }

    // MARK: 它回来了

    func testItConnectsByItselfOnceTheHostIsBack() async throws {
        let rig = try await start { $0.isDown = true }
        await expect("放弃") { rig.ending == .unreachable }
        await expect("一直没有回音") { rig.model.unreachableReason == .silent }
        (rig.network.isDown, rig.network.unreachableReason) = (false, nil)
        await more(rig, "自己连上了")
        XCTAssertEqual(rig.model.phase, .connected)
        XCTAssertFalse(rig.model.isBackOnline)
    }

    /// 人已经换了另一台来用。这台是自己回去的，不能抢。
    func testComingBackByItselfDoesNotTakeOver() async throws {
        let other = try DeviceIdentity.temporary(), rig = try await start(others: [other]) { $0.isDown = true }
        await expect("放弃") { rig.ending == .unreachable }
        let rival = try startRival(of: rig, as: other)
        await expect("第二台连上") { rival.model.phase == .connected }
        (rig.network.isDown, rig.network.unreachableReason) = (false, nil)
        await expect("知道有人在用") { rig.isTakenOver }
        XCTAssertEqual(rival.model.phase, .connected)
    }

    /// 要按指纹才能连的，说一声「它回来了」，等人点。
    func testAHostThatIsBackWaitsForTheOwnerToConfirm() async throws {
        let rig = try await start { $0.isDown = true }
        await expect("放弃") { rig.ending == .unreachable }
        rig.network.needsOwner = true
        (rig.network.isDown, rig.network.unreachableReason) = (false, nil)
        await expect("它回来了") { rig.model.isBackOnline }
        XCTAssertNil(rig.model.unreachableReason)
        await pause(300)
        XCTAssertEqual(rig.ending, .unreachable)
        XCTAssertEqual(rig.network.prompts, 0)

        rig.network.unreachableReason = .silent
        await expect("又不见了") { !rig.model.isBackOnline && rig.model.unreachableReason == .silent }
        rig.session.reconnect()
        await expect("人点了就连") { rig.model.phase == .connected }
        XCTAssertEqual(rig.network.prompts, 1)
    }

    /// 端口有回音，会话却开不起来。自己试过一次就停下，窗口不能一直在「正在连」和「连不上」之间跳。
    func testItOnlyTriesOnceByItselfUntilTheHostGoesAwayAgain() async throws {
        let rig = try await start { ($0.isDown, $0.unreachableReason) = (true, nil) }
        await expect("自己试过一次") { rig.model.isBackOnline }
        XCTAssertEqual(rig.ending, .unreachable)
        let attempts = rig.network.attempts
        await pause(400)
        XCTAssertEqual(rig.network.attempts, attempts)
        rig.network.unreachableReason = .silent
        await expect("不见了") { rig.model.unreachableReason == .silent }
        (rig.network.isDown, rig.network.unreachableReason) = (false, nil)
        await more(rig, "再回来时又自己连上")
    }

    /// 刚点了连接就反悔。拨号的那一步还没回来，回来以后不能接着找它，过几秒又自己连上。
    func testLeavingRightAwayStaysAway() async throws {
        let rig = try await start { ($0.askingTakes, $0.unreachableReason) = (.seconds(5), nil) }
        await pause(50)
        await rig.session.disconnect()
        await pause(400)
        XCTAssertEqual(rig.ending, .disconnected)
        XCTAssertEqual(rig.network.inspections, 0)
        XCTAssertNil(rig.host.status.controller)
    }

    func testLookingStopsWhenTheWindowCloses() async throws {
        let rig = try await start { $0.isDown = true }
        await expect("放弃以后还在看") { rig.ending == .unreachable && rig.network.inspections > 2 }
        await rig.session.disconnect()
        await pause(200)
        let inspections = rig.network.inspections
        await pause(500)
        XCTAssertEqual(rig.network.inspections, inspections)
        XCTAssertEqual(rig.model.unreachableReason, .silent, "看到的还留着")
    }

    /// 卡片一直写着「找到它会自己连上」。以前看十分钟就停了，话却没改：请家里人去开机，前后超过十分钟就白等。
    func testAHostThatComesBackMuchLaterIsStillFound() async throws {
        var patience = Self.impatient
        (patience.untilLookingLess, patience.betweenLaterLooks) = (.milliseconds(300), .milliseconds(200))
        let rig = try await start(patience: patience) { $0.isDown = true }
        await expect("放弃") { rig.ending == .unreachable }
        await pause(900)
        (rig.network.isDown, rig.network.unreachableReason) = (false, nil)
        await more(rig, "自己连上了")
        XCTAssertEqual(rig.model.phase, .connected)
    }

    /// 等得久了隔久一点再看。这台 Mac 自己没网的时候照旧勤看：合上盖子再打开，网络要过几秒才好，不能让人对着「没有连上网络」再等一分钟。
    func testLookingSlowsDownAfterAWhileUnlessThisMacIsOffline() async throws {
        var patience = Self.impatient
        (patience.untilLookingLess, patience.betweenLaterLooks) = (.zero, .seconds(60))
        let rig = try await start(patience: patience) { ($0.isDown, $0.unreachableReason) = (true, .offline) }
        await expect("放弃") { rig.ending == .unreachable }
        let atFirst = rig.network.inspections
        await expect("没网的时候还在勤看") { rig.network.inspections > atFirst + 3 }
        rig.network.unreachableReason = .silent
        await expect("有网了，是那台没有回音") { rig.model.unreachableReason == .silent }
        let inspections = rig.network.inspections
        await pause(500)
        XCTAssertEqual(rig.network.inspections, inspections)
    }

    // MARK: 人自己让它断的

    /// 人点的「睡眠」。以前每半秒去连一次，那台 Mac 夜里醒一下就被接上、点亮屏幕，再也睡不回去；窗口一直写着「正在重连」。
    func testAMacPutToSleepIsLeftAlone() async throws {
        let rig = try await start(), machine = rig.host.machine
        await more(rig)
        rig.session.send(.power(.sleep))
        await expect("睡了") { machine.now.isDisplayAsleep && rig.model.powerProgress == .committed }
        rig.network.isDown = true
        await expect("知道是睡着了") { rig.ending == .asleep }
        let attempts = rig.network.attempts
        (rig.network.isDown, rig.network.unreachableReason) = (false, nil)
        await pause(500)
        XCTAssertEqual(rig.network.attempts, attempts, "又去连了")
        XCTAssertEqual(rig.ending, .asleep)
        XCTAssertTrue(machine.now.isDisplayAsleep)
        rig.session.reconnect()
        await expect("人要连时能连") { rig.model.phase == .connected }
        XCTAssertNil(rig.model.powerCommand)
        rig.network.isDown = true
        await expect("以后再断就是出了故障") { rig.isReconnecting }
    }

    /// 没睡成就是还开着，断了照样要连回来。
    func testAMacThatDidNotFallAsleepIsStillReconnected() async throws {
        let rig = try await start()
        await more(rig)
        rig.session.send(.power(.sleep))
        await expect("要睡了") { rig.model.powerProgress == .committed }
        rig.host.machine.reportPower(.failed)
        await expect("没睡成") { rig.model.powerProgress == .failed }
        rig.network.isDown = true
        await expect("断线") { rig.isReconnecting }
        rig.network.isDown = false
        await expect("接回来了") { rig.model.phase == .connected }
    }

    /// 关机的那台不会自己回来。重启的会，登录以后要自己接回去。
    func testShuttingDownIsTheEndButRestartingIsNot() async throws {
        let off = try await start()
        await more(off)
        off.session.send(.power(.shutDown))
        await expect("开始了") { off.model.powerProgress == .started }
        // 它是一个应用，系统一个个请应用退出时就轮到它了，可能等不到「停不下来了」那一句。
        await off.host.server.shutDown()
        await expect("知道是关机了") { off.ending == .shutDown }
        let attempts = off.network.attempts
        await pause(400)
        XCTAssertEqual(off.network.attempts, attempts)

        let restarting = try await start()
        await more(restarting)
        restarting.session.send(.power(.restart))
        await expect("开始了") { restarting.model.powerProgress == .started }
        await restarting.host.server.shutDown()
        await expect("在等它起来") { restarting.isReconnecting && restarting.model.powerProgress == .committed }
        let again = try await restarting.host.restarted()
        stops.append { await again.stop() }
        await expect("接回来了") { restarting.model.phase == .connected }
        XCTAssertNil(restarting.model.powerCommand, "以后再断就不是重启")
        XCTAssertNil(restarting.model.powerProgress)
    }

    /// 有应用拦着没关成的时候断了网，那台 Mac 还开着，人还得回去处理。
    func testAnOutageBeforeItReallyShutsDownIsStillReconnected() async throws {
        let rig = try await start()
        await more(rig)
        rig.session.send(.power(.shutDown))
        await expect("开始了") { rig.model.powerProgress == .started }
        rig.host.machine.reportPower(.waitingForApps)
        await expect("有应用拦着") { rig.model.powerProgress == .waitingForApps }
        rig.network.isDown = true
        await expect("断线") { rig.isReconnecting }
        rig.network.isDown = false
        await expect("接回来了") { rig.model.phase == .connected }
    }

    // MARK: 日志

    func testEachSessionLeavesOneLineOfNumbers() async throws {
        let rig = try await start()
        var lines: [String] = []
        rig.session.onSummary = { lines.append($0.line(at: Date(timeIntervalSince1970: 0))) }
        await more(rig)
        rig.model.hasPicture = true
        await expect("量过往返") { rig.model.statistics.roundTrip > 0 }
        rig.network.isDown = true
        await expect("断线") { rig.isReconnecting }
        rig.network.isDown = false
        await expect("恢复") { rig.model.phase == .connected }
        XCTAssertEqual(lines, [])
        await rig.session.disconnect()
        await rig.session.disconnect()
        XCTAssertEqual(lines.count, 1)
        XCTAssertNotNil(lines.first?.wholeMatch(of: /19\S+  局域网  首帧 \d+ 毫秒  断线 [1-9] 次  最长 \d+\.\d 秒  往返中位数 \d+\.\d 毫秒  P95 \d+\.\d 毫秒  结束 这边断开的/), lines.first ?? "")

        let never = try await start { $0.isDown = true }
        never.session.onSummary = { lines.append($0.line()) }
        await expect("放弃") { never.ending == .unreachable }
        XCTAssertEqual(lines.count, 1, "没连上过的不算一次")
    }

    private final class Flag: Sendable {
        private let value = Atomic(false)
        var isOn: Bool {
            get { value.load(ordering: .relaxed) }
            set { value.store(newValue, ordering: .relaxed) }
        }
    }

    /// 连上一台照剧本回话、只听得懂第一版的被控机。`answer` 每收到一次开会话的要求调一次，`request` 从 1 数起，返回时挂断。`isSilent` 开着时，实时通道一个包都不发。
    /// - Parameter supported: 这边听得懂的版本。
    private func start(isSilent: Flag = Flag(), speaking supported: ClosedRange<Int> = 1...1, connects: Bool = true,
                       answering answer: @escaping @Sendable (_ request: Int, _ channel: SecureChannel, _ welcome: HostMessage) async throws -> Void) async throws -> RemoteSession {
        let me = try DeviceIdentity.temporary(), host = try DeviceIdentity.temporary(), peers = try PeerStore(url: nil)
        try peers.add(PairedPeer(id: me.id, name: "主控", certificate: me.certificate))
        let secret = RealtimeLink.makeSecret(), link = try RealtimeLink.host(on: XCTUnwrap(SocketAddress(host: "127.0.0.1", port: 0)), secret: secret)
        let listener = try SecureListener.session(port: freePort(), loopbackOnly: true, identity: host.issueConnectionIdentity(validFor: 3_600), peers: peers)
        let requests = Atomic(0), isOver = Atomic(false)
        let port = try await listener.start(onChannel: { channel in
            _ = Task {
                defer { channel.close() }
                guard let opening = try await channel.receive(json: ChannelOpening.self), try await channel.receive(json: ControllerMessage.self) != nil else { return }
                guard opening.version == 1 else {
                    try await channel.send(json: HostMessage.goodbye(.versionMismatch(host: 1)))
                    while try await channel.receive() != nil {}
                    return
                }
                try await answer(requests.add(1, ordering: .relaxed).newValue, channel,
                                 .welcome(HostWelcome(name: "被控", system: "", realtimePort: link.localPort, realtimeSecret: secret, features: [])))
            }
        }, onFailure: { _ in })
        link.start { _ in }
        Thread.detachNewThread {
            while !isOver.load(ordering: .relaxed) {
                if !isSilent.isOn { link.send(.ping(sentAt: LinkClock.now(), latestFrame: FrameID(0), epoch: 0)) }
                usleep(20_000)
            }
        }
        let credential = try me.issueConnectionIdentity(validFor: 3_600), peer = PairedPeer(id: host.id, name: "被控", certificate: host.certificate)
        let session = RemoteSession(model: RemoteSessionModel(id: host.id, hostName: "被控"), path: RemoteSession.Path(connect: { _ in
            try await SecureChannel.connect(to: .hostPort(host: "127.0.0.1", port: XCTUnwrap(NWEndpoint.Port(rawValue: port))), as: credential, host: peer)
        }, version: SpokenVersion(supported: supported)), patience: Self.impatient, onPicture: { _ in })
        stops.append {
            await session.disconnect()
            isOver.store(true, ordering: .relaxed)
            listener.stop()
            link.close()
        }
        session.start()
        if connects { await expect("连上") { session.model.phase == .connected } }
        return session
    }

    /// 人在外面时这边先更新了，那台 Mac 还是旧的。以前直接说「两端版本不一致」，人就被关在门外。
    func testAnOlderHostIsSpokenToInTheVersionItKnows() async throws {
        let session = try await start(speaking: 1...3) { _, channel, welcome in
            try await channel.send(json: welcome)
            while try await channel.receive() != nil {}
        }
        XCTAssertEqual(session.model.phase, .connected)
    }

    func testAHostThatIsTooOldIsNamed() async throws {
        let session = try await start(speaking: 2...3, connects: false) { _, _, _ in }
        await expect("说明要更新哪一台") { session.model.phase == .ended(.byHost(.versionMismatch(host: 1))) }
    }

    /// 要求换会话，那边没回音就断了，过一会儿旧的才收到「被接替」。接替它的是自己，以前却显示成被别人接管，不再重连。
    func testBeingReplacedByOurOwnUnansweredRequestKeepsReconnecting() async throws {
        let requests = Atomic(0), isReplaced = Atomic(false)
        let session = try await start { request, channel, welcome in
            requests.store(request, ordering: .relaxed)
            guard request != 2 else { return isReplaced.store(true, ordering: .relaxed) }
            try await channel.send(json: welcome)
            while !isReplaced.load(ordering: .relaxed) { await pause(10) }
            await pause(request == 1 ? 100 : 5_000)
            try await channel.send(json: HostMessage.goodbye(.takenOver(by: "主控", address: nil, at: .now)))
        }
        session.reconnect()
        await expect("收到被接替以后又开了一次") { requests.load(ordering: .relaxed) == 3 }
        await pause(200)
        XCTAssertEqual(session.model.phase, .connected)
    }

    /// 断流时要求过一次新的，没等到回音，旧的自己恢复了。以前从这以后谁来接管都当成是自己，又去抢回来。
    func testATakeoverLongAfterOurOwnUnansweredRequestIsBelieved() async throws {
        let requests = Atomic(0), isSilent = Flag(), isTaken = Flag()
        let session = try await start(isSilent: isSilent) { request, channel, welcome in
            requests.store(request, ordering: .relaxed)
            guard request == 1 else { return isSilent.isOn = false }
            try await channel.send(json: welcome)
            while !isTaken.isOn { await pause(10) }
            try await channel.send(json: HostMessage.goodbye(.takenOver(by: "笔记本", address: nil, at: .now)))
            while try await channel.receive() != nil {}
        }
        isSilent.isOn = true
        await expect("断流时要求过新的") { requests.load(ordering: .relaxed) > 1 }
        await expect("旧的恢复了") { session.model.phase == .connected }
        await pause(900)
        let before = requests.load(ordering: .relaxed)
        isTaken.isOn = true
        await expect("知道是被别人接管") { if case .ended(.byHost(.takenOver)) = session.model.phase { true } else { false } }
        XCTAssertEqual(requests.load(ordering: .relaxed), before, "又去抢了")
    }

    /// 以前说完「再见」就挂断。那边要是正好在发东西，系统会把它还没读到的这一句一起丢掉，当成断线，过三十多秒才锁屏。
    func testGoodbyeIsHeardByAHostThatIsBusyTalking() async throws {
        let isHeard = Atomic(false)
        let session = try await start { _, channel, welcome in
            try await channel.send(json: welcome)
            try await keepTalking(for: 300) { try await channel.send(json: HostMessage.inputSource(name: "ABC")) }
            isHeard.store(try await channel.receive(json: ControllerMessage.self) == .goodbye, ordering: .relaxed)
        }
        let leaving = ContinuousClock.now
        let farewell = Task { await session.disconnect() }
        await expect("界面马上就变") { session.model.phase == .ended(.disconnected) }
        XCTAssertLessThan(ContinuousClock.now - leaving, .milliseconds(150))
        await farewell.value
        await expect("听到再见") { isHeard.load(ordering: .relaxed) }
    }

    /// 同上，说在一条还没等到欢迎的新通道上：被控端正忙着收尾上一次的，一连串消息都排在后面。
    func testGoodbyeOnAnUnansweredRequestIsHeardByAHostThatIsBusyTalking() async throws {
        let isAsked = Atomic(false), isHeard = Atomic(false)
        let session = try await start { request, channel, welcome in
            guard request == 2 else {
                try await channel.send(json: welcome)
                return await pause(5_000)
            }
            isAsked.store(true, ordering: .relaxed)
            await pause(100)
            try await channel.send(json: welcome)
            try await keepTalking(for: 200) { try await channel.send(json: HostMessage.inputSource(name: "ABC")) }
            isHeard.store(try await channel.receive(json: ControllerMessage.self) == .goodbye, ordering: .relaxed)
        }
        session.reconnect()
        await expect("要求换一次") { isAsked.load(ordering: .relaxed) }
        await session.disconnect()
        await expect("听到再见") { isHeard.load(ordering: .relaxed) }
    }

    /// 没开成的那次要挂断，不然那边以为会话还在，要等断线超时才锁屏。
    func testARequestThatComesToNothingIsHungUp() async throws {
        let isHungUp = Atomic(false)
        let session = try await start { request, channel, welcome in
            guard request > 1 else {
                try await channel.send(json: welcome)
                return await pause(5_000)
            }
            try await channel.send(json: HostMessage.inputSource(name: "ABC"))
            while try await channel.receive() != nil {}
            isHungUp.store(true, ordering: .relaxed)
        }
        session.reconnect()
        await expect("挂断") { isHungUp.load(ordering: .relaxed) }
    }

    func testAnUnpairedControllerIsToldSo() async throws {
        let rig = try await start(trusted: false)
        await expect("被拒") { rig.ending == .refused }
    }

    func testAnUnreachableHostIsReportedAfterAWhile() async throws {
        let rig = try await start { $0.isDown = true }
        await pause(300)
        XCTAssertEqual(rig.model.phase, .connecting, "先多试一会儿：第一次连接时人可能还在点授权框")
        await expect("说明连不上") { rig.ending == .unreachable }
        XCTAssertGreaterThan(rig.network.attempts, 2)
        rig.network.isDown = false
        rig.session.start()
        await more(rig)
    }

    func testANetworkThatDropsOnlyRealtimePacketsIsNamed() async throws {
        let rig = try await start { $0.blockRealtime() }
        await expect("说明是 UDP 被挡") { rig.ending == .realtimeBlocked }
    }

    func testChangingTheRequestReachesTheHost() async throws {
        let rig = try await start()
        rig.model.perform = { action in if case .show(let request) = action { rig.session.send(.show(request)) } }
        await more(rig)
        rig.model.request.mutesHost = true
        await expect("静音") { rig.host.machine.now.isMuted }
        rig.model.request.isWatching = false
        await expect("停采集") { rig.host.machine.now.captureTarget == nil }
        await pause(700)
        XCTAssertEqual(rig.model.phase, .connected, "没有画面不等于断线")
    }

    /// 重连时换掉旧连接，它的收包回调可能还在路上。以前那里用 `unowned`，读到已经销毁的连接，整个应用会崩。
    func testDroppingAConnectionWhilePacketsAreStillArriving() throws {
        let loopback = try XCTUnwrap(SocketAddress(host: "127.0.0.1", port: 0))
        for _ in 0..<60 {
            let secret = RealtimeLink.makeSecret(), host = try RealtimeLink.host(on: loopback, secret: secret), heard = Atomic(false), isOver = Atomic(false)
            host.start { _ in heard.store(true, ordering: .relaxed) }
            let address = try XCTUnwrap(SocketAddress(host: "127.0.0.1", port: host.localPort))
            var connection: RemoteSession.Connection? = try .init(channel: SecureChannel(connection: NWConnection(host: "127.0.0.1", port: 9, using: .tcp)),
                                                                  link: RealtimeLink.controller(to: address, secret: secret), isLocal: true, onPicture: { _ in }, onSound: { _, _ in })
            connection?.start()
            let deadline = Date(timeIntervalSinceNow: 2)
            while !heard.load(ordering: .relaxed), Date() < deadline { usleep(500) }
            Thread.detachNewThread { while !isOver.load(ordering: .relaxed) { host.send([RealtimeKind.pong.rawValue]) } }
            usleep(2_000)
            connection?.close()
            connection = nil
            usleep(1_000)
            isOver.store(true, ordering: .relaxed)
            host.close()
        }
    }
}

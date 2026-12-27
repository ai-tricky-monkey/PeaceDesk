import AppKit
import PeaceDeskControlKit
import PeaceDeskCore
@testable import PeaceDeskHostKit
@testable import PeaceDeskLink
@testable import PeaceDeskShare
import PeaceDeskTestKit
import Foundation
import Network
import Synchronization
import XCTest

/// 被控端的会话规则。只走 127.0.0.1，画面是合成的，键鼠和锁屏由替身接住。
final class HostServerTests: XCTestCase {
    private var stops: [@Sendable () async -> Void] = []

    override func tearDown() async throws {
        for stop in stops { await stop() }
        stops = []
    }

    // MARK: 工具

    typealias Host = LoopbackHost

    func startHost(trusting controllers: [DeviceIdentity], machine: FakeHostMachine = FakeHostMachine(), unfinished: Bool = false) async throws -> Host {
        let host = try await LoopbackHost.start(trusting: controllers, machine: machine, unfinished: unfinished)
        stops.append { await host.stop() }
        return host
    }

    /// 最简单的主控端：连上、收消息、解码画面、发键鼠。
    final class Controller: Sendable {
        let channel: SecureChannel
        private struct State {
            var messages: [HostMessage] = [], isClosed = false, pictures = 0
            var link: RealtimeLink?, receiver: VideoReceiver?, input: InputSender?
        }
        private let state = Mutex(State())

        init(_ channel: SecureChannel, request: StreamRequest, version: Int, isAutomatic: Bool?) async throws {
            self.channel = channel
            try await channel.send(json: ChannelOpening(purpose: .session, version: version, isAutomatic: isAutomatic))
            try await channel.send(json: ControllerMessage.show(request))
            Task { [self] in
                while let message = try? await channel.receive(json: HostMessage.self) {
                    if case .welcome(let welcome) = message { open(welcome) }
                    state.withLock { $0.messages.append(message) }
                }
                state.withLock { $0.isClosed = true }
            }
        }

        private func open(_ welcome: HostWelcome) {
            guard let address = channel.remoteAddress(port: welcome.realtimePort), let link = try? RealtimeLink.controller(to: address, secret: welcome.realtimeSecret) else { return }
            let receiver = VideoReceiver(link: link, isLocal: true) { [weak self] _ in self?.state.withLock { $0.pictures += 1 } }
            let input = InputSender(link: link)
            link.start { if !receiver.handle($0) { input.handle($0) } }
            state.withLock { ($0.link, $0.receiver, $0.input) = (link, receiver, input) }
        }

        var messages: [HostMessage] { state.withLock { $0.messages } }
        var pictures: Int { state.withLock { $0.pictures } }
        var isClosed: Bool { state.withLock { $0.isClosed } }
        var input: InputSender? { state.withLock { $0.input } }
        var abilities: Set<HostAbility>? { messages.lazy.compactMap { if case .welcome(let welcome) = $0 { welcome.abilities } else { nil } }.first }
        var ending: SessionEnding? { messages.lazy.compactMap { if case .goodbye(let ending) = $0 { ending } else { nil } }.first }
        var problems: [HostProblem] { messages.lazy.reversed().compactMap { if case .problems(let list) = $0 { list } else { nil } }.first ?? [] }
        var showing: UInt32? { everShown.last ?? nil }
        /// 先后给看过哪几块。
        var everShown: [UInt32?] {
            messages.reduce(into: []) { shown, message in if case .displays(_, let showing) = message, shown.last != .some(showing) { shown.append(showing) } }
        }

        func send(_ message: ControllerMessage) async throws { try await channel.send(json: message) }

        /// 像断网一样消失：不告别，实时通道也不再出声。
        func vanish() {
            let (link, receiver, input) = state.withLock { ($0.link, $0.receiver, $0.input) }
            receiver?.stop()
            input?.stop()
            link?.close()
        }

        func leave() {
            vanish()
            channel.close()
        }
    }

    /// - Parameter port: 停止又恢复接受连接以后，端口和开始时的不一样。
    func connect(_ identity: DeviceIdentity, to host: Host, port: UInt16? = nil, request: StreamRequest = StreamRequest(), version: Int = SessionProtocol.version,
                         isAutomatic: Bool? = nil) async throws -> Controller {
        let channel = try await SecureChannel.connect(to: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port ?? host.port)!), as: identity.issueConnectionIdentity(validFor: 3_600), host: host.peer)
        let controller = try await Controller(channel, request: request, version: version, isAutomatic: isAutomatic)
        stops.insert({ controller.leave() }, at: 0)
        return controller
    }

    // MARK: 连接

    func testConnectingShowsThePictureAndTheStateOfTheHost() async throws {
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me]), controller = try await connect(me, to: host)
        await expect("画面") { controller.pictures > 20 }
        XCTAssertEqual(controller.showing, 1)
        XCTAssertTrue(controller.messages.contains(.screen(.unlocked)))
        await expect("终端信息") { controller.messages.contains { if case .terminal(let access) = $0 { !access.isKeyAuthorized } else { false } } }
        await expect("统计") { controller.messages.contains { if case .statistics(let numbers) = $0 { numbers.encodedFrames > 20 && numbers.width == 640 } else { false } } }
        XCTAssertEqual(host.status.controller?.name, "主控 1")
        XCTAssertTrue(host.machine.now.isDisplayKeptAwake)
    }

    func testAnotherVersionIsToldToUpdateAndGetsNoPicture() async throws {
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me])
        let controller = try await connect(me, to: host, version: SessionProtocol.version + 1)
        await expect("说明版本") { controller.ending == .versionMismatch(host: SessionProtocol.version) }
        await expect("断开") { controller.isClosed }
        XCTAssertNil(host.status.controller)
        XCTAssertNil(host.machine.now.captureTarget)
    }

    /// 说完就挂断的话，主控端正好在发东西时听不到，会一遍遍重连。
    func testAnotherVersionIsExplainedToAControllerThatIsBusyTalking() async throws {
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me])
        let channel = try await SecureChannel.connect(to: host.endpoint, as: me.issueConnectionIdentity(validFor: 3_600), host: host.peer)
        defer { channel.close() }
        try await channel.send(json: ChannelOpening(purpose: .session, version: SessionProtocol.version + 1))
        await keepTalking(for: 100) { try? await channel.send(json: ControllerMessage.show(StreamRequest())) }
        guard case .goodbye(let reason)? = try? await channel.receive(json: HostMessage.self) else { return XCTFail("没听到原因") }
        XCTAssertEqual(reason, .versionMismatch(host: SessionProtocol.version))
    }

    /// 以前说完原因就挂断。主控端要是正好在发东西，系统会把它还没读到的这一句一起丢掉，它当成断线，自己又连回来。
    func testTheReasonForEndingIsHeardByAControllerThatIsBusyTalking() async throws {
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me])
        let channel = try await SecureChannel.connect(to: host.endpoint, as: me.issueConnectionIdentity(validFor: 3_600), host: host.peer)
        defer { channel.close() }
        try await channel.send(json: ChannelOpening(purpose: .session))
        try await channel.send(json: ControllerMessage.show(StreamRequest()))
        await expect("开始控制") { host.status.controller != nil }
        await host.server.disconnectController()
        await keepTalking(for: 100) { try? await channel.send(json: ControllerMessage.switchInputSource) }
        var ending: SessionEnding?
        while ending == nil, let message = try? await channel.receive(json: HostMessage.self) { if case .goodbye(let reason) = message { ending = reason } }
        XCTAssertEqual(ending, .stoppedAtHost)
    }

    /// 主控端会用普通的 TCP 连一下端口，看这台在不在，连上就挂断。以前这也记成一次「未通过认证的连接」。
    func testCheckingThatThePortAnswersDisturbsNothing() async throws {
        let me = try DeviceIdentity.temporary(), stranger = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me]), controller = try await connect(me, to: host)
        await expect("画面") { controller.pictures > 0 }
        let wakes = host.machine.now.wakes
        for _ in 0..<40 {
            let probe = NWConnection(to: host.endpoint, using: .tcp)
            await withCheckedContinuation { answered in
                probe.stateUpdateHandler = { if case .ready = $0 { answered.resume() } }
                probe.start(queue: .global())
            }
            probe.cancel()
        }
        let pictures = controller.pictures
        await expect("画面没断") { controller.pictures > pictures + 5 }
        XCTAssertNil(controller.ending)
        XCTAssertEqual(host.machine.now.wakes, wakes)
        XCTAssertEqual(host.machine.now.locks, 0)

        _ = try? await connect(stranger, to: host)
        await pause(300)
        await host.server.shutDown()
        XCTAssertEqual(host.log.components(separatedBy: "未通过认证的连接").count - 1, 1, "没配对的还是要记")
        XCTAssertTrue(host.log.contains("次数 1\n"), "试探的不算")
    }

    // MARK: 断开和锁屏

    func testLeavingOnPurposeLocksTheScreenAtOnce() async throws {
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me]), controller = try await connect(me, to: host)
        await expect("画面") { controller.pictures > 0 }
        try await controller.send(.goodbye)
        await expect("锁屏", within: 0.6) { host.machine.now.locks == 1 }
        // 先锁屏，别的随后。
        await expect("收拾干净") {
            host.machine.now.captureTarget == nil && !host.machine.now.isDisplayKeptAwake && !FileManager.default.fileExists(atPath: host.folder.appending(path: "session").path)
        }
    }

    func testLosingTheConnectionReleasesKeysAndLocksOnlyAfterTheGracePeriod() async throws {
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me]), controller = try await connect(me, to: host)
        await expect("画面") { controller.pictures > 0 }
        controller.input?.send(.key(code: 13, isDown: true, isRepeat: false, flags: []))
        await expect("按下 W") { !host.machine.now.events.isEmpty }
        controller.vanish()
        await expect("抬起 W", within: 1) { host.machine.now.events.last == .key(code: 13, isDown: false, isRepeat: false, flags: []) }
        XCTAssertEqual(host.machine.now.locks, 0, "刚断线就锁屏，网络抖一下就要重新输密码")
        await expect("锁屏", within: 3) { host.machine.now.locks == 1 }
        await expect("会话结束") { host.status.controller == nil }
        await pause(300)
        XCTAssertEqual(host.machine.now.locks, 1)
    }

    /// 收尾要十几毫秒，这时到的按键如果还注入，就没有人再替它抬起来。
    func testKeysArrivingWhileTheSessionEndsAreNotLeftDown() async throws {
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me]), controller = try await connect(me, to: host)
        await expect("画面") { controller.pictures > 0 }
        let typing = Task.detached {
            for stroke in 0... {
                guard !Task.isCancelled else { return }
                controller.input?.send(.key(code: UInt16(stroke % 50), isDown: true, isRepeat: false, flags: []))
                usleep(100)
            }
        }
        await expect("在打字") { host.machine.now.events.count > 20 }
        await host.server.disconnectController()
        await pause(100)
        typing.cancel()
        var held = HeldInputs()
        for event in host.machine.now.events { _ = held.apply(event) }
        XCTAssertEqual(held.keys, [])
    }

    func testComingBackInTimeKeepsTheScreenUnlocked() async throws {
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me]), first = try await connect(me, to: host)
        await expect("画面") { first.pictures > 0 }
        first.vanish()
        await pause(700)
        let second = try await connect(me, to: host)
        await expect("重连后的画面") { second.pictures > 0 }
        await pause(1_500)
        XCTAssertEqual(host.machine.now.locks, 0)
        XCTAssertNotNil(host.status.controller)
    }

    /// 连着的时候合上盖子，过很久才打开。那三十秒早就过了，桌面不该再敞着等一遍。
    func testTimeSpentAsleepCountsTowardsLocking() async throws {
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me]), controller = try await connect(me, to: host)
        await expect("画面") { controller.pictures > 0 }
        controller.vanish()
        // 最后一个包可能还在路上。在睡过去以后才收到的话，就要重新等过。
        await pause(100)
        host.machine.arrange { $0.sleptFor = 3_600_000_000 }
        await expect("一醒来就锁", within: 0.4) { host.machine.now.locks == 1 }
        await expect("会话结束") { host.status.controller == nil }
    }

    func testDisconnectingAtTheHostLocksOnlyWhenTheRemoteHandDidIt() async throws {
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me]), first = try await connect(me, to: host)
        await expect("画面") { first.pictures > 0 }
        await host.server.disconnectController()
        await expect("告诉主控端") { first.ending == .stoppedAtHost }
        XCTAssertEqual(host.machine.now.locks, 0, "坐在机器前的人点的，不该把他锁在外面")

        let second = try await connect(me, to: host)
        await expect("画面") { second.pictures > 0 }
        // 远端的人用鼠标点了被控机菜单里的「断开」。
        second.input?.send(.button(0, isDown: true, clickCount: 1, at: PointerPosition(sequence: 1, x: 0.9, y: 0), flags: []))
        await expect("点击") { !host.machine.now.events.isEmpty }
        XCTAssertTrue(host.machine.now.isSystemKeptAwake, "睡着了就连不上")
        await host.server.stopAccepting()
        XCTAssertEqual(host.machine.now.locks, 1, "人已经走了，桌面不能敞着")
        XCTAssertFalse(host.machine.now.isSystemKeptAwake, "不让人连了，没有理由不让它睡")
        do {
            _ = try await connect(me, to: host)
            XCTFail("停止之后不该还能连上")
        } catch {}
    }

    /// 坐在那台 Mac 前的人点了断开，是他要用了。以前虚拟屏照断线那样再留一分钟，菜单栏和窗口都在它上面，他对着一块空桌面，以为东西没了。
    func testDisconnectingAtTheHostGivesTheDesktopBackAtOnce() async throws {
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me]), machine = host.machine
        let request = StreamRequest(virtualDisplay: VirtualDisplayShape(width: 800, height: 500, scale: 1))
        let first = try await connect(me, to: host, request: request)
        await expect("虚拟屏") { first.showing == FakeHostMachine.virtualDisplayID && first.pictures > 0 }
        await host.server.disconnectController()
        XCTAssertNil(machine.now.virtualDisplay)
        XCTAssertEqual(machine.now.displays.map(\.id), [1])

        // 点断开的是远处的人，跟前没有人等着用。
        let second = try await connect(me, to: host, request: request)
        await expect("虚拟屏") { second.showing == FakeHostMachine.virtualDisplayID && second.pictures > 0 }
        second.input?.send(.button(0, isDown: true, clickCount: 1, at: PointerPosition(sequence: 1, x: 0.9, y: 0), flags: []))
        await expect("点击") { !machine.now.events.isEmpty }
        await host.server.disconnectController()
        XCTAssertNotNil(machine.now.virtualDisplay)
        XCTAssertTrue(machine.now.isVirtualDisplayRemovalPlanned)
    }

    /// 没接显示器的，撤了就一块屏都没有了。
    func testDisconnectingAtTheHostKeepsItsOnlyDisplay() async throws {
        let machine = FakeHostMachine()
        machine.setDisplays([])
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me], machine: machine), controller = try await connect(me, to: host)
        await expect("自动补一块") { controller.showing == FakeHostMachine.virtualDisplayID }
        await host.server.disconnectController()
        XCTAssertNotNil(machine.now.virtualDisplay)
    }

    func testQuittingLocksBecauseNobodyIsLeftToControlIt() async throws {
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me]), controller = try await connect(me, to: host)
        await expect("画面") { controller.pictures > 0 }
        await host.server.shutDown()
        await expect("告诉主控端会回来") { controller.ending == .hostQuit }
        XCTAssertEqual(host.machine.now.locks, 1)
    }

    /// 停止接受连接要等会话收尾。这当中又点了恢复，就不能再放系统去睡。
    func testResumingBeforeStoppingHasFinishedKeepsTheMacAwake() async throws {
        let me = try DeviceIdentity.temporary(), machine = FakeHostMachine()
        machine.arrange { $0.unmutingTakes = .milliseconds(300) }
        let host = try await startHost(trusting: [me], machine: machine), server = host.server
        _ = try await connect(me, to: host, request: StreamRequest(mutesHost: true))
        await expect("静音") { machine.now.isMuted }
        async let stopped: Void = server.stopAccepting()
        await expect("正在停") { !host.status.isAccepting }
        await server.startAccepting()
        await stopped
        XCTAssertTrue(host.status.isAccepting)
        XCTAssertTrue(machine.now.isSystemKeptAwake, "还在接受连接，睡着了就连不上")
    }

    /// 接替的一方还没开始，前一方又因为「有人接着控制」没有锁屏。
    func testQuittingDuringATakeoverStillLocks() async throws {
        let me = try DeviceIdentity.temporary(), machine = FakeHostMachine()
        machine.arrange { $0.unmutingTakes = .milliseconds(400) }
        let host = try await startHost(trusting: [me], machine: machine), first = try await connect(me, to: host, request: StreamRequest(mutesHost: true))
        await expect("静音") { machine.now.isMuted }
        let second = try await connect(me, to: host)
        await expect("第一条正在收尾") { first.ending != nil }
        await host.server.shutDown()
        XCTAssertEqual(machine.now.locks, 1, "被控端退出了，桌面不能敞着")
        XCTAssertNil(host.status.controller)
        await expect("挂断") { second.isClosed }
        XCTAssertNil(second.ending, "应用重启完它还要自己连回来，不能说成有人断开了它")
    }

    /// 刚断开、屏还没锁完，被控端就退出了。
    func testQuittingWhileTheScreenIsBeingLockedWaitsForTheLock() async throws {
        let machine = FakeHostMachine()
        machine.arrange { $0.lockingTakes = .milliseconds(600) }
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me], machine: machine), controller = try await connect(me, to: host)
        await expect("画面") { controller.pictures > 0 }
        try await controller.send(.goodbye)
        await expect("断开了") { host.status.controller == nil }
        XCTAssertEqual(machine.now.locks, 0, "还没锁好")
        await host.server.shutDown()
        XCTAssertEqual(machine.now.locks, 1, "被控端退出了，桌面不能敞着")
    }

    func testAnUnfinishedSessionLocksAtTheNextStart() async throws {
        let host = try await startHost(trusting: [], unfinished: true)
        XCTAssertEqual(host.machine.now.locks, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: host.folder.appending(path: "session").path))
    }

    func testAFailedLockIsNotForgotten() async throws {
        let machine = FakeHostMachine()
        machine.arrange { $0.canLock = false }
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me], machine: machine), first = try await connect(me, to: host)
        await expect("画面") { first.pictures > 0 }
        try await first.send(.goodbye)
        await expect("被控端显示问题") { host.status.problems == [.lockFailed] }
        XCTAssertTrue(FileManager.default.fileExists(atPath: host.folder.appending(path: "session").path), "没锁上就要留着标记，重启后再锁")
        let second = try await connect(me, to: host)
        await expect("主控端也看到") { second.problems.contains(.lockFailed) }
    }

    /// 看到提醒后自己把屏锁上了，提醒就该消失，下次启动也不用再补锁。
    func testLockingByHandSettlesAFailedLock() async throws {
        let machine = FakeHostMachine()
        machine.arrange { $0.canLock = false }
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me], machine: machine), controller = try await connect(me, to: host)
        await expect("画面") { controller.pictures > 0 }
        try await controller.send(.goodbye)
        await expect("没锁上") { host.status.problems == [.lockFailed] }
        let next = try await connect(me, to: host)
        await expect("连上的人也看到") { next.problems == [.lockFailed] }
        machine.setScreen(.locked)
        await expect("锁上了") { next.problems.isEmpty }
        next.leave()
        await expect("之后不再提醒") { host.status.controller == nil && host.status.problems.isEmpty }
    }

    // MARK: 谁在控制

    func testAnotherDeviceTakesOverAndTheFirstLearnsWhy() async throws {
        let one = try DeviceIdentity.temporary(), two = try DeviceIdentity.temporary()
        let host = try await startHost(trusting: [one, two]), first = try await connect(one, to: host)
        await expect("画面") { first.pictures > 0 }
        let second = try await connect(two, to: host)
        await expect("第二台的画面") { second.pictures > 0 }
        await expect("第一台知道原因") { if case .takenOver(by: "主控 2", address: "127.0.0.1", at: _)? = first.ending { true } else { false } }
        first.input?.send(.key(code: 0, isDown: true, isRepeat: false, flags: []))
        await pause(300)
        XCTAssertTrue(host.machine.now.events.isEmpty, "被接替的一方不该还能打字")
        XCTAssertEqual(host.machine.now.locks, 0)
        XCTAssertEqual(host.status.controller?.name, "主控 2")
    }

    /// 自己连回来的没有人在跟前，不能把正在用的那台踢掉。
    func testAControllerThatReturnsByItselfLearnsWhoIsInControl() async throws {
        let one = try DeviceIdentity.temporary(), two = try DeviceIdentity.temporary()
        let host = try await startHost(trusting: [one, two]), first = try await connect(one, to: host)
        await expect("画面") { first.pictures > 0 }
        let second = try await connect(two, to: host, isAutomatic: true)
        await expect("知道谁在用") { if case .takenOver(by: "主控 1", address: "127.0.0.1", at: _)? = second.ending { true } else { false } }
        await expect("断开") { second.isClosed }
        XCTAssertNil(first.ending)
        XCTAssertEqual(host.status.controller?.name, "主控 1")
    }

    /// 另一台自己也断着网，或者已经点了断开、正在收尾，就没有人在控制。说成被它接管，自己连回来的那台就停下不试了。
    func testAControllerThatReturnsByItselfWaitsForOneThatIsGone() async throws {
        let one = try DeviceIdentity.temporary(), two = try DeviceIdentity.temporary(), machine = FakeHostMachine()
        machine.arrange { $0.unmutingTakes = .milliseconds(600) }
        let host = try await startHost(trusting: [one, two], machine: machine), leaving = try await connect(one, to: host, request: StreamRequest(mutesHost: true))
        await expect("静音") { machine.now.isMuted }
        try await leaving.send(.goodbye)
        await expect("正在收尾") { !machine.now.isDisplayKeptAwake }
        let early = try await connect(two, to: host, isAutomatic: true)
        await expect("先不答应") { early.isClosed }
        XCTAssertNil(early.ending)

        await expect("走了") { host.status.controller == nil }
        let lost = try await connect(one, to: host)
        await expect("画面") { lost.pictures > 0 }
        lost.vanish()
        await pause(800)
        let waiting = try await connect(two, to: host, isAutomatic: true)
        await expect("先不答应") { waiting.isClosed }
        XCTAssertNil(waiting.ending)
        XCTAssertEqual(host.status.controller?.name, "主控 1", "它可能还会回来")
        await expect("不等它了") { host.status.controller == nil }
        let returned = try await connect(two, to: host, isAutomatic: true)
        await expect("没有人了，就让它连回来") { returned.pictures > 0 }
    }

    /// 坐在这边的人点断开时，那台正断着网，没听到。以前它的网络一恢复，就自己又控制起来。
    func testADismissedControllerReturnsOnlyWhenAsked() async throws {
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me]), first = try await connect(me, to: host)
        await expect("画面") { first.pictures > 0 }
        first.leave()
        await host.server.disconnectController()
        let alone = try await connect(me, to: host, isAutomatic: true)
        await expect("知道是这边断开的") { alone.ending == .stoppedAtHost }
        await expect("挂断") { alone.isClosed }
        XCTAssertNil(host.status.controller)
        let asked = try await connect(me, to: host)
        await expect("人点的还能再连") { asked.pictures > 0 }
        asked.leave()
        let returned = try await connect(me, to: host, isAutomatic: true)
        await expect("之后断了线，照样自己连回来") { returned.pictures > 0 }
    }

    /// 正在换新会话的时候点了「断开」或「停止」。以前新的那条照样开始，或者只是被挂断：那台一直写着正在重连，这边一恢复接受连接，它又自己控制起来。
    func testDisconnectingWhileAControllerRenewsItsSessionTellsIt() async throws {
        for stopsAccepting in [false, true] {
            let me = try DeviceIdentity.temporary(), machine = FakeHostMachine()
            machine.arrange { $0.unmutingTakes = .milliseconds(400) }
            let host = try await startHost(trusting: [me], machine: machine), first = try await connect(me, to: host, request: StreamRequest(mutesHost: true))
            await expect("静音") { machine.now.isMuted }
            let renewed = try await connect(me, to: host)
            await expect("第一条正在收尾") { first.ending != nil }
            guard stopsAccepting else {
                await host.server.disconnectController()
                await expect("知道是这边断开的") { renewed.ending == .stoppedAtHost }
                XCTAssertNil(host.status.controller)
                continue
            }
            let queued = try await connect(me, to: host)
            await host.server.stopAccepting()
            await expect("知道是这边停掉的") { renewed.ending == .stoppedAtHost && queued.ending == .stoppedAtHost }
            XCTAssertNil(host.status.controller)
            let port = await host.server.startAccepting(), alone = try await connect(me, to: host, port: port, isAutomatic: true)
            await expect("恢复以后也要等人来点") { alone.ending == .stoppedAtHost }
            XCTAssertNil(host.status.controller)
        }
    }

    func testARemovedDeviceIsCutOffAndCannotReturn() async throws {
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me]), controller = try await connect(me, to: host)
        await expect("画面") { controller.pictures > 0 }
        try await controller.send(.authorizeTerminal(publicKey: "ssh-ed25519 BBBB"))
        await expect("终端钥匙") { host.machine.now.terminalKeys[me.id] != nil }
        try await host.server.removeDevice(me.id)
        await expect("告诉它原因") { controller.ending == .unpaired }
        XCTAssertNil(host.machine.now.terminalKeys[me.id])
        XCTAssertEqual(host.machine.now.locks, 1)
        do {
            _ = try await connect(me, to: host)
            XCTFail("取消配对后不该还能连上")
        } catch { XCTAssertEqual(error as? LinkError, .refused("没有配对，或者那台 Mac 取消了配对")) }
        let log = { () -> String in
            (try? String(contentsOf: host.folder.appending(path: "log"), encoding: .utf8)) ?? ""
        }
        await expect("日志") { log().contains("取消配对") }
    }

    /// 迟到的授权会把钥匙写回去：从此能登录终端，配对名单上却看不到它。
    func testUnpairingWhileTheTerminalIsBeingAuthorizedLeavesNoKeyBehind() async throws {
        let machine = FakeHostMachine()
        // 比会话收尾愿意等的一秒还久。
        machine.arrange { $0.authorizingTakes = .milliseconds(1_300) }
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me], machine: machine), controller = try await connect(me, to: host)
        try await controller.send(.authorizeTerminal(publicKey: "ssh-ed25519 BBBB"))
        await expect("正在授权") { machine.now.authorizationsBegun == 1 }
        try await host.server.removeDevice(me.id)
        await pause(500)
        XCTAssertNil(machine.now.terminalKeys[me.id])
    }

    /// 接替要等前一个收完尾，这当中它自己也可能被取消配对。
    func testADeviceUnpairedWhileTakingOverGetsNothingAndTheScreenIsLocked() async throws {
        let one = try DeviceIdentity.temporary(), two = try DeviceIdentity.temporary(), machine = FakeHostMachine()
        machine.arrange { $0.unmutingTakes = .milliseconds(400) }
        let host = try await startHost(trusting: [one, two], machine: machine), first = try await connect(one, to: host, request: StreamRequest(mutesHost: true))
        await expect("静音") { machine.now.isMuted }
        let second = try await connect(two, to: host)
        await expect("第一台被接替") { first.ending != nil }
        try await host.server.removeDevice(two.id)
        await expect("第二台被断开") { second.isClosed }
        XCTAssertTrue(second.messages.isEmpty)
        XCTAssertNil(host.status.controller)
        await expect("没有人接着控制，桌面不能敞着") { machine.now.locks == 1 }
    }

    func testClipboardAndFilesOnlyWorkDuringASession() async throws {
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me]), port = NWEndpoint.Port(rawValue: host.port)!
        func open(_ purpose: ChannelOpening.Purpose) async throws -> SecureChannel {
            let channel = try await SecureChannel.connect(to: .hostPort(host: "127.0.0.1", port: port), as: me.issueConnectionIdentity(validFor: 3_600), host: host.peer)
            try await channel.send(json: ChannelOpening(purpose: purpose))
            return channel
        }
        let early = try await open(.files)
        let answer = try? await early.receive()
        XCTAssertNil(answer, "没有会话时直接关掉")
        XCTAssertEqual(host.machine.now.fileChannels, 0)

        let controller = try await connect(me, to: host)
        await expect("画面") { controller.pictures > 0 }
        let files = try await open(.files), oldClipboard = try await open(.clipboard(toHost: true, toController: false))
        await expect("两条通道") { host.machine.now.fileChannels == 1 && host.machine.now.clipboardChannels == 1 }
        XCTAssertEqual(host.machine.now.clipboardDirections, ClipboardDirections(sendsLocalChanges: false, appliesRemoteChanges: true), "没打开的方向，被控端不发")
        let clipboard = try await open(.clipboard(toHost: true, toController: true))
        let replaced = try? await oldClipboard.receive()
        XCTAssertNil(replaced, "重连后只留最新的剪贴板通道")
        await expect("只剩一条剪贴板") { host.machine.now.clipboardChannels == 1 && host.machine.now.clipboardDirections?.sendsLocalChanges == true }
        try await controller.send(.goodbye)
        await expect("随会话一起结束") { host.machine.now.fileChannels == 0 && host.machine.now.clipboardChannels == 0 }
        files.close()
        clipboard.close()
    }

    /// 断开后锁屏最多要六秒，这当中又连回来的，不能被上一次的收尾波及。
    func testReconnectingWhileTheScreenIsBeingLockedKeepsTheNewSession() async throws {
        let machine = FakeHostMachine()
        machine.arrange { $0.lockingTakes = .milliseconds(600) }
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me], machine: machine), first = try await connect(me, to: host)
        await expect("画面") { first.pictures > 0 }
        try await first.send(.goodbye)
        await expect("断开了") { host.status.controller == nil }
        let second = try await connect(me, to: host)
        await expect("又连上了") { second.pictures > 0 }
        let files = try await SecureChannel.connect(to: host.endpoint, as: me.issueConnectionIdentity(validFor: 3_600), host: host.peer)
        try await files.send(json: ChannelOpening(purpose: .files))
        await expect("文件通道") { machine.now.fileChannels == 1 }
        XCTAssertEqual(machine.now.locks, 0, "还没锁好")
        await expect("锁上了") { machine.now.locks == 1 }
        await pause(100)
        XCTAssertEqual(machine.now.fileChannels, 1, "这是新会话的")
        XCTAssertTrue(FileManager.default.fileExists(atPath: host.folder.appending(path: "session").path), "标记没了，这次会话中途崩溃就没人补锁")
        files.close()
    }

    /// 声音服务卡死时，恢复音量那一步永远不返回。
    func testAStuckSoundServiceDoesNotKeepTheNextOneOut() async throws {
        let machine = FakeHostMachine()
        machine.arrange { $0.unmutingTakes = .seconds(60) }
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me], machine: machine), first = try await connect(me, to: host, request: StreamRequest(mutesHost: true))
        await expect("静音") { machine.now.isMuted }
        try await first.send(.goodbye)
        await expect("锁屏") { machine.now.locks == 1 }
        let second = try await connect(me, to: host)
        await expect("下一次照样能连") { second.pictures > 0 }
        XCTAssertEqual(machine.now.relaunches, 0)
    }

    /// 系统的编码器卡死过两分钟。那时画面没有了，松键和锁屏还得照常：会话跟着它一起停下的话，人走开以后桌面会敞着两分钟。
    func testAStuckEncoderIsReportedAndDoesNotHoldUpTheLock() async throws {
        let machine = FakeHostMachine(), me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me], machine: machine), controller = try await connect(me, to: host)
        await expect("画面") { controller.pictures > 0 }
        controller.input?.send(.key(code: 13, isDown: true, isRepeat: false, flags: []))
        await expect("按下 W") { !machine.now.events.isEmpty }
        machine.arrange { $0.encoderHangs = true }
        defer { machine.arrange { $0.encoderHangs = false } }
        await expect("告诉对方压缩不了画面") { controller.problems == [.encoderFailed] }
        controller.vanish()
        await expect("抬起 W", within: 1) { machine.now.events.last == .key(code: 13, isDown: false, isRepeat: false, flags: []) }
        await expect("锁屏", within: 3) { machine.now.locks == 1 }
    }

    func testAStuckEncoderIsLeftBehindWithItsSession() async throws {
        let machine = FakeHostMachine(), me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me], machine: machine), first = try await connect(me, to: host)
        await expect("画面") { first.pictures > 0 }
        machine.arrange { $0.encoderHangs = true }
        defer { machine.arrange { $0.encoderHangs = false } }
        await expect("卡住了") { first.problems == [.encoderFailed] }
        let second = try await connect(me, to: host)
        await expect("新的会话用新的编码器") { second.pictures > 0 }
        try await second.send(.goodbye)
        await expect("告别后马上锁屏", within: 0.6) { machine.now.locks == 1 }
        XCTAssertEqual(machine.now.relaunches, 0)
    }

    /// 收尾时哪个系统服务一去不回，后来的就一直排在这次会话后面。人在外面的话，不重新启动就再也连不进来。
    func testASessionThatCannotEndMakesTheHostStartOver() async throws {
        let machine = FakeHostMachine(), me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me], machine: machine), first = try await connect(me, to: host)
        await expect("画面") { first.pictures > 0 }
        machine.arrange { $0.captureHangs = true }
        let second = try await connect(me, to: host)
        await expect("重新启动") { machine.now.relaunches == 1 }
        XCTAssertEqual(second.pictures, 0)
        machine.arrange { $0.captureHangs = false }
        await expect("一松开就能接着连") { second.pictures > 0 }
    }

    func testSoundFollowsTheRequestAndSaysWhenItBreaks() async throws {
        let machine = FakeHostMachine()
        machine.arrange { $0.missingPermissions = [.screenRecordingDenied] }
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me], machine: machine), controller = try await connect(me, to: host)
        await expect("说明没有授权") { controller.problems.contains(.screenRecordingDenied) }
        XCTAssertFalse(machine.now.isCapturingSound, "没有授权时不去碰，免得一直弹窗")
        machine.arrange { $0.missingPermissions = [] }
        await expect("授权后自己开始") { machine.now.isCapturingSound }
        machine.breakSound()
        await expect("声音坏了") { controller.problems == [.soundFailed] }
        machine.play(SyntheticSound.tone(), capturedAt: LinkClock.now())
        await expect("又有声音了") { controller.problems.isEmpty }
        try await controller.send(.show(StreamRequest(playsSound: false)))
        await expect("不想听就停") { !machine.now.isCapturingSound }
        try await controller.send(.show(StreamRequest()))
        await expect("再打开") { machine.now.isCapturingSound }
        try await controller.send(.goodbye)
        await expect("随会话一起停") { !machine.now.isCapturingSound }
    }

    func testSwitchingInputSourceReleasesHeldKeysFirst() async throws {
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me]), controller = try await connect(me, to: host)
        await expect("画面") { controller.pictures > 0 }
        controller.input?.send(.key(code: 58, isDown: true, isRepeat: false, flags: .option))
        await expect("按住了") { host.machine.now.events.count == 1 }
        try await controller.send(.switchInputSource)
        await expect("先抬起") { host.machine.now.events.last == .key(code: 58, isDown: false, isRepeat: false, flags: []) }
    }

    // MARK: 屏幕

    /// 在那台 Mac 上拖起了文件就说一声。主控端接过去了，或者拖着的时候断了线，都先取消，不能真的放下去。
    func testDraggedFilesAreAnnouncedAndNeverDroppedByAccident() async throws {
        let me = try DeviceIdentity.temporary(), machine = FakeHostMachine(), pasteboard = NSPasteboard.Name("peacedesk-test-\(UUID().uuidString)"), picked = PickedFiles()
        stops.append { NSPasteboard.withExclusiveUse(of: pasteboard) { $0.releaseGlobally() } }
        machine.arrange { $0.watchDrags = { DragWatch(pasteboard: pasteboard, picked: picked, onDrag: $0) } }
        let host = try await startHost(trusting: [me], machine: machine), controller = try await connect(me, to: host)
        await expect("连上") { controller.input != nil }
        XCTAssertTrue(controller.messages.contains { if case .welcome(let welcome) = $0 { welcome.abilities?.isSuperset(of: [.copiesFiles, .dragsFiles]) == true } else { false } })
        let dragged = { controller.messages.compactMap { if case .dragging(let copy) = $0 { copy } else { nil } } }

        for (index, start) in [PointerPosition(sequence: 1, x: 0.2, y: 0.2), PointerPosition(sequence: 2, x: 0.6, y: 0.4)].enumerated() {
            let press = InputEvent.button(0, isDown: true, clickCount: 1, at: start, flags: [])
            controller.input?.send(press)
            await expect("按下") { machine.now.events.last == press }
            NSPasteboard.withExclusiveUse(of: pasteboard) {
                $0.clearContents()
                $0.writeObjects([URL(filePath: "/tmp/peacedesk-没有这个文件") as NSURL])
            }
            await expect("说了") { dragged().count == index + 1 }
            if index == 0 { try await controller.send(.takeDrag(dragged()[0].id)) } else { controller.vanish() }
            await expect("取消") { machine.now.cancelledDrags.count == index + 1 }
            XCTAssertEqual(machine.now.cancelledDrags.last, start)
        }
        XCTAssertEqual(machine.now.events.count, 2, "没有在别处松手")
    }

    func testLockingAndUnpluggingReachTheController() async throws {
        let machine = FakeHostMachine(), second = FakeHostMachine.display(2, name: "外接")
        machine.setDisplays([FakeHostMachine.display(1, isMain: true), second])
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me], machine: machine)
        let controller = try await connect(me, to: host, request: StreamRequest(display: 2))
        await expect("看第二块屏") { controller.showing == 2 && machine.now.captureTarget?.display == 2 && machine.now.aimedDisplay == 2 }
        machine.setScreen(.locked)
        await expect("锁屏状态") { controller.messages.contains(.screen(.locked)) }
        machine.setDisplays([FakeHostMachine.display(1, isMain: true)])
        await expect("退回主屏") { controller.showing == 1 && machine.now.captureTarget?.display == 1 && machine.now.aimedDisplay == 1 }
        machine.setDisplays([FakeHostMachine.display(1, isMain: true), second])
        await expect("插回来又看它") { controller.showing == 2 }
    }

    /// 人另外加的几块各有自己的窗口。主窗口自己跑去看的话，那边会把正开着它的窗口当成重复的关掉。
    func testTheMainWindowNeverWandersToAnAddedScreen() async throws {
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me]), machine = host.machine, shape = VirtualDisplayShape(width: 800, height: 500, scale: 1)
        let request = StreamRequest(addedScreens: [AddedScreen(slot: 1, shape: shape), AddedScreen(slot: 2, shape: shape)]), controller = try await connect(me, to: host, request: request)
        await expect("加好了") { machine.now.addedDisplays.count == 2 && controller.showing == 1 && controller.pictures > 0 }
        machine.setDisplays(machine.now.displays.filter { $0.id != 1 })
        await expect("显示器拔掉了，补一块") { controller.showing == FakeHostMachine.virtualDisplayID }
        XCTAssertEqual(controller.everShown, [1, nil, FakeHostMachine.virtualDisplayID])
        machine.setDisplays(machine.now.displays + [FakeHostMachine.display(1, isMain: true)])
        await expect("插回来了") { controller.showing == 1 && machine.now.virtualDisplay == nil }
        XCTAssertEqual(machine.now.addedDisplays.count, 2)

        var chosen = request
        chosen.display = machine.now.addedDisplays[2]?.id
        try await controller.send(.show(chosen))
        await expect("人点名要看的照旧") { controller.showing == chosen.display }
    }

    /// 主虚拟屏正在换大小，刚加的一块上线了，窗口还没搬好，所以还没有说过：不能当成换好的那块。
    func testAnAddedScreenIsNotMistakenForTheNewMainOne() async throws {
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me]), machine = host.machine
        func request(_ width: Int) -> StreamRequest { StreamRequest(virtualDisplay: VirtualDisplayShape(width: width, height: 500, scale: 1)) }
        let controller = try await connect(me, to: host, request: request(800))
        await expect("虚拟屏") { controller.showing == FakeHostMachine.virtualDisplayID }
        machine.arrange { $0.makingVirtualDisplayTakes = .milliseconds(400) }
        try await controller.send(.show(request(900)))
        await expect("在换了") { machine.now.virtualDisplaysAsked.count == 2 }
        let added = FakeHostMachine.display(FakeHostMachine.virtualDisplayID + 1, isMain: true, isVirtual: true)
        machine.setDisplays([added, FakeHostMachine.display(1)])
        await expect("旧的撤了") { controller.showing != FakeHostMachine.virtualDisplayID }
        await expect("换好了") { controller.showing == FakeHostMachine.virtualDisplayID }
        XCTAssertFalse(controller.everShown.contains(added.id))
    }

    /// 机器自己能办好的事不报错。大小照主控端眼前那块屏，建好以后就不跟着变了。
    func testAMacWithoutAnyDisplayGetsAVirtualOneUntilARealOneReturns() async throws {
        let machine = FakeHostMachine(), laptop = VirtualDisplayShape(width: 1_728, height: 1_116, scale: 2)
        machine.setDisplays([])
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me], machine: machine)
        let controller = try await connect(me, to: host, request: StreamRequest(localShape: laptop))
        await expect("自动补一块") { controller.showing == FakeHostMachine.virtualDisplayID && controller.pictures > 0 }
        XCTAssertEqual(machine.now.virtualDisplay?.shape, laptop)
        try await controller.send(.show(StreamRequest(framesPerSecond: 30, localShape: VirtualDisplayShape(width: 2_560, height: 1_440, scale: 1))))
        await pause(300)
        XCTAssertEqual(machine.now.virtualDisplaysAsked.count, 1, "重建一块，窗口就全挪一遍")
        XCTAssertFalse(controller.messages.contains { if case .problems(let list) = $0 { !list.isEmpty } else { false } }, "建成了就当没事")
        machine.setDisplays(machine.now.displays + [FakeHostMachine.display(1, isMain: true)])
        await expect("真的屏回来后拆掉") { controller.showing == 1 && machine.now.virtualDisplay == nil }
    }

    /// 旧版的主控端不说自己的屏有多大；说了的，也可能大得这边建不出来。
    func testTheAutomaticDisplayFallsBackToAnOrdinaryOne() async throws {
        let ordinary = VirtualDisplayShape(width: 1_920, height: 1_080, scale: 2), huge = VirtualDisplayShape(width: 6_016, height: 3_384, scale: 2)
        for (localShape, asked) in [(nil, [ordinary]), (huge, [huge, ordinary])] as [(VirtualDisplayShape?, [VirtualDisplayShape])] {
            let machine = FakeHostMachine()
            machine.setDisplays([])
            machine.arrange { $0.refusesVirtualDisplay = { $0.shape == huge } }
            let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me], machine: machine)
            let controller = try await connect(me, to: host, request: StreamRequest(localShape: localShape))
            await expect("自动补一块") { controller.showing == FakeHostMachine.virtualDisplayID }
            XCTAssertEqual(machine.now.virtualDisplaysAsked.map(\.shape), asked)
            XCTAssertEqual(controller.problems, [], "没有人要过它，建不成一种不用说")
        }
    }

    func testAMacWithoutAnyDisplaySaysSoWhenItCannotMakeOne() async throws {
        let machine = FakeHostMachine()
        machine.setDisplays([])
        machine.arrange { $0.supportsVirtualDisplays = false }
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me], machine: machine), controller = try await connect(me, to: host)
        await expect("说明没有屏") { controller.problems == [.noDisplay] }
    }

    /// 每建一次，屏幕都要闪一阵，不能自己一遍遍试。
    func testAFailedAutomaticDisplayIsReportedAndOnlyTriedAgainWhenAsked() async throws {
        let machine = FakeHostMachine()
        machine.setDisplays([])
        machine.arrange { $0.refusesVirtualDisplay = { _ in true } }
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me], machine: machine), controller = try await connect(me, to: host)
        await expect("说明没有屏") { controller.problems == [.noDisplay] }
        await pause(400)
        XCTAssertEqual(machine.now.virtualDisplaysAsked.count, 1)
        machine.arrange { $0.refusesVirtualDisplay = { _ in false } }
        try await controller.send(.rebuildPicture)
        await expect("再试就好了") { controller.showing == FakeHostMachine.virtualDisplayID && controller.problems.isEmpty }
        XCTAssertEqual(machine.now.virtualDisplaysAsked.count, 2)
    }

    /// 人自己要的那种建不成要说清楚。接着显示器时还看原来的，没接时照样补一块能看的。
    func testAVirtualDisplayThatCannotBeMadeIsReportedUntilItIsGivenUp() async throws {
        let wanted = VirtualDisplayShape(width: 5_120, height: 2_880, scale: 2)
        for hasDisplay in [true, false] {
            let machine = FakeHostMachine()
            if !hasDisplay { machine.setDisplays([]) }
            machine.arrange { $0.refusesVirtualDisplay = { $0.shape == wanted } }
            let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me], machine: machine)
            let controller = try await connect(me, to: host, request: StreamRequest(virtualDisplay: wanted))
            await expect("说明建不成，画面照样有") { controller.problems == [.virtualDisplayFailed] && controller.showing == (hasDisplay ? 1 : FakeHostMachine.virtualDisplayID) }
            try await controller.send(.show(StreamRequest()))
            await expect("不要了就不再提") { controller.problems.isEmpty }
            XCTAssertEqual(machine.now.virtualDisplaysAsked.filter { $0.shape == wanted }.count, 1)
        }
    }

    /// 持有它的小进程崩了，或者系统把它收走了。没接显示器的 Mac 上不重建就一直没有画面。
    func testAVirtualDisplayThatDisappearsIsMadeAgain() async throws {
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me]), machine = host.machine
        let controller = try await connect(me, to: host, request: StreamRequest(virtualDisplay: VirtualDisplayShape(width: 800, height: 500, scale: 1)))
        await expect("虚拟屏") { controller.showing == FakeHostMachine.virtualDisplayID }
        machine.setDisplays(machine.now.displays.filter { !$0.isVirtual })
        await expect("重建") { machine.now.virtualDisplaysMade == 2 && machine.now.displays.contains(where: \.isVirtual) }
        await expect("画面回到它上面") { controller.showing == FakeHostMachine.virtualDisplayID }
        await pause(400)
        XCTAssertEqual(machine.now.virtualDisplaysMade, 2, "建好之后不再重复建")
    }

    /// 换了一台 Mac 来连，它没要虚拟屏。留着上一台那么大的，人对着它干了一会儿活才被撤掉，窗口全得挪一遍。
    func testAVirtualDisplayLeftByAnotherControllerIsRemovedAtOnce() async throws {
        let first = try DeviceIdentity.temporary(), second = try DeviceIdentity.temporary(), host = try await startHost(trusting: [first, second]), machine = host.machine
        let controller = try await connect(first, to: host, request: StreamRequest(virtualDisplay: VirtualDisplayShape(width: 800, height: 500, scale: 1)))
        await expect("虚拟屏") { controller.showing == FakeHostMachine.virtualDisplayID }
        let other = try await connect(second, to: host)
        await expect("撤掉，看真的屏") { machine.now.virtualDisplay == nil && other.showing == 1 && other.pictures > 0 }
    }

    /// 要了新的大小，人紧接着就走了：撤屏要排在建屏后面。反过来的话，刚排好的撤屏又被取消，主屏和窗口都留在一块看不见的屏上，再没有人来撤。
    func testLeavingRightAfterAskingForAVirtualDisplayStillRemovesIt() async throws {
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me]), machine = host.machine
        func request(_ width: Int) -> StreamRequest { StreamRequest(virtualDisplay: VirtualDisplayShape(width: width, height: 500, scale: 1)) }
        for round in 1...5 {
            let controller = try await connect(me, to: host, request: request(800))
            await expect("虚拟屏") { controller.showing == FakeHostMachine.virtualDisplayID }
            XCTAssertFalse(machine.now.isVirtualDisplayRemovalPlanned)
            try await controller.send(.show(request(900)))
            try await controller.send(.goodbye)
            await expect("走了") { host.status.controller == nil }
            await pause(50)
            XCTAssertEqual(machine.now.virtualDisplaysAsked.last?.shape.width, 900)
            XCTAssertTrue(machine.now.isVirtualDisplayRemovalPlanned, "第 \(round) 次")
        }
    }

    /// 虚拟屏建好以前，不先给看真的屏：画面会跳，正开着真的屏的另一个窗口也会被当成重复的关掉。太久没建好，才先看真的。
    func testTheRealScreenIsOnlyShownWhenTheVirtualOneTakesTooLong() async throws {
        let machine = FakeHostMachine()
        machine.arrange { $0.makingVirtualDisplayTakes = .seconds(6) }
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me], machine: machine)
        let controller = try await connect(me, to: host, request: StreamRequest(virtualDisplay: VirtualDisplayShape(width: 800, height: 500, scale: 1)))
        await expect("报来屏幕") { controller.messages.contains { if case .displays = $0 { true } else { false } } }
        XCTAssertNil(controller.showing)
        await expect("等久了先看真的", within: 20) { controller.showing == 1 && controller.pictures > 0 }
        await expect("建好了换过去", within: 40) { controller.showing == FakeHostMachine.virtualDisplayID }
        XCTAssertEqual(machine.now.virtualDisplaysAsked.count, 1)
    }

    /// 断了又连回来，帧率也换了，还是接着用原来那块。重建一块，窗口就全挪一遍。
    func testReconnectingToAMacWithoutAnyDisplayKeepsTheVirtualOne() async throws {
        let machine = FakeHostMachine()
        machine.setDisplays([])
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me], machine: machine)
        let controller = try await connect(me, to: host, request: StreamRequest(framesPerSecond: 60))
        await expect("自动补一块") { controller.showing == FakeHostMachine.virtualDisplayID && controller.pictures > 0 }
        let again = try await connect(me, to: host, request: StreamRequest(framesPerSecond: 120), isAutomatic: true)
        await expect("画面") { again.showing == FakeHostMachine.virtualDisplayID && again.pictures > 0 }
        await pause(500)
        XCTAssertEqual(machine.now.virtualDisplaysMade, 1)
        machine.setDisplays(machine.now.displays + [FakeHostMachine.display(1, isMain: true)])
        await expect("真的屏回来后拆掉") { again.showing == 1 && machine.now.virtualDisplay == nil }
    }

    /// 终端面板上写着「打开后这里会自己变」。
    func testTurningOnRemoteLoginIsNoticedWithoutReconnecting() async throws {
        let machine = FakeHostMachine()
        machine.arrange { $0.isRemoteLoginOn = false }
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me], machine: machine), controller = try await connect(me, to: host)
        var terminals: [TerminalAccess] { controller.messages.compactMap { if case .terminal(let access) = $0 { access } else { nil } } }
        await expect("没开") { terminals.map(\.isRemoteLoginOn) == [false] }
        await expect("一直在看") { machine.now.terminalChecks >= 3 }
        XCTAssertEqual(terminals.count, 1, "没变就不用再说")
        machine.arrange { $0.isRemoteLoginOn = true }
        await expect("开了") { terminals.map(\.isRemoteLoginOn) == [false, true] }
        let checks = machine.now.terminalChecks
        await pause(1_500)
        XCTAssertEqual(machine.now.terminalChecks, checks, "每看一次系统都会起一个 sshd，开着就不用再看")
    }

    /// 从没开过「远程登录」的 Mac，打开后有人来连时才生成主机钥匙。没有钥匙主控端就没法核对，终端一直打不开。
    func testHostKeysGeneratedAfterRemoteLoginWasTurnedOnAreNoticed() async throws {
        let machine = FakeHostMachine(), keys = machine.now.hostKeys
        machine.arrange { $0.hostKeys = [] }
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me], machine: machine), controller = try await connect(me, to: host)
        var terminals: [TerminalAccess] { controller.messages.compactMap { if case .terminal(let access) = $0 { access } else { nil } } }
        await expect("还没有钥匙") { terminals.map(\.hostKeys) == [[]] }
        machine.arrange { $0.hostKeys = keys }
        await expect("有了") { terminals.last?.hostKeys == keys }
    }

    func testAskingForAVirtualDisplayAndGivingItUp() async throws {
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me])
        var request = StreamRequest(virtualDisplay: VirtualDisplayShape(width: 800, height: 500, scale: 1))
        let controller = try await connect(me, to: host, request: request)
        await expect("虚拟屏") { controller.showing == FakeHostMachine.virtualDisplayID }
        request.virtualDisplay = nil
        try await controller.send(.show(request))
        await expect("回到真实的屏") { controller.showing == 1 && host.machine.now.virtualDisplay == nil }
    }

    func testMinimizingStopsThePictureAndRestoringBringsItBack() async throws {
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me]), controller = try await connect(me, to: host)
        await expect("画面") { controller.pictures > 0 }
        try await controller.send(.show(StreamRequest(isWatching: false)))
        await expect("停采集") { host.machine.now.captureTarget == nil }
        await pause(200)
        let count = controller.pictures
        await pause(400)
        XCTAssertLessThanOrEqual(controller.pictures, count + 1)
        XCTAssertNotNil(host.status.controller, "最小化不是断开")
        try await controller.send(.show(StreamRequest()))
        await expect("画面回来") { controller.pictures > count + 10 }
    }

    func testAStillScreenComesBackAfterTheCaptureRecovers() async throws {
        let machine = FakeHostMachine()
        machine.arrange { $0.isContentMoving = false }
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me], machine: machine), controller = try await connect(me, to: host)
        await expect("第一张") { controller.pictures > 0 }
        machine.report(.recovering)
        await expect("提示正在恢复") { controller.problems == [.pictureRecovering] }
        try await controller.send(.rebuildPicture)
        await expect("重新采集") { machine.now.rebuilds == 1 && machine.now.soundStarts == 2 }
        machine.report(.running)
        await expect("提示消失") { controller.problems.isEmpty }
        machine.arrange { $0.missingPermissions = [.accessibilityDenied] }
        await expect("少了授权") { controller.problems == [.accessibilityDenied] }
    }

    /// 停了采集，之前的问题也就过去了，迟到的消息也不算。不然窗口还原时先看到一条早就不对的提示。
    func testStoppingThePictureClearsItsProblem() async throws {
        let machine = FakeHostMachine()
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me], machine: machine), controller = try await connect(me, to: host)
        await expect("画面") { controller.pictures > 0 }
        machine.report(.recovering)
        await expect("提示正在恢复") { controller.problems == [.pictureRecovering] }
        try await controller.send(.show(StreamRequest(isWatching: false)))
        await expect("提示消失") { controller.problems.isEmpty }
        machine.report(.failed(.captureFailed))
        await pause(300)
        XCTAssertEqual(controller.problems, [])
    }

    /// 新会话一切正常也要说一声，不然被控端的界面一直挂着上一次的问题。
    func testReconnectingClearsTheProblemsOfTheLastSession() async throws {
        let machine = FakeHostMachine()
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me], machine: machine), first = try await connect(me, to: host)
        await expect("画面") { first.pictures > 0 }
        machine.report(.recovering)
        await expect("被控端也显示") { host.status.problems == [.pictureRecovering] }
        first.vanish()
        let second = try await connect(me, to: host)
        await expect("重新连上") { second.pictures > 0 }
        await expect("不再显示") { host.status.problems.isEmpty }
    }

    func testAPermissionGrantedRightBeforeConnectingIsNoLongerMissing() async throws {
        let machine = FakeHostMachine()
        machine.arrange { $0.missingPermissions = [.accessibilityDenied] }
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me], machine: machine)
        await host.server.refreshProblems()
        XCTAssertEqual(host.status.problems, [.accessibilityDenied])
        machine.arrange { $0.missingPermissions = [] }
        let controller = try await connect(me, to: host)
        await expect("画面") { controller.pictures > 0 }
        await expect("不再显示") { host.status.problems.isEmpty }
    }

    /// 另一台 Mac 上怎么说，要看是没给还是只放行了几个。先说这个再说问题，它那边就不会先冒出一句「还没给」。
    func testAllowingOnlyAFewAppsIsToldBeforeTheProblem() async throws {
        let machine = FakeHostMachine()
        machine.arrange { ($0.missingPermissions, $0.controlsOnlyChosenApps) = ([.accessibilityDenied], true) }
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me], machine: machine), controller = try await connect(me, to: host)
        await expect("问题") { controller.problems == [.accessibilityDenied] }
        let first = controller.messages, limited = try XCTUnwrap(first.firstIndex(of: .controlsOnlyChosenApps(true))), problem = try XCTUnwrap(first.firstIndex(of: .problems([.accessibilityDenied])))
        XCTAssertLessThan(limited, problem)
        machine.arrange { $0.missingPermissions = [] }
        await expect("放行了全部") { controller.messages.last { if case .controlsOnlyChosenApps = $0 { true } else { false } } == .controlsOnlyChosenApps(false) && controller.problems.isEmpty }
        XCTAssertEqual(controller.messages.count { if case .controlsOnlyChosenApps = $0 { true } else { false } }, 2, "变了才说")
    }

    /// 重新启动能救坏掉的采集。但从来没有过画面时，多半是系统的授权弹窗还在等人点，重启会把弹窗也关掉。
    func testOnlyALostPictureIsWorthRelaunchingFor() async throws {
        let machine = FakeHostMachine()
        machine.arrange { ($0.isDisplayAsleep, $0.canWakeDisplay) = (true, false) }
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me], machine: machine), controller = try await connect(me, to: host)
        await expect("开始采集") { machine.now.captureTarget != nil }
        machine.report(.failed(.captureFailed))
        await expect("说明原因") { controller.problems == [.captureFailed] }
        await pause(300)
        XCTAssertEqual(machine.now.relaunches, 0)

        machine.arrange { $0.isDisplayAsleep = false }
        machine.report(.running)
        await expect("有过画面") { host.status.lastPictureAt != nil && controller.problems.isEmpty }
        machine.report(.failed(.captureFailed))
        await expect("重新启动") { machine.now.relaunches == 1 }
    }

    /// 坐在那台 Mac 前的人点了「停止共享」。以前说成没给录屏授权，叫人去打开一个本来就开着的开关；重新启动又会跟他对着干，马上接着录。
    func testStoppingTheSharingIsRespected() async throws {
        let machine = FakeHostMachine(), me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me], machine: machine), controller = try await connect(me, to: host)
        await expect("有过画面") { controller.pictures > 0 && host.status.lastPictureAt != nil }
        machine.report(.stoppedByPerson)
        await expect("说取不到画面，不说没授权") { controller.problems == [.captureFailed] }
        await pause(300)
        XCTAssertEqual(machine.now.relaunches, 0)
    }

    /// 连着的时候才点了允许：采集被拒之后不会自己再试，不重来就一直没有画面。
    func testGrantingScreenRecordingDuringASessionStartsCapturingAgain() async throws {
        let machine = FakeHostMachine()
        machine.arrange { $0.missingPermissions = [.screenRecordingDenied] }
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me], machine: machine), controller = try await connect(me, to: host)
        await expect("说明没有授权") { controller.problems == [.screenRecordingDenied] }
        XCTAssertEqual(machine.now.rebuilds, 0)
        machine.arrange { $0.missingPermissions = [] }
        await expect("重新采集") { machine.now.rebuilds == 1 && controller.problems.isEmpty }
    }

    func testMutingFollowsTheRequestAndEndsWithTheSession() async throws {
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me]), controller = try await connect(me, to: host, request: StreamRequest(mutesHost: true))
        await expect("静音") { host.machine.now.isMuted }
        try await controller.send(.goodbye)
        await expect("恢复") { !host.machine.now.isMuted }
    }
}

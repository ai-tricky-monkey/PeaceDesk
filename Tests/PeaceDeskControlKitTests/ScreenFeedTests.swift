import PeaceDeskControlKit
import PeaceDeskCore
@testable import PeaceDeskHostKit
@testable import PeaceDeskLink
import PeaceDeskTestKit
import Foundation
import Synchronization
import XCTest

/// 被控端给多开的屏送画面。只走 127.0.0.1，画面是合成的。
final class ScreenFeedTests: XCTestCase {
    private var stops: [@Sendable () async -> Void] = []

    override func tearDown() async throws {
        for stop in stops { await stop() }
        stops = []
    }

    // MARK: 工具

    /// 看一块屏的主控端：收画面，也收被控端在这条通道上说的话。
    private final class Viewer: Sendable {
        private struct State {
            var pictures = 0, messages: [HostMessage] = [], isClosed = false
            var link: RealtimeLink?, receiver: VideoReceiver?
        }
        let channel: SecureChannel
        private let state = Mutex(State())

        init(_ channel: SecureChannel, port: UInt16, secret: Data) throws {
            self.channel = channel
            let address = try XCTUnwrap(channel.remoteAddress(port: port)), link = try RealtimeLink.controller(to: address, secret: secret)
            let receiver = VideoReceiver(link: link, isLocal: true) { [weak self] _ in self?.state.withLock { $0.pictures += 1 } }
            link.start { _ = receiver.handle($0) }
            state.withLock { ($0.link, $0.receiver) = (link, receiver) }
            Task { [self] in
                while case .message(let data)? = try? await channel.receive() {
                    if let message = SessionCoding.decode(HostMessage.self, from: data) { state.withLock { $0.messages.append(message) } }
                }
                state.withLock { $0.isClosed = true }
            }
        }

        var pictures: Int { state.withLock { $0.pictures } }
        var isClosed: Bool { state.withLock { $0.isClosed } }
        /// 还没说过时是 nil。
        var problems: [HostProblem]? { state.withLock { $0.messages }.lazy.reversed().compactMap { if case .problems(let list) = $0 { list } else { nil } }.first }

        /// 像断网一样，一个包都不再发。
        func fallSilent() {
            let (link, receiver) = state.withLock { ($0.link, $0.receiver) }
            receiver?.stop()
            link?.close()
        }

        func leave() {
            fallSilent()
            channel.close()
        }
    }

    private struct Rig {
        var me: DeviceIdentity, host: LoopbackHost, main: Viewer
        var machine: FakeHostMachine { host.machine }
    }

    /// 有三块屏的被控机，主会话在看第一块。
    private func connected(displays: Int = 3) async throws -> Rig {
        let me = try DeviceIdentity.temporary(), machine = FakeHostMachine()
        machine.setDisplays((1...UInt32(displays)).map { FakeHostMachine.display($0, name: "屏幕 \($0)", isMain: $0 == 1) })
        let host = try await LoopbackHost.start(trusting: [me], machine: machine)
        stops.append { await host.stop() }
        return Rig(me: me, host: host, main: try await startSession(me, on: host))
    }

    private func startSession(_ me: DeviceIdentity, on host: LoopbackHost) async throws -> Viewer {
        let channel = try await dial(me, host)
        try await channel.send(json: ChannelOpening(purpose: .session))
        try await channel.send(json: ControllerMessage.show(StreamRequest(share: 0.7)))
        guard case .welcome(let welcome)? = try await channel.receive(json: HostMessage.self) else { throw LinkError.closed }
        XCTAssertEqual(welcome.abilities?.contains(.extraScreens), true)
        return try viewer(channel, port: welcome.realtimePort, secret: welcome.realtimeSecret)
    }

    private func dial(_ me: DeviceIdentity, _ host: LoopbackHost) async throws -> SecureChannel {
        try await SecureChannel.connect(to: host.endpoint, as: me.issueConnectionIdentity(validFor: 3_600), host: host.peer)
    }

    private func viewer(_ channel: SecureChannel, port: UInt16, secret: Data) throws -> Viewer {
        let viewer = try Viewer(channel, port: port, secret: secret)
        stops.insert({ viewer.leave() }, at: 0)
        return viewer
    }

    /// 被控端不肯给时抛错。
    private func watch(_ display: UInt32, on rig: Rig) async throws -> Viewer {
        let channel = try await dial(rig.me, rig.host)
        try await channel.send(json: ChannelOpening(purpose: .screen(StreamRequest(display: display, share: 0.3))))
        guard let welcome = try await channel.receive(json: ScreenWelcome.self) else { throw LinkError.closed }
        return try viewer(channel, port: welcome.realtimePort, secret: welcome.realtimeSecret)
    }

    private func expectRefused(_ display: UInt32, on rig: Rig, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await watch(display, on: rig)
            XCTFail("不该给这一路", file: file, line: line)
        } catch {}
    }

    // MARK: 送画面

    func testAnotherScreenIsWatchedNextToTheMainOne() async throws {
        let rig = try await connected(), extra = try await watch(2, on: rig)
        await expect("两块屏都有画面") { rig.main.pictures > 10 && extra.pictures > 10 }
        // 编码跟不上时还会再低。
        let rates = rig.machine.now.captures.mapValues(\.framesPerSecond)
        XCTAssertGreaterThan(rates[1] ?? 0, 30)
        XCTAssertLessThanOrEqual(rates[2] ?? .max, 30)
        XCTAssertEqual(rig.host.status.problems, [])

        extra.leave()
        await expect("只停这一路") { rig.machine.now.captures.keys.sorted() == [1] }
        let before = rig.main.pictures
        await expect("主会话照常") { rig.main.pictures > before + 10 }
    }

    func testNewRequestsReplaceTheOldOne() async throws {
        let rig = try await connected(), extra = try await watch(2, on: rig)
        await expect("画面") { extra.pictures > 5 }
        try await extra.channel.send(json: StreamRequest(display: 3, share: 0.7))
        await expect("换到前面就快起来") { rig.machine.now.captures[2]?.framesPerSecond ?? 0 > 30 }
        XCTAssertNil(rig.machine.now.captures[3], "这条通道只管开头说的那块屏")
        try await extra.channel.send(json: StreamRequest(display: 2, isWatching: false, share: 0.3))
        await expect("最小化就不采了") { rig.machine.now.captures[2] == nil }
        try await extra.channel.send(json: StreamRequest(display: 2, share: 0.3))
        let before = extra.pictures
        await expect("再打开接着送") { extra.pictures > before + 5 }
    }

    /// 主会话读不到光标形状时，光标要画进画面里，每块屏都一样。
    func testTheCursorIsDrawnIntoEveryScreenWhenItsShapeIsUnknown() async throws {
        let rig = try await connected(), extra = try await watch(2, on: rig)
        await expect("画面") { extra.pictures > 0 }
        XCTAssertEqual(rig.machine.now.captures[2]?.drawsCursor, false)
        rig.machine.setCursor(.drawnInPicture)
        await expect("画进画面") { rig.machine.now.captures.values.filter(\.drawsCursor).count == 2 }
    }

    // MARK: 开和关

    func testOpeningTheSameScreenAgainReplacesTheOldOne() async throws {
        let rig = try await connected(), old = try await watch(2, on: rig)
        await expect("画面") { old.pictures > 0 }
        let new = try await watch(2, on: rig)
        await expect("旧的关掉") { old.isClosed }
        await expect("新的有画面") { new.pictures > 5 }
        XCTAssertFalse(new.isClosed)
    }

    func testNoMoreThanThreeOtherScreens() async throws {
        let rig = try await connected(displays: 5)
        var open: [Viewer] = []
        for display: UInt32 in 2...4 { open.append(try await watch(display, on: rig)) }
        await expectRefused(5, on: rig)
        await expect("三块都还在") { open.allSatisfy { $0.pictures > 0 && !$0.isClosed } }
        open[0].leave()
        await expect("让出一路") { rig.machine.now.captures[2] == nil }
        let another = try await watch(5, on: rig)
        await expect("换一块") { another.pictures > 0 }
    }

    func testAnotherScreenNeedsASession() async throws {
        let me = try DeviceIdentity.temporary(), host = try await LoopbackHost.start(trusting: [me])
        stops.append { await host.stop() }
        let channel = try await dial(me, host)
        defer { channel.close() }
        try await channel.send(json: ChannelOpening(purpose: .screen(StreamRequest(display: 1))))
        let answer = try? await channel.receive(json: ScreenWelcome.self)
        XCTAssertNil(answer)
        XCTAssertEqual(host.machine.now.captures, [:])
    }

    func testAnotherControllerCannotWatchAlong() async throws {
        let me = try DeviceIdentity.temporary(), stranger = try DeviceIdentity.temporary(), host = try await LoopbackHost.start(trusting: [me, stranger])
        stops.append { await host.stop() }
        let main = try await startSession(me, on: host)
        await expectRefused(1, on: Rig(me: stranger, host: host, main: main))
        XCTAssertFalse(main.isClosed)
    }

    /// 锁屏最多要六秒，这当中不能还让人看着。
    func testOtherScreensGoDarkBeforeTheScreenIsLocked() async throws {
        let rig = try await connected(), extra = try await watch(2, on: rig)
        await expect("画面") { extra.pictures > 0 }
        rig.machine.arrange { $0.lockingTakes = .seconds(1) }
        try await rig.main.channel.send(json: ControllerMessage.goodbye)
        await expect("先断开", within: 0.8) { extra.isClosed && rig.machine.now.captures.isEmpty }
        XCTAssertEqual(rig.machine.now.locks, 0)
        await expect("再锁屏") { rig.machine.now.locks == 1 }
    }

    /// 断线重连以后画面归新的会话管，旧的那几路不能留着。
    func testOtherScreensDoNotOutliveTheirSession() async throws {
        let rig = try await connected(), old = try await watch(2, on: rig)
        await expect("画面") { old.pictures > 0 }
        let main = try await startSession(rig.me, on: rig.host)
        await expect("跟着旧会话关掉") { old.isClosed }
        let new = try await watch(2, on: Rig(me: rig.me, host: rig.host, main: main))
        await expect("新会话里重新开") { main.pictures > 0 && new.pictures > 0 }
        XCTAssertEqual(rig.machine.now.locks, 0)
    }

    func testAScreenNobodyListensToIsClosed() async throws {
        let rig = try await connected(), extra = try await watch(2, on: rig)
        await expect("画面") { extra.pictures > 0 }
        extra.fallSilent()
        await expect("不再给没人听的一路送画面") { extra.isClosed && rig.machine.now.captures[2] == nil }
        XCTAssertFalse(rig.main.isClosed)
    }

    // MARK: 坏了

    /// 主会话的采集一直恢复不了时，被控端会重启自己。多开的坏了不能连累它。
    func testAScreenThatFailsDoesNotDisturbTheMainOne() async throws {
        let rig = try await connected(), extra = try await watch(2, on: rig)
        await expect("画面") { rig.main.pictures > 0 && extra.pictures > 0 }
        XCTAssertNil(extra.problems)
        rig.machine.report(.failed(.captureFailed), on: 2)
        await expect("说一声") { extra.problems == [.captureFailed] }
        let before = rig.main.pictures
        await expect("主会话照常") { rig.main.pictures > before + 10 }
        XCTAssertEqual(rig.host.status.problems, [])
        XCTAssertEqual(rig.machine.now.relaunches, 0)
        rig.machine.report(.running, on: 2)
        await expect("好了也说一声") { extra.problems == [] }
    }

    func testAScreenThatGoesAwayComesBack() async throws {
        let rig = try await connected(), extra = try await watch(2, on: rig), all = rig.machine.now.displays
        await expect("画面") { extra.pictures > 0 }
        rig.machine.setDisplays(all.filter { $0.id != 2 })
        await expect("不采了，也说一声") { rig.machine.now.captures[2] == nil && extra.problems == [.noDisplay] }
        XCTAssertFalse(extra.isClosed, "锁屏熄灭时也会这样，等它回来")
        rig.machine.setDisplays(all)
        let before = extra.pictures
        await expect("接着送") { extra.pictures > before + 5 && extra.problems == [] }
    }
}

import PeaceDeskCore
@testable import PeaceDeskHostKit
import PeaceDeskLink
import PeaceDeskTestKit
import Foundation
import Synchronization
import XCTest

/// 假的黑幕：没有窗口，也不挡键鼠，只记着现在遮没遮。锁屏用的是替身机器的。
final class FakeCover: Sendable {
    struct State {
        var isUp = false, launches = 0, beats = 0
        /// 每次撤掉的时候，屏幕锁着没有。
        var wasLockedAtTheEnd: [Bool] = []
        var clockIsAheadBy: UInt64 = 0
        /// 远程最近一次按回车的时刻。
        var confirmedAt: UInt64 = 0
        /// 不是「立即」就遮不上。
        var passwordSetting = PasswordAfterLock.immediately
        var tell: @Sendable (ScreenCoverChildEvent) -> Void = { _ in }
    }

    let state = Mutex(State())
    private let machine: FakeHostMachine

    var now: State { state.withLock(\.self) }

    init(on machine: FakeHostMachine) {
        self.machine = machine
        let keeper = ScreenCoverKeeper(system: .init(
            now: { [self] in LinkClock.now() + now.clockIsAheadBy }, readPasswordSetting: { [self] in now.passwordSetting }, launchHelper: { [self] in launch($0) },
            exclude: { $1(true) }, suppressLocalKeyboard: { _ in }, lockScreen: { await machine.services().lockScreen() },
            isScreenLocked: { machine.now.screen == .locked }, confirmedAt: { [self] in now.confirmedAt }))
        machine.arrange { $0.screenCover = keeper }
    }

    private func launch(_ onEvent: @escaping @Sendable (ScreenCoverChildEvent) -> Void) -> ScreenCoverChild {
        state.withLock {
            $0.launches += 1
            $0.tell = onEvent
        }
        onEvent(.reply(.placed([1, 2])))
        return ScreenCoverChild(send: { [self] command in
            switch command {
            case .beat:
                state.withLock { $0.beats += 1 }
                onEvent(.reply(.beat))
            case .show:
                state.withLock { $0.isUp = true }
                onEvent(.reply(.shown))
            case .leave(locksFirst: false): die()
            case .leave(locksFirst: true): Task { [self] in
                _ = await machine.services().lockScreen()
                die()
            }
            }
        }, kill: { [self] in die() })
    }

    /// 小进程没了，黑幕也就没了。
    func die() {
        let isLocked = machine.now.screen == .locked
        state.withLock {
            guard $0.isUp else { return }
            $0.isUp = false
            $0.wasLockedAtTheEnd.append(isLocked)
        }
        now.tell(.exited)
    }
}

/// 遮着屏幕时的会话规则：黑幕什么时候撤，撤之前屏幕锁没锁。
extension HostServerTests {
    private func states(_ controller: Controller) -> [ScreenCoverState] { controller.messages.compactMap { if case .screenCover(let state) = $0 { state } else { nil } } }

    /// 连上，等画面，遮住屏幕。
    private func connectAndCover(_ host: Host, _ cover: FakeCover, as me: DeviceIdentity) async throws -> Controller {
        let controller = try await connect(me, to: host)
        await expect("画面") { controller.pictures > 0 }
        try await controller.send(.setScreenCover(isOn: true))
        await expect("遮住了") { self.states(controller) == [.off, .on] }
        XCTAssertTrue(cover.now.isUp)
        return controller
    }

    func testCoveringIsOfferedOnlyWhenThisMacCanDoIt() async throws {
        let me = try DeviceIdentity.temporary(), machine = FakeHostMachine(), cover = FakeCover(on: machine), host = try await startHost(trusting: [me], machine: machine)
        let controller = try await connectAndCover(host, cover, as: me)
        XCTAssertEqual(controller.abilities?.contains(.coversScreen), true)
        try await controller.send(.setScreenCover(isOn: true))
        await expect("再要一次就再说一次") { self.states(controller) == [.off, .on, .on] }
        try await controller.send(.setScreenCover(isOn: false))
        await expect("撤掉了") { self.states(controller) == [.off, .on, .on, .off] && !cover.now.isUp }
        XCTAssertEqual(machine.now.locks, 0, "人自己关掉的，接着用")
        XCTAssertEqual(cover.now.launches, 1)

        let other = try await startHost(trusting: [me]), plain = try await connect(me, to: other)
        try await plain.send(.setScreenCover(isOn: true))
        await expect("画面") { plain.pictures > 0 }
        XCTAssertEqual(plain.abilities?.contains(.coversScreen), false)
        XCTAssertEqual(states(plain), [])
    }

    func testEveryEndingLocksTheScreenBeforeTheCoverComesDown() async throws {
        let endings: [(String, Bool, @Sendable (Controller, Host) async throws -> Void)] = [
            ("主动断开", true, { controller, _ in try await controller.send(.goodbye) }),
            ("关掉了断开后锁屏", false, { controller, _ in try await controller.send(.goodbye) }),
            ("坐在那边的人点了断开", true, { _, host in await host.server.disconnectController() }),
            ("断网", true, { controller, _ in controller.vanish() }),
            ("关掉了断开后锁屏，断网", false, { controller, _ in controller.vanish() }),
        ]
        let me = try DeviceIdentity.temporary()
        for (name, locksWhenDisconnected, end) in endings {
            let machine = FakeHostMachine(), cover = FakeCover(on: machine), host = try await startHost(trusting: [me], machine: machine)
            await host.server.setLocksWhenDisconnected(locksWhenDisconnected)
            let controller = try await connectAndCover(host, cover, as: me)
            try await end(controller, host)
            await expect("\(name)：撤掉") { !cover.now.isUp }
            XCTAssertEqual(cover.now.wasLockedAtTheEnd, [true], name)
            XCTAssertEqual(machine.now.locks, 1, name)
        }
    }

    /// 在锁屏界面按了回车就走：密码还在验证，过一会儿桌面才敞开。这当中一直遮着，锁好了才撤。
    func testLeavingRightAfterPressingEnterStaysCoveredUntilItIsLocked() async throws {
        let me = try DeviceIdentity.temporary(), machine = FakeHostMachine(), cover = FakeCover(on: machine)
        machine.setScreen(.locked)
        let host = try await startHost(trusting: [me], machine: machine), controller = try await connectAndCover(host, cover, as: me)
        for isDown in [true, false] { controller.input?.send(.key(code: 36, isDown: isDown, isRepeat: false, flags: [])) }
        await expect("回车到了") { machine.now.events.count == 2 }
        cover.state.withLock { $0.confirmedAt = LinkClock.now() }
        try await controller.send(.goodbye)
        await pause(200)
        XCTAssertTrue(cover.now.isUp, "锁没锁上还说不准")
        machine.setScreen(.unlocked)
        await expect("撤掉") { !cover.now.isUp }
        XCTAssertEqual(cover.now.wasLockedAtTheEnd, [true])
    }

    /// 换一台主控端接着用，桌面不能露出来。
    func testTakingOverKeepsTheScreenCovered() async throws {
        let me = try DeviceIdentity.temporary(), other = try DeviceIdentity.temporary(), machine = FakeHostMachine(), cover = FakeCover(on: machine)
        let host = try await startHost(trusting: [me, other], machine: machine)
        _ = try await connectAndCover(host, cover, as: me)
        let second = try await connect(other, to: host)
        await expect("新来的知道已经遮着") { self.states(second) == [.on] && second.pictures > 0 }
        XCTAssertTrue(cover.now.isUp)
        XCTAssertEqual(cover.now.launches, 1)
        XCTAssertEqual(machine.now.locks, 0)
    }

    /// 会话要一直告诉黑幕主控端还在，不然十秒后它自己就锁屏撤了。
    func testTheScreenStaysCoveredAsLongAsTheControllerIsThere() async throws {
        let me = try DeviceIdentity.temporary(), machine = FakeHostMachine(), cover = FakeCover(on: machine), host = try await startHost(trusting: [me], machine: machine)
        let controller = try await connectAndCover(host, cover, as: me)
        for _ in 0..<4 {
            let beats = cover.now.beats
            cover.state.withLock { $0.clockIsAheadBy += 4_000_000 }
            await expect("还在走") { cover.now.beats > beats }
        }
        XCTAssertTrue(cover.now.isUp)
        XCTAssertEqual(states(controller), [.off, .on])
    }

    /// 黑幕自己没了，屏又锁不上：桌面敞着，要像断开时没锁上一样提醒。
    func testCoverThatDiesOnAMacThatCannotLockIsReported() async throws {
        let me = try DeviceIdentity.temporary(), machine = FakeHostMachine(), cover = FakeCover(on: machine), host = try await startHost(trusting: [me], machine: machine)
        let controller = try await connectAndCover(host, cover, as: me)
        machine.arrange { $0.canLock = false }
        cover.die()
        await expect("说明没锁上") { self.states(controller) == [.off, .on, .failed(.interrupted)] && controller.problems.contains(.lockFailed) }
    }

    func testTakenBackByThePersonInFrontOfIt() async throws {
        let me = try DeviceIdentity.temporary(), machine = FakeHostMachine(), cover = FakeCover(on: machine), host = try await startHost(trusting: [me], machine: machine)
        let controller = try await connectAndCover(host, cover, as: me)
        cover.now.tell(.reply(.takenBack))
        cover.die()
        await expect("知道是那边的人收回的") { self.states(controller) == [.off, .on, .takenBack] }
        XCTAssertEqual(machine.now.locks, 1)
        try await controller.send(.setScreenCover(isOn: true))
        await expect("一阵子之内不能再遮") { self.states(controller).last == .failed(.takenBackRecently) }
        XCTAssertNil(controller.ending, "会话照常")
    }
}

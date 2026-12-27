import PeaceDeskCore
import PeaceDeskHostKit
import PeaceDeskLink
import PeaceDeskTestKit
import Foundation
import XCTest

/// 断开后多久锁屏。一分钟、五分钟不真的等，都当成睡过去了。
extension HostServerTests {
    private func hasMarker(_ host: Host) -> Bool { FileManager.default.fileExists(atPath: host.folder.appending(path: "session").path) }

    /// 连上以后主动断开，返回时会话已经收尾。
    private func leave(_ host: Host, as me: DeviceIdentity) async throws {
        let controller = try await connect(me, to: host)
        await expect("画面") { controller.pictures > 0 }
        try await controller.send(.goodbye)
        await expect("断开了") { host.status.controller == nil }
        controller.leave()
    }

    func testTheDelayIsRememberedAndOnlyKnownOnesAreAccepted() async throws {
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me]), controller = try await connect(me, to: host)
        await expect("连上就说现在是多久") { controller.messages.contains(.lockDelay(seconds: 0)) }
        XCTAssertEqual(controller.abilities?.contains(.lockDelay), true)
        for seconds in [-1, 59, 86_400, .max, 300] { try await controller.send(.setLockDelay(seconds: seconds)) }
        await expect("改好了就说一声") { controller.messages.contains(.lockDelay(seconds: 300)) }
        XCTAssertEqual(controller.messages.filter { if case .lockDelay = $0 { true } else { false } }, [.lockDelay(seconds: 0), .lockDelay(seconds: 300)])
        XCTAssertEqual(host.machine.now.lockDelay, 300)
    }

    func testLeavingLocksOnlyAfterTheChosenDelayEvenIfTheMacSleptThroughIt() async throws {
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me])
        host.machine.arrange { $0.lockDelay = 300 }
        try await leave(host, as: me)
        host.machine.arrange { $0.sleptFor = 200_000_000 }
        await pause(300)
        XCTAssertEqual(host.machine.now.locks, 0, "还没到五分钟")
        XCTAssertTrue(hasMarker(host), "这时崩溃或断电，下次启动要补锁")
        host.machine.arrange { $0.sleptFor = 300_000_000 }
        await expect("一醒来就锁") { host.machine.now.locks == 1 && !self.hasMarker(host) }
        await pause(200)
        XCTAssertEqual(host.machine.now.locks, 1)
    }

    func testComingBackDuringTheDelayKeepsTheScreenUnlocked() async throws {
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me])
        host.machine.arrange { $0.lockDelay = 2 }
        try await leave(host, as: me)
        let back = try await connect(me, to: host)
        await expect("又连上了") { back.pictures > 0 }
        await pause(2_300)
        XCTAssertEqual(host.machine.now.locks, 0)
        XCTAssertNotNil(host.status.controller)
        XCTAssertTrue(hasMarker(host), "标记没了，这次会话中途崩溃就没人补锁")
    }

    func testAnotherDeviceIsLetInOnlyAfterTheScreenIsLocked() async throws {
        let me = try DeviceIdentity.temporary(), other = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me, other])
        host.machine.arrange { ($0.lockDelay, $0.lockingTakes) = (300, .milliseconds(300)) }
        try await leave(host, as: me)
        let second = try await connect(other, to: host)
        await expect("换了一台") { host.status.controller?.name == "主控 2" && second.pictures > 0 }
        XCTAssertEqual(host.machine.now.locks, 1)
        XCTAssertFalse(second.messages.contains(.screen(.unlocked)), "桌面还敞着就让它进来了")
    }

    /// 他回到那台 Mac 前面，锁过又解开，正在用。
    func testAScreenLockedByHandDuringTheDelayIsNotLockedAgain() async throws {
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me])
        host.machine.arrange { $0.lockDelay = 300 }
        try await leave(host, as: me)
        host.machine.setScreen(.locked)
        await expect("不用再等着锁") { !self.hasMarker(host) }
        host.machine.setScreen(.unlocked)
        host.machine.arrange { $0.sleptFor = 400_000_000 }
        await pause(300)
        XCTAssertEqual(host.machine.now.locks, 0)
    }

    func testStoppingAndQuittingDoNotWaitForTheDelay() async throws {
        let me = try DeviceIdentity.temporary()
        for stop in [{ await $0.stopAccepting() }, { await $0.shutDown() }] as [@Sendable (HostServer) async -> Void] {
            let host = try await startHost(trusting: [me])
            host.machine.arrange { $0.lockDelay = 300 }
            try await leave(host, as: me)
            XCTAssertEqual(host.machine.now.locks, 0)
            await stop(host.server)
            XCTAssertEqual(host.machine.now.locks, 1, "没有人再管它了，桌面不能敞着")
            XCTAssertFalse(hasMarker(host))
        }
    }

    /// 到点了正在锁，被控端这时退出，要等锁完。
    func testQuittingWhileTheDelayedLockIsUnderWayWaitsForIt() async throws {
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me])
        host.machine.arrange { ($0.lockDelay, $0.lockingTakes) = (300, .milliseconds(800)) }
        try await leave(host, as: me)
        host.machine.arrange { $0.sleptFor = 400_000_000 }
        await pause(200)
        XCTAssertEqual(host.machine.now.locks, 0, "还没锁好")
        await host.server.shutDown()
        XCTAssertEqual(host.machine.now.locks, 1)
    }

    /// 选的是主动断开后多久。断网还是老规矩。
    func testTheDelayDoesNotApplyToALostConnection() async throws {
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me])
        host.machine.arrange { $0.lockDelay = 300 }
        let controller = try await connect(me, to: host)
        await expect("画面") { controller.pictures > 0 }
        controller.vanish()
        await expect("锁屏", within: 3) { host.machine.now.locks == 1 }
    }

    /// 断了三十秒，屏刚锁上，它又回来了，会话还是原来那个。
    func testComingBackRightAfterTheScreenWasLockedCountsAsAnUnfinishedSessionAgain() async throws {
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me]), controller = try await connect(me, to: host)
        await expect("画面") { controller.pictures > 0 }
        // 醒来以后要赶在它的下一个包前面看一眼，一次不一定赶得上。
        for _ in 0..<50 where host.machine.now.locks == 0 {
            host.machine.arrange { $0.sleptFor += 1_400_000 }
            await pause(120)
        }
        XCTAssertEqual(host.machine.now.locks, 1)
        await expect("标记没了，接下来崩溃就没人补锁") { self.hasMarker(host) }
        XCTAssertNotNil(host.status.controller)
    }

    /// 远端的人在画面里点了被控机菜单里的「断开」，这边不等。
    func testDisconnectingWithTheRemoteHandDoesNotWait() async throws {
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me])
        host.machine.arrange { $0.lockDelay = 300 }
        let controller = try await connect(me, to: host)
        await expect("画面") { controller.pictures > 0 }
        controller.input?.send(.button(0, isDown: true, clickCount: 1, at: PointerPosition(sequence: 1, x: 0.9, y: 0), flags: []))
        await expect("点击") { !host.machine.now.events.isEmpty }
        await host.server.disconnectController()
        XCTAssertEqual(host.machine.now.locks, 1)
    }

    func testAMacThatNeverLocksOffersNoDelayAndForgetsAPendingLock() async throws {
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me])
        host.machine.arrange { $0.lockDelay = 60 }
        try await leave(host, as: me)
        await host.server.setLocksWhenDisconnected(false)
        XCTAssertFalse(hasMarker(host), "没有要锁的了")
        host.machine.arrange { $0.sleptFor = 100_000_000 }
        await pause(200)
        XCTAssertEqual(host.machine.now.locks, 0)

        let controller = try await connect(me, to: host)
        try await controller.send(.setLockDelay(seconds: 300))
        await expect("画面") { controller.pictures > 0 }
        XCTAssertEqual(controller.abilities?.contains(.lockDelay), false)
        XCTAssertFalse(controller.messages.contains { if case .lockDelay = $0 { true } else { false } })
        XCTAssertEqual(host.machine.now.lockDelay, 60)
        try await controller.send(.goodbye)
        await expect("断开了") { host.status.controller == nil }
        await pause(200)
        XCTAssertEqual(host.machine.now.locks, 0)
    }
}

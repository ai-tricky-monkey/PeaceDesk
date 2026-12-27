import PeaceDeskCore
@testable import PeaceDeskHostKit
import PeaceDeskLink
import PeaceDeskTestKit
import Foundation
import XCTest

extension FakeHostMachine {
    /// 锁着的 Mac。`isBlank` 的那种，锁着就一张画面都没有。
    static func locked(isBlank: Bool) -> FakeHostMachine {
        let machine = FakeHostMachine()
        // 替身熄着屏就不出画面，又不许它点亮，正好拿来当。
        machine.arrange { ($0.screen, $0.isDisplayAsleep, $0.canWakeDisplay) = (.locked, isBlank, !isBlank) }
        return machine
    }
}

/// 有人连着的时候，顺手留意锁屏以后看不看得到画面。
extension HostServerTests {
    func testSeeingTheLockScreenIsNoted() async throws {
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me], machine: .locked(isBlank: false)), controller = try await connect(me, to: host)
        await expect("看得到") { host.status.isBlankWhenLocked == false }
        try await controller.send(.goodbye)
        await expect("只说这一次的，断开就没有了") { host.status.controller == nil && host.status.isBlankWhenLocked == nil }
    }

    func testALockScreenWithoutAPictureIsNotedUntilOneComes() async throws {
        let machine = FakeHostMachine.locked(isBlank: true)
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me], machine: machine), controller = try await connect(me, to: host)
        await expect("在取画面") { machine.now.captureTarget != nil }
        machine.report(.recovering)
        await expect("一直没有") { host.status.isBlankWhenLocked == true }
        XCTAssertEqual(controller.pictures, 0)
        machine.arrange { $0.isDisplayAsleep = false }
        machine.report(.running)
        await expect("又有了") { host.status.isBlankWhenLocked == false }
    }

    /// 断线的时候锁了屏，连回来窗口里还留着锁屏前的桌面。以前只说「画面正在恢复」，人对着它等一分多钟，其实要他换个办法去解锁。
    func testTheOtherMacIsToldThatTheLockScreenCannotBeSeen() async throws {
        let machine = FakeHostMachine.locked(isBlank: true)
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me], machine: machine), controller = try await connect(me, to: host)
        await expect("在取画面") { machine.now.captureTarget != nil }
        machine.report(.recovering)
        await expect("等够了就改口") { controller.problems == [.captureFailed] }
        XCTAssertTrue(controller.messages.contains(.problems([.pictureRecovering])), "没等够的时候还说正在恢复")
        XCTAssertEqual(host.status.problems, [.pictureRecovering], "这台 Mac 自己还在试，不说取不到，也不重新启动")
        XCTAssertEqual(machine.now.relaunches, 0)

        machine.arrange { $0.isDisplayAsleep = false }
        machine.setScreen(.unlocked)
        await expect("解开了") { controller.messages.contains(.screen(.unlocked)) }
        let messages = controller.messages, unlocked = try XCTUnwrap(messages.firstIndex(of: .screen(.unlocked)))
        XCTAssertEqual(messages[..<unlocked].last { if case .problems = $0 { true } else { false } }, .problems([.pictureRecovering]), "先改口，再说解了锁")
        machine.report(.running)
        await expect("好了") { controller.problems.isEmpty }
    }

    /// 没有画面，但怪不到锁屏头上。
    func testAPictureMissingForAnotherReasonSaysNothingAboutTheLock() async throws {
        let reasons: [(name: String, change: @Sendable (inout FakeHostMachine.State) -> Void, report: CaptureState?)] = [
            ("没有锁", { $0.screen = .unlocked }, .recovering), ("停在登录窗口", { $0.screen = .loginWindow }, .recovering), ("画面没有变，采集好好的", { _ in }, nil),
            ("有人点了停止共享", { _ in }, .stoppedByPerson), ("没有录屏授权", { $0.missingPermissions = [.screenRecordingDenied] }, .recovering),
        ]
        for (name, change, report) in reasons {
            let machine = FakeHostMachine.locked(isBlank: true)
            machine.arrange(change)
            let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me], machine: machine), controller = try await connect(me, to: host)
            await expect("在取画面") { machine.now.captureTarget != nil }
            if let report { machine.report(report) }
            await pause(1_000)
            XCTAssertNotNil(host.status.controller, name)
            XCTAssertNil(host.status.isBlankWhenLocked, name)
            controller.leave()
        }
    }

    /// 那边点了「关闭屏幕」：先锁上，再熄屏、停下采集。没有画面是人要的。
    func testTurningOffTheScreenSaysNothingAboutTheLock() async throws {
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me]), controller = try await connect(me, to: host)
        await expect("画面") { controller.pictures > 0 }
        try await controller.send(.power(.sleepDisplay))
        await expect("锁上了，也不采了") { host.machine.now.locks == 1 && host.machine.now.captureTarget == nil }
        await pause(1_000)
        XCTAssertNil(host.status.isBlankWhenLocked)
    }

    /// 断线以后自己锁上的，当时没有人在看。
    func testALockNobodyWatchesIsNotNoted() async throws {
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me]), controller = try await connect(me, to: host)
        await expect("画面") { controller.pictures > 0 }
        controller.vanish()
        await expect("自己锁上") { host.machine.now.locks == 1 }
        for _ in 0..<500 where host.status.controller != nil {
            XCTAssertNil(host.status.isBlankWhenLocked)
            await pause(10)
        }
        XCTAssertNil(host.status.controller, "等够了就结束")
    }
}

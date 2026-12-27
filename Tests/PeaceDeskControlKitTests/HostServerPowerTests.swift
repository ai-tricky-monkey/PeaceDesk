import PeaceDeskCore
import PeaceDeskHostKit
import PeaceDeskLink
import PeaceDeskTestKit
import Foundation
import XCTest

/// 关屏、睡眠、重启、关机，和替人解锁。
extension HostServerTests {
    private func power(_ controller: Controller) -> [PowerProgress] { controller.messages.compactMap { if case .power(let progress) = $0 { progress } else { nil } } }
    private func unlocks(_ controller: Controller) -> [UnlockResult] { controller.messages.compactMap { if case .unlock(let result) = $0 { result } else { nil } } }

    private func startLockedHost(_ arrange: @Sendable (inout FakeHostMachine.State) -> Void = { _ in }) async throws -> (Host, Controller) {
        let machine = FakeHostMachine()
        machine.setScreen(.locked)
        machine.arrange(arrange)
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me], machine: machine), controller = try await connect(me, to: host)
        await expect("画面") { controller.pictures > 0 }
        return (host, controller)
    }

    // MARK: 电源

    /// 关屏以后画面当然没了，采集别去把屏幕点亮。点完「关闭屏幕」手还在动鼠标，也不算有人要用。
    func testTurningOffTheScreenLocksFirstAndStaysDarkUntilSomeoneActs() async throws {
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me]), machine = host.machine, controller = try await connect(me, to: host)
        await expect("画面") { controller.pictures > 0 }
        XCTAssertEqual(controller.abilities?.contains(.power), true)
        try await controller.send(.power(.sleepDisplay))
        await expect("关了") { self.power(controller) == [.started] }
        XCTAssertEqual(machine.now.powerCommands, [.sleepDisplay])
        XCTAssertEqual(machine.now.screen, .locked)
        XCTAssertNil(machine.now.captureTarget)
        XCTAssertFalse(machine.now.isDisplayKeptAwake)

        let displays = machine.now.displays, moves = machine.now.moves.count
        machine.setDisplays([])
        controller.input?.movePointer(to: PointerPosition(sequence: 1, x: 0.2, y: 0.2))
        controller.input?.send(.releaseAll)
        await pause(500)
        XCTAssertTrue(machine.now.isDisplayAsleep)
        XCTAssertEqual(machine.now.moves.count, moves)
        XCTAssertNil(machine.now.virtualDisplay, "关着屏看不到显示器，不是没接")
        XCTAssertEqual(controller.problems, [])
        machine.setDisplays(displays)

        let pictures = controller.pictures
        for isDown in [true, false] { controller.input?.send(.key(code: 49, isDown: isDown, isRepeat: false, flags: [])) }
        await expect("按一下就亮，画面接着来") { !machine.now.isDisplayAsleep && machine.now.isDisplayKeptAwake && controller.pictures > pictures }
        XCTAssertEqual(machine.now.events, [], "这一下只用来点亮，打进密码框就多了一个空格")
        controller.input?.send(.key(code: 0, isDown: true, isRepeat: false, flags: []))
        controller.input?.movePointer(to: PointerPosition(sequence: 2, x: 0.3, y: 0.3))
        await expect("键盘鼠标又管用了") { machine.now.events == [.key(code: 0, isDown: true, isRepeat: false, flags: [])] && machine.now.moves.count > moves }
    }

    /// 最小化的窗口又打开了，就是有人要看。
    func testReopeningTheWindowTurnsTheScreenBackOn() async throws {
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me]), machine = host.machine, controller = try await connect(me, to: host)
        await expect("画面") { controller.pictures > 0 }
        try await controller.send(.power(.sleepDisplay))
        await expect("关了") { machine.now.isDisplayAsleep }
        try await controller.send(.show(StreamRequest(isWatching: false)))
        await pause(300)
        XCTAssertTrue(machine.now.isDisplayAsleep)
        try await controller.send(.show(StreamRequest()))
        await expect("亮了") { !machine.now.isDisplayAsleep && machine.now.captureTarget != nil }
    }

    /// 关着屏的时候网络断了一下，窗口自己连了回来。没有人要看，那边的屏幕不能跟着亮起来，再亮上一夜。
    func testReconnectingByItselfLeavesTheScreenOff() async throws {
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me]), machine = host.machine, controller = try await connect(me, to: host)
        await expect("画面") { controller.pictures > 0 }
        try await controller.send(.power(.sleepDisplay))
        await expect("关了") { self.power(controller) == [.started] }
        controller.vanish()
        let again = try await connect(me, to: host, isAutomatic: true)
        await expect("连回来了") { again.abilities != nil && host.status.controller != nil }
        await pause(500)
        XCTAssertTrue(machine.now.isDisplayAsleep)
        XCTAssertFalse(machine.now.isDisplayKeptAwake)
        XCTAssertNil(machine.now.captureTarget)
        XCTAssertEqual(again.problems, [])
        for isDown in [true, false] { again.input?.send(.key(code: 49, isDown: isDown, isRepeat: false, flags: [])) }
        await expect("按一下就亮，画面接着来") { !machine.now.isDisplayAsleep && machine.now.isDisplayKeptAwake && again.pictures > 0 }
        XCTAssertEqual(machine.now.events, [], "这一下只用来点亮")
    }

    /// 人自己来连的，就是要看。自己连回来的，隔得久了也得点亮：那边可能是重新打开的窗口，里面没有画面，人没有办法点亮它。
    func testConnectingByHandOrAfterALongTimeTurnsTheScreenBackOn() async throws {
        let me = try DeviceIdentity.temporary()
        for isAutomatic in [false, true] {
            let host = try await startHost(trusting: [me]), machine = host.machine, controller = try await connect(me, to: host)
            await expect("画面") { controller.pictures > 0 }
            try await controller.send(.power(.sleepDisplay))
            await expect("关了") { self.power(controller) == [.started] }
            controller.vanish()
            if isAutomatic { await expect("等不到它，不等了") { host.status.controller == nil } }
            let again = try await connect(me, to: host, isAutomatic: isAutomatic)
            await expect("亮了") { !machine.now.isDisplayAsleep && machine.now.isDisplayKeptAwake && again.pictures > 0 }
        }
    }

    func testNothingIsTurnedOffWhenTheScreenCannotBeLocked() async throws {
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me]), controller = try await connect(me, to: host)
        host.machine.arrange { $0.canLock = false }
        await expect("画面") { controller.pictures > 0 }
        try await controller.send(.power(.sleepDisplay))
        await expect("没做成") { self.power(controller) == [.failed] }
        try await controller.send(.power(.sleep))
        await expect("也没做成") { self.power(controller) == [.failed, .failed] }
        XCTAssertEqual(host.machine.now.powerCommands, [], "锁不上就关屏，桌面还敞着，人却以为没事了")
        XCTAssertNotNil(host.machine.now.captureTarget)
        await expect("说明没锁上") { controller.problems.contains(.lockFailed) }
    }

    func testAMacThatRefusesToSleepGoesOnShowingItsPicture() async throws {
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me]), controller = try await connect(me, to: host)
        host.machine.arrange { $0.powerAnswers = [.sleep: .committed] }
        await expect("画面") { controller.pictures > 0 }
        try await controller.send(.power(.sleep))
        await expect("要睡了") { self.power(controller) == [.committed] }
        XCTAssertEqual(host.machine.now.screen, .locked)
        host.machine.reportPower(.failed)
        await expect("没睡成，画面回来") { self.power(controller) == [.committed, .failed] && host.machine.now.captureTarget != nil && !host.machine.now.isDisplayAsleep }
    }

    /// 点了「睡眠」就关窗口，那边还在锁屏。锁完照样要睡。
    func testClosingTheWindowRightAfterAskingForSleepStillPutsTheMacToSleep() async throws {
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me]), controller = try await connect(me, to: host)
        host.machine.arrange { $0.lockingTakes = .milliseconds(300) }
        await expect("画面") { controller.pictures > 0 }
        try await controller.send(.power(.sleep))
        try await controller.send(.goodbye)
        await expect("睡了") { host.machine.now.powerCommands == [.sleep] && host.status.controller == nil }
        await pause(300)
        XCTAssertEqual(host.machine.now.screen, .locked)
        XCTAssertTrue(host.machine.now.isDisplayAsleep)
        XCTAssertNil(host.machine.now.captureTarget)
    }

    /// 还在为「睡眠」锁屏，又改点了「重启」。以后一次为准，别一边重启一边睡过去；前一次没锁上，也别说成重启没成功。
    func testALaterCommandReplacesOneThatIsStillLockingTheScreen() async throws {
        let me = try DeviceIdentity.temporary()
        for canLock in [true, false] {
            let host = try await startHost(trusting: [me]), controller = try await connect(me, to: host)
            host.machine.arrange { ($0.lockingTakes, $0.canLock) = (.milliseconds(300), canLock) }
            await expect("画面") { controller.pictures > 0 }
            try await controller.send(.power(.sleep))
            try await controller.send(.power(.restart))
            await expect("锁完了") { canLock ? host.machine.now.locks == 1 : controller.problems.contains(.lockFailed) }
            await pause(200)
            XCTAssertEqual(host.machine.now.powerCommands, [.restart])
            XCTAssertEqual(power(controller), [.started])
            XCTAssertNotNil(host.machine.now.captureTarget, "有应用拦着时要在画面里点")
        }
    }

    /// 有应用在问要不要保存，人要在画面里处理，所以不先锁屏。停不下来以后，它退出或人走开都不再去锁，免得拖住它。
    func testRestartingReportsEachStepAndIsNotHeldUpByLocking() async throws {
        let me = try DeviceIdentity.temporary()
        for isQuitting in [true, false] {
            let host = try await startHost(trusting: [me]), machine = host.machine, controller = try await connect(me, to: host)
            await expect("画面") { controller.pictures > 0 }
            try await controller.send(.power(.restart))
            await expect("开始了") { self.power(controller) == [.started] }
            XCTAssertEqual(machine.now.powerCommands, [.restart])
            machine.reportPower(.waitingForApps)
            await expect("有应用拦着") { self.power(controller) == [.started, .waitingForApps] }
            XCTAssertEqual(machine.now.screen, .unlocked)
            XCTAssertNotNil(machine.now.captureTarget)
            machine.reportPower(.committed)
            await expect("停不下来了") { self.power(controller) == [.started, .waitingForApps, .committed] }
            await pause(100)
            if isQuitting {
                await host.server.shutDown()
                await expect("过一会儿它就回来") { controller.ending == .hostQuit }
            } else {
                try await controller.send(.goodbye)
                await expect("走了") { host.status.controller == nil }
                await pause(100)
            }
            XCTAssertEqual(machine.now.locks, 0)
            XCTAssertFalse(FileManager.default.fileExists(atPath: host.folder.appending(path: "session").path), "再开机登录以后，别又锁一次")
        }
    }

    /// 会自动登录的 Mac，重启完直接就是桌面，锁屏管不到那时候。人在哪一步走的，都要留着记号，它一回来就先锁上。
    func testAMacThatLogsInByItselfIsLockedAfterARestart() async throws {
        let me = try DeviceIdentity.temporary()
        for leaving in [.started, .committed, nil] as [PowerProgress?] {
            let machine = FakeHostMachine()
            machine.arrange { $0.logsInAutomatically = true }
            let host = try await startHost(trusting: [me], machine: machine), controller = try await connect(me, to: host)
            await expect("画面") { controller.pictures > 0 }
            try await controller.send(.power(.restart))
            await expect("开始了") { self.power(controller) == [.started] }
            if leaving == .started {
                try await controller.send(.goodbye)
                await expect("走了，锁上了") { host.status.controller == nil && machine.now.locks == 1 }
            } else {
                machine.reportPower(.committed)
                await expect("停不下来了") { self.power(controller) == [.started, .committed] }
                if leaving == .committed {
                    try await controller.send(.goodbye)
                    await expect("走了") { host.status.controller == nil }
                }
            }
            await host.server.shutDown()
            let isMarked = FileManager.default.fileExists(atPath: host.folder.appending(path: "session").path), locks = machine.now.locks
            XCTAssertTrue(isMarked)

            machine.setScreen(.unlocked)
            _ = try await startHost(trusting: [me], machine: machine, unfinished: isMarked)
            XCTAssertEqual(machine.now.locks, locks + 1, "开机登录以后先锁上")
        }
    }

    /// 没有重启成，就和平常一样：锁上了，下次启动不用再锁一次。
    func testARestartThatWasCancelledLeavesNothingToLockLater() async throws {
        let machine = FakeHostMachine()
        machine.arrange { $0.logsInAutomatically = true }
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me], machine: machine), controller = try await connect(me, to: host)
        await expect("画面") { controller.pictures > 0 }
        try await controller.send(.power(.restart))
        await expect("开始了") { self.power(controller) == [.started] }
        machine.reportPower(.cancelled)
        await expect("取消了") { self.power(controller) == [.started, .cancelled] }
        try await controller.send(.goodbye)
        await expect("走了，锁上了") { host.status.controller == nil && machine.now.locks == 1 }
        await expect("收好尾了") { !FileManager.default.fileExists(atPath: host.folder.appending(path: "session").path) }
    }

    /// 中途取消了，或者只是发过一次重启，之后退出还得照样锁屏。
    func testQuittingStillLocksWhenARestartWasCancelled() async throws {
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me]), controller = try await connect(me, to: host)
        await expect("画面") { controller.pictures > 0 }
        try await controller.send(.power(.shutDown))
        await expect("开始了") { self.power(controller) == [.started] }
        host.machine.reportPower(.cancelled)
        await expect("取消了") { self.power(controller) == [.started, .cancelled] }
        await host.server.shutDown()
        XCTAssertEqual(host.machine.now.locks, 1)
    }

    func testAMacWithoutTheseAbilitiesSaysSoAndIgnoresTheRequests() async throws {
        let machine = FakeHostMachine()
        machine.arrange { ($0.supportsPowerCommands, $0.supportsUnlocking) = (false, false) }
        let me = try DeviceIdentity.temporary(), host = try await startHost(trusting: [me], machine: machine), controller = try await connect(me, to: host)
        await expect("画面") { controller.pictures > 0 }
        XCTAssertEqual(controller.abilities?.isDisjoint(with: [.power, .unlock]), true)
        try await controller.send(.power(.restart))
        await pause(200)
        XCTAssertEqual(power(controller), [])
        XCTAssertNotNil(host.status.controller)
    }

    // MARK: 替人解锁

    func testUnlockingTypesThePasswordWithoutLeavingATrace() async throws {
        let (host, controller) = try await startLockedHost()
        XCTAssertEqual(controller.abilities?.contains(.unlock), true)
        try await controller.send(.unlock(password: Data("open sesame".utf8)))
        await expect("解开了") { self.unlocks(controller) == [.unlocked] && controller.messages.last { if case .screen = $0 { true } else { false } } == .screen(.unlocked) }
        XCTAssertEqual(host.machine.now.submittedPasswords, ["open sesame"])
        XCTAssertEqual(host.machine.now.events, [], "密码不走普通的按键")
        try await controller.send(.unlock(password: Data("open sesame".utf8)))
        await expect("已经开着") { self.unlocks(controller) == [.unlocked, .notLocked] }
        XCTAssertEqual(host.machine.now.submittedPasswords.count, 1)
        await host.server.shutDown()
        XCTAssertFalse(host.log.contains("sesame"))
    }

    /// 再错几次，系统会让人等上几分钟。
    func testAWrongPasswordIsTypedOnlyOncePerLock() async throws {
        let (host, controller) = try await startLockedHost()
        for count in 1...2 {
            try await controller.send(.unlock(password: Data("wrong".utf8)))
            await expect("密码不对") { self.unlocks(controller) == Array(repeating: .rejected, count: count) }
        }
        XCTAssertEqual(host.machine.now.submittedPasswords, ["wrong"])
        XCTAssertEqual(host.machine.now.screen, .locked)

        host.machine.setScreen(.unlocked)
        await pause(100)
        host.machine.setScreen(.locked)
        try await controller.send(.unlock(password: Data("open sesame".utf8)))
        await expect("人自己解开过，再锁上就又能替他打") { self.unlocks(controller).last == .unlocked }
    }

    func testNothingIsTypedWithoutAPasswordFieldOrThePermission() async throws {
        let (host, controller) = try await startLockedHost { $0.showsPasswordField = false }
        try await controller.send(.unlock(password: Data("open sesame".utf8)))
        await expect("密码框没出来") { self.unlocks(controller) == [.notReady] }
        XCTAssertEqual(host.machine.now.passwordField, "")

        let (blocked, other) = try await startLockedHost { $0.missingPermissions = [.accessibilityDenied] }
        XCTAssertEqual(other.abilities?.contains(.unlock), false)
        try await other.send(.unlock(password: Data("open sesame".utf8)))
        await expect("打不进字") { self.unlocks(other) == [.notReady] }
        XCTAssertEqual(blocked.machine.now.submittedPasswords, [])
    }

    /// 画面和键鼠断着，只剩控制通道。这时解开的话，断线后该锁的那一次可能已经过去，桌面就一直敞着。
    func testNothingIsUnlockedWhileTheControllerIsGone() async throws {
        let (host, controller) = try await startLockedHost()
        controller.vanish()
        await pause(700)
        try await controller.send(.unlock(password: Data("open sesame".utf8)))
        await expect("不打") { self.unlocks(controller) == [.notReady] }
        XCTAssertEqual(host.machine.now.submittedPasswords, [])
    }

    /// 人看到锁屏界面，习惯性地自己也打起字来。混在一起就白白错一次。
    func testKeysPressedWhileThePasswordIsTypedAreNotMixedIn() async throws {
        let (host, controller) = try await startLockedHost { $0.unlockTiming.betweenKeys = 60_000 }
        controller.input?.send(.key(code: 56, isDown: true, isRepeat: false, flags: .shift))
        await expect("按着 ⇧") { host.machine.now.events.count == 1 }
        try await controller.send(.unlock(password: Data("open sesame".utf8)))
        await expect("正在打") { !host.machine.now.passwordField.isEmpty }
        XCTAssertEqual(host.machine.now.events.last, .key(code: 56, isDown: false, isRepeat: false, flags: []), "按着的键先抬起来")
        for isDown in [true, false] { controller.input?.send(.key(code: 0, isDown: isDown, isRepeat: false, flags: [])) }
        await expect("解开了") { self.unlocks(controller) == [.unlocked] }
        XCTAssertEqual(host.machine.now.events.count, 2)
        controller.input?.send(.key(code: 1, isDown: true, isRepeat: false, flags: []))
        await expect("之后照常打字") { host.machine.now.events.last == .key(code: 1, isDown: true, isRepeat: false, flags: []) }
    }

    /// 按了回车就走。这时屏还锁着，马上去锁等于没锁，过一会儿桌面就敞开了，也没有人在。
    func testLeavingRightAfterUnlockingDoesNotLeaveTheDesktopOpen() async throws {
        let (host, controller) = try await startLockedHost { $0.unlockingTakes = .milliseconds(200) }
        try await controller.send(.unlock(password: Data("open sesame".utf8)))
        await expect("回车按了") { !host.machine.now.submittedPasswords.isEmpty }
        try await controller.send(.goodbye)
        await expect("锁屏") { host.machine.now.locks == 1 }
        await pause(400)
        XCTAssertEqual(host.machine.now.screen, .locked)
    }

    /// 密码是人自己在画面里打的也一样：回车按了，那边还在验证，屏看着锁着，窗口就关了。
    func testLeavingRightAfterPressingEnterDoesNotLeaveTheDesktopOpen() async throws {
        for lockDelay in [0, 300] {
            let (host, controller) = try await startLockedHost { $0.lockDelay = lockDelay }, machine = host.machine
            try await pressEnter(controller, on: host)
            try await controller.send(.goodbye)
            await pause(200)
            machine.setScreen(.unlocked)
            if lockDelay > 0 {
                await expect("断开了") { host.status.controller == nil }
                await pause(200)
                XCTAssertEqual(machine.now.screen, .unlocked, "还没到五分钟")
                XCTAssertTrue(FileManager.default.fileExists(atPath: host.folder.appending(path: "session").path), "还得有人记着去锁")
                await host.server.stopAccepting()
            }
            await expect("锁屏") { machine.now.screen == .locked }
            await pause(200)
            XCTAssertEqual(machine.now.screen, .locked)
        }
    }

    /// 刚按了回车就关窗口，马上又连回来：桌面归新的会话管，别在他面前又锁一次。
    func testComingBackWhileThePasswordIsCheckedKeepsTheDesktopOpen() async throws {
        let me = try DeviceIdentity.temporary(), machine = FakeHostMachine()
        machine.setScreen(.locked)
        let host = try await startHost(trusting: [me], machine: machine), first = try await connect(me, to: host)
        await expect("画面") { first.pictures > 0 }
        try await pressEnter(first, on: host)
        try await first.send(.goodbye)
        await expect("断开了") { host.status.controller == nil }
        let second = try await connect(me, to: host)
        await expect("又连上了") { second.pictures > 0 }
        machine.setScreen(.unlocked)
        await pause(1_000)
        XCTAssertEqual(machine.now.locks, 0)
        try await second.send(.goodbye)
        await expect("这回真的走了") { machine.now.screen == .locked && machine.now.locks == 1 }
    }

    /// 按了回车就点「锁屏」或者「睡眠」，睡眠还可能点完就关窗口：密码验证完桌面才敞开，不能就这样睡过去。
    func testSleepingRightAfterPressingEnterDoesNotLeaveTheDesktopOpen() async throws {
        for messages in [[.lockScreen], [.power(.sleep)], [.power(.sleep), .goodbye]] as [[ControllerMessage]] {
            let (host, controller) = try await startLockedHost(), machine = host.machine
            try await pressEnter(controller, on: host)
            for message in messages { try await controller.send(message) }
            await pause(200)
            XCTAssertEqual(machine.now.powerCommands, [], "锁没锁上还说不准")
            machine.setScreen(.unlocked)
            await expect("锁屏") { machine.now.screen == .locked }
            if messages != [.lockScreen] { await expect("再睡") { machine.now.powerCommands == [.sleep] } }
        }
    }

    private func pressEnter(_ controller: Controller, on host: Host) async throws {
        for isDown in [true, false] { controller.input?.send(.key(code: 36, isDown: isDown, isRepeat: false, flags: [])) }
        await expect("回车到了") { host.machine.now.events.count == 2 }
    }

    func testLeavingOrLockingWhileThePasswordIsTypedStopsIt() async throws {
        for message in [ControllerMessage.goodbye, .lockScreen] {
            let (host, controller) = try await startLockedHost { $0.unlockTiming.betweenKeys = 100_000 }
            try await controller.send(.unlock(password: Data("open sesame".utf8)))
            await expect("正在打") { !host.machine.now.passwordField.isEmpty }
            try await controller.send(message)
            await expect("锁屏") { host.machine.now.locks == 1 }
            await pause(300)
            XCTAssertEqual(host.machine.now.submittedPasswords, [], "没打完，不能按回车")
            XCTAssertEqual(host.machine.now.screen, .locked)
        }
    }
}

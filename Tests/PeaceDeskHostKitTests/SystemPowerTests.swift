import PeaceDeskCore
import Synchronization
import XCTest
@testable import PeaceDeskHostKit

/// 重启、关机、睡眠都不真的做，只看交给系统的是什么、怎么报进度。
final class SystemPowerTests: SystemTestCase {
    private final class FakeMac: Sendable {
        struct State {
            var logouts: [Int32] = [], sleeps = 0, displaySleeps = 0
            var agrees = true
            var notify: (@Sendable (PowerProgress) -> Void)?
        }
        let state = Mutex(State())
        var now: State { state.withLock { $0 } }

        func post(_ progress: PowerProgress) { now.notify?(progress) }

        func power(untilFailed: Duration = .seconds(5)) -> SystemPower {
            SystemPower(system: .init(
                startLogout: { type in self.state.withLock { $0.logouts.append(type) } },
                observeLogout: { notify in
                    self.state.withLock { $0.notify = notify }
                    return { self.state.withLock { $0.notify = nil } }
                },
                sleep: { self.state.withLock { $0.sleeps += 1; return $0.agrees } },
                sleepDisplay: { self.state.withLock { $0.displaySleeps += 1; return $0.agrees } }
            ), untilFailed: untilFailed, untilHeard: .milliseconds(50))
        }
    }

    private let mac = FakeMac()

    /// 2 是重启，3 是关机，弄反了就开不了机。
    func testRestartAndShutDownAreNotMixedUp() async throws {
        for (command, type) in [(PowerCommand.restart, 2), (.shutDown, 3)] as [(PowerCommand, Int32)] {
            let progress = mac.power().carryOut(command)
            try await waitUntil { mac.now.logouts.last == type }
            _ = progress
        }
        XCTAssertEqual(mac.now.logouts, [2, 3])
        XCTAssertEqual(mac.now.sleeps, 0)
    }

    func testStepsAreReportedUntilItCannotBeStopped() async throws {
        let progress = mac.power().carryOut(.restart)
        try await waitUntil { !mac.now.logouts.isEmpty }
        for step in [PowerProgress.started, .waitingForApps, .started, .committed, .started] { mac.post(step) }
        var steps: [PowerProgress] = []
        for await step in progress { steps.append(step) }
        XCTAssertEqual(steps, [.started, .waitingForApps, .started, .committed])
        XCTAssertNil(mac.now.notify, "没有可听的了")
    }

    func testCancellingEndsTheReport() async throws {
        let progress = mac.power().carryOut(.shutDown)
        try await waitUntil { !mac.now.logouts.isEmpty }
        for step in [PowerProgress.started, .cancelled] { mac.post(step) }
        var steps: [PowerProgress] = []
        for await step in progress { steps.append(step) }
        XCTAssertEqual(steps, [.started, .cancelled])
    }

    /// 接口的返回值永远是成功，没有动静就是没成。只是慢的，之后还会纠正过来。
    func testSilenceMeansFailureUntilTheSystemSpeaksUp() async throws {
        var steps = mac.power(untilFailed: .milliseconds(50)).carryOut(.restart).makeAsyncIterator()
        let first = await steps.next()
        XCTAssertEqual(first, .failed)
        mac.post(.started)
        let second = await steps.next()
        XCTAssertEqual(second, .started)
    }

    func testNoFailureIsReportedOnceSomethingHappened() async throws {
        let progress = mac.power(untilFailed: .milliseconds(50)).carryOut(.restart)
        mac.post(.started)
        try await Task.sleep(for: .milliseconds(200))
        mac.post(.committed)
        var steps: [PowerProgress] = []
        for await step in progress { steps.append(step) }
        XCTAssertEqual(steps, [.started, .committed])
    }

    func testNobodyListeningStopsWatchingTheSystem() async throws {
        let progress = mac.power().carryOut(.restart)
        let listening = Task { for await _ in progress {} }
        XCTAssertNotNil(mac.now.notify)
        listening.cancel()
        try await waitUntil { mac.now.notify == nil }
    }

    /// 睡下去网就断了，要先说一声。
    func testSleepingIsAnnouncedBeforeItHappens() async throws {
        var steps = mac.power().carryOut(.sleep).makeAsyncIterator()
        let first = await steps.next()
        XCTAssertEqual(first, .committed)
        XCTAssertEqual(mac.now.sleeps, 0)
        let next = await steps.next()
        XCTAssertNil(next)
        XCTAssertEqual(mac.now.sleeps, 1)
    }

    /// 人发完命令就走，会话没了，也要照样做完。
    func testLeavingRightAwayDoesNotCancelTheCommand() async throws {
        for command in [PowerCommand.sleep, .sleepDisplay] {
            let progress = mac.power().carryOut(command)
            let listening = Task { for await _ in progress {} }
            listening.cancel()
        }
        try await waitUntil { mac.now.sleeps == 1 && mac.now.displaySleeps == 1 }
    }

    func testARefusalIsReported() async throws {
        mac.state.withLock { $0.agrees = false }
        for (command, expected) in [(PowerCommand.sleep, [PowerProgress.committed, .failed]), (.sleepDisplay, [.failed])] {
            var steps: [PowerProgress] = []
            for await step in mac.power().carryOut(command) { steps.append(step) }
            XCTAssertEqual(steps, expected)
        }
    }

    func testTurningOffTheScreen() async throws {
        var steps: [PowerProgress] = []
        for await step in mac.power().carryOut(.sleepDisplay) { steps.append(step) }
        XCTAssertEqual(steps, [.started])
        XCTAssertEqual(mac.now.logouts, [])
    }
}

final class LockDelaySettingTests: SystemTestCase {
    func testTheDelayIsRememberedAcrossLaunches() {
        let url = temporaryDirectory().appending(path: "lock-delay")
        XCTAssertEqual(LockDelaySetting(url: url).seconds, 0, "没改过就是马上锁")
        for seconds in [300, 60, 0] {
            LockDelaySetting(url: url).save(seconds)
            XCTAssertEqual(LockDelaySetting(url: url).seconds, seconds)
        }
    }

    /// 文件坏了宁可马上锁，不能变成很久不锁。
    func testAnythingUnexpectedMeansLockingAtOnce() throws {
        let folder = temporaryDirectory(), url = folder.appending(path: "lock-delay")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for text in ["", "abc", "86400", "-60", "60 60"] {
            try Data(text.utf8).write(to: url)
            XCTAssertEqual(LockDelaySetting(url: url).seconds, 0, text)
        }
    }

    /// 主控端看到的必须是真的。
    func testADelayThatCouldNotBeSavedStaysAsItWas() throws {
        let blocked = temporaryDirectory()
        try Data().write(to: blocked)
        let setting = LockDelaySetting(url: blocked.appending(path: "lock-delay"))
        setting.save(300)
        XCTAssertEqual(setting.seconds, 0)
    }
}

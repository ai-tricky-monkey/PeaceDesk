import ScreenCaptureKit
import XCTest
@testable import PeaceDeskHostKit

final class CaptureRecoveryTests: XCTestCase {
    private typealias Step = CaptureRecovery.Step
    private var recovery = CaptureRecovery()
    private var now: UInt64 = 1_000_000_000

    private static let second: UInt64 = 1_000_000

    /// 到下一个该醒来的时刻，返回等了多久和要做什么。
    private func waitForNextStep() throws -> (waited: UInt64, steps: [Step]) {
        let begin = now
        for _ in 0..<10 {
            now = max(now, try XCTUnwrap(recovery.wakeAt, "没有安排下一步"))
            let steps = recovery.tick(at: now)
            if !steps.isEmpty { return (now - begin, steps) }
        }
        throw XCTestError(.timeoutWhileWaiting)
    }

    private func startRunning() {
        XCTAssertEqual(recovery.restart(at: now), [.discard, .report(.recovering), .open])
        now += 300_000
        XCTAssertEqual(recovery.gotFrame(at: now), [.report(.running)])
    }

    /// 稳定运行期间画面一直在动。
    private func keepRunning(for duration: UInt64) {
        let end = now + duration
        while now < end {
            now += 100_000
            XCTAssertEqual(recovery.gotFrame(at: now), [])
            XCTAssertEqual(recovery.tick(at: now), [])
        }
    }

    func testReportsRunningOnlyWhenTheFirstFrameArrives() {
        startRunning()
        XCTAssertEqual(recovery.gotFrame(at: now + 8_000), [], "同一个状态只报一次")
    }

    func testRebuildThrowsAwayAHealthyPicture() {
        startRunning()
        XCTAssertEqual(recovery.restart(at: now), [.discard, .report(.recovering), .open])
        XCTAssertEqual(recovery.gotFrame(at: now + 200_000), [.report(.running)])
    }

    func testEnvironmentChangeRebuildsWithoutWaitingForAnError() throws {
        startRunning()
        XCTAssertEqual(recovery.environmentChanged(at: now), [.discard, .report(.recovering)], "旧画面立刻作废")
        // 锁屏、熄屏、换布局的通知会接连来，并成一次重建，也不能因为一直来就一直不建。
        for _ in 0..<4 {
            now += 50_000
            XCTAssertEqual(recovery.environmentChanged(at: now), [.discard])
        }
        let next = try waitForNextStep()
        XCTAssertEqual(next.steps, [.open])
        XCTAssertLessThanOrEqual(next.waited + 200_000, 300_000)
        XCTAssertEqual(recovery.gotFrame(at: now + 200_000), [.report(.running)])
    }

    func testRetriesWithGrowingDelaysAndCallsItBrokenAfterSixFailedRebuilds() throws {
        startRunning()
        keepRunning(for: 11 * Self.second)
        XCTAssertEqual(recovery.failed(.other, at: now), [.discard, .report(.recovering)])
        for delay in [250_000, 1_000_000, 2_000_000, 4_000_000, 8_000_000] as [UInt64] {
            let next = try waitForNextStep()
            XCTAssertEqual(next.waited, delay)
            XCTAssertEqual(next.steps, [.open])
            XCTAssertEqual(recovery.failed(.other, at: now), [.discard])
        }
        var next = try waitForNextStep()
        XCTAssertEqual(next.waited, 15 * Self.second)
        XCTAssertEqual(next.steps, [.open])
        XCTAssertEqual(recovery.failed(.other, at: now), [.discard, .report(.failed(.captureFailed))])

        // 应用没有重启的话接着试。
        next = try waitForNextStep()
        XCTAssertEqual(next.waited, 15 * Self.second)
        XCTAssertEqual(next.steps, [.open])
        XCTAssertEqual(recovery.failed(.other, at: now), [.discard])
        _ = try waitForNextStep()
        XCTAssertEqual(recovery.gotFrame(at: now), [.report(.running)])
    }

    func testStreamThatNeverGivesAFirstFrameCountsAsFailed() throws {
        XCTAssertEqual(recovery.restart(at: now).last, .open)
        let next = try waitForNextStep()
        XCTAssertLessThanOrEqual(next.waited, 5 * Self.second)
        XCTAssertEqual(next.steps, [.discard])
        XCTAssertEqual(try waitForNextStep().steps, [.open])
    }

    /// 能出一两帧、马上又断的流不算好了，否则会每 0.25 秒重建一次，永远不说它坏了。
    func testStreamThatDiesRightAfterStartingStillCountsAsFailing() throws {
        startRunning()
        for attempt in 1...10 {
            now += 500_000
            XCTAssertEqual(recovery.failed(.other, at: now).contains(.report(.failed(.captureFailed))), attempt >= 6, "第 \(attempt) 次")
            XCTAssertEqual(try waitForNextStep().steps, [.open])
            XCTAssertEqual(recovery.gotFrame(at: now), [.report(.running)])
        }
    }

    func testRunningForAWhileForgetsEarlierFailures() throws {
        XCTAssertEqual(recovery.restart(at: now).last, .open)
        for _ in 0..<4 {
            _ = recovery.failed(.other, at: now)
            _ = try waitForNextStep()
        }
        XCTAssertEqual(recovery.gotFrame(at: now), [.report(.running)])
        keepRunning(for: 11 * Self.second)
        _ = recovery.failed(.other, at: now)
        XCTAssertEqual(try waitForNextStep().waited, 250_000)
    }

    /// −3817 是人在菜单栏点了停止，−3801 是没授权：自己重试只会跟人对着干，或者反复弹窗。
    func testDoesNotRetryAfterBeingRefused() throws {
        for (failure, state) in [(CaptureFailure.denied, CaptureState.failed(.screenRecordingDenied)), (.stoppedByPerson, .stoppedByPerson)] {
            recovery = CaptureRecovery()
            startRunning()
            XCTAssertEqual(recovery.failed(failure, at: now), [.discard, .report(state)])
            XCTAssertTrue(recovery.isRefused)
            XCTAssertNil(recovery.wakeAt)
            XCTAssertEqual(recovery.environmentChanged(at: now + 1), [], "锁一次屏不等于同意了")
            XCTAssertEqual(recovery.tick(at: now + 3_600 * Self.second), [])

            // 对面的人明确要求时再试。
            XCTAssertEqual(recovery.restart(at: now), [.discard, .report(.recovering), .open])
            XCTAssertFalse(recovery.isRefused)
        }
    }

    func testWakesTheDisplayAndWaitsUpToThreeSecondsForIt() throws {
        startRunning()
        _ = recovery.environmentChanged(at: now)
        XCTAssertEqual(try waitForNextStep().steps, [.open])
        let begin = now
        XCTAssertEqual(recovery.failed(.noDisplay, at: now), [.discard, .wakeDisplay])
        var steps: [Step] = []
        while !steps.contains(.report(.failed(.noDisplay))) {
            guard now < begin + 4 * Self.second else { return XCTFail("一直不说没有屏") }
            XCTAssertEqual(try waitForNextStep().steps, [.open], "等的时候要一直重新列")
            now += 20_000
            steps = recovery.failed(.noDisplay, at: now)
            XCTAssertFalse(steps.contains(.wakeDisplay), "一次只点亮一回")
        }
        XCTAssertGreaterThanOrEqual(now, begin + 3 * Self.second)

        // 还没有就一直看着，出现后自己恢复。
        for _ in 0..<60 {
            XCTAssertEqual(try waitForNextStep().steps, [.open])
            XCTAssertEqual(recovery.failed(.noDisplay, at: now), [.discard])
        }
        XCTAssertEqual(try waitForNextStep().steps, [.open])
        XCTAssertEqual(recovery.gotFrame(at: now), [.report(.running)])
    }

    func testWakesTheDisplayAgainTheNextTimeItGoesMissing() throws {
        XCTAssertEqual(recovery.restart(at: now).last, .open)
        XCTAssertEqual(recovery.failed(.noDisplay, at: now), [.discard, .wakeDisplay])
        _ = try waitForNextStep()
        XCTAssertEqual(recovery.gotFrame(at: now), [.report(.running)])
        XCTAssertEqual(recovery.failed(.noDisplay, at: now), [.discard, .wakeDisplay, .report(.recovering)])
        _ = try waitForNextStep()
        XCTAssertEqual(recovery.failed(.other, at: now), [.discard], "屏找到了，是别的地方坏了")
        _ = try waitForNextStep()
        XCTAssertEqual(recovery.failed(.noDisplay, at: now), [.discard, .wakeDisplay])
    }

    func testMissingDisplayIsNotABrokenCapture() throws {
        XCTAssertEqual(recovery.restart(at: now).last, .open)
        for _ in 0..<100 {
            XCTAssertFalse(recovery.failed(.noDisplay, at: now).contains(.report(.failed(.captureFailed))))
            _ = try waitForNextStep()
        }
    }

    /// 有的 Mac（比如合着盖子）一点亮就反复说「醒了」「睡了」。每次都从头等三秒，就永远报不出没有屏，还会不停地去点亮。
    func testDisplayChangesDuringTheSearchDoNotStartItOver() throws {
        XCTAssertEqual(recovery.restart(at: now).last, .open)
        XCTAssertEqual(recovery.failed(.noDisplay, at: now), [.discard, .wakeDisplay])
        var steps: [Step] = []
        for _ in 0..<40 {
            steps += recovery.environmentChanged(at: now)
            let next = try waitForNextStep()
            XCTAssertLessThanOrEqual(next.waited, 250_000, "有变化就马上再看一眼")
            XCTAssertEqual(next.steps, [.open])
            steps += recovery.failed(.noDisplay, at: now)
        }
        XCTAssertEqual(steps.filter { $0 != .discard }, [.report(.failed(.noDisplay))])
    }

    /// 对面的人要求重建时像第一次那样来：不接着以前的账等很久、数到放弃，屏也要重新点亮。
    func testAskingAgainStartsOver() throws {
        XCTAssertEqual(recovery.restart(at: now).last, .open)
        for _ in 0..<5 {
            _ = recovery.failed(.other, at: now)
            _ = try waitForNextStep()
        }
        XCTAssertEqual(recovery.restart(at: now), [.discard, .open])
        XCTAssertEqual(recovery.failed(.other, at: now), [.discard])
        XCTAssertEqual(try waitForNextStep().waited, 250_000)

        XCTAssertEqual(recovery.failed(.noDisplay, at: now), [.discard, .wakeDisplay])
        now += 5 * Self.second
        XCTAssertEqual(recovery.failed(.noDisplay, at: now), [.discard, .report(.failed(.noDisplay))])
        XCTAssertEqual(recovery.restart(at: now), [.discard, .report(.recovering), .open])
        XCTAssertEqual(recovery.failed(.noDisplay, at: now), [.discard, .wakeDisplay])
    }

    // MARK: 无声停住

    func testChecksAStillPictureEveryFiveSeconds() throws {
        startRunning()
        for _ in 0..<3 {
            let next = try waitForNextStep()
            XCTAssertEqual(next.waited, 5 * Self.second)
            XCTAssertEqual(next.steps, [.compare])
            recovery.compared(isSame: true, at: now)
        }
    }

    func testStillPictureThatDiffersForHalfASecondMeansTheStreamStopped() throws {
        startRunning()
        XCTAssertEqual(try waitForNextStep().steps, [.compare])
        recovery.compared(isSame: false, at: now)
        let next = try waitForNextStep()
        XCTAssertEqual(next.waited, 500_000)
        XCTAssertEqual(next.steps, [.discard, .report(.recovering)])
        XCTAssertEqual(try waitForNextStep().steps, [.open])
    }

    /// 时钟走字时，截图可能比流里的新帧早到一点。
    func testNewFrameAfterTheComparisonMeansTheStreamIsFine() throws {
        startRunning()
        XCTAssertEqual(try waitForNextStep().steps, [.compare])
        recovery.compared(isSame: false, at: now)
        now += 100_000
        XCTAssertEqual(recovery.gotFrame(at: now), [])
        let next = try waitForNextStep()
        XCTAssertEqual(next.waited, 5 * Self.second)
        XCTAssertEqual(next.steps, [.compare])

        // 新帧赶在截图前面到也一样。
        now += 100_000
        XCTAssertEqual(recovery.gotFrame(at: now), [])
        recovery.compared(isSame: false, at: now)
        XCTAssertEqual(try waitForNextStep().steps, [.compare])
    }

    func testScreenshotThatNeverReturnsMeansTheStreamStoppedToo() throws {
        startRunning()
        let begin = now
        XCTAssertEqual(try waitForNextStep().steps, [.compare])
        XCTAssertEqual(try waitForNextStep().steps, [.discard, .report(.recovering)])
        XCTAssertEqual(try waitForNextStep().steps, [.open])
        XCTAssertLessThan(now - begin, 8 * Self.second, "从停住到重建要在 10 秒内，得给新的流留出时间")
    }

    /// 截图和流的画面可能天生就有差别（比如受保护的窗口）。看错一次就少查一点，不能每 5 秒打断一次好好的画面。
    func testFalseAlarmsMakeTheCheckRarerAndAreNotFailures() throws {
        startRunning()
        var waits: [UInt64] = []
        for _ in 0..<10 {
            let next = try waitForNextStep()
            XCTAssertEqual(next.steps, [.compare])
            waits.append(next.waited / Self.second)
            recovery.compared(isSame: false, at: now)
            XCTAssertFalse(try waitForNextStep().steps.contains(.report(.failed(.captureFailed))))
            XCTAssertEqual(try waitForNextStep().steps, [.open])
            XCTAssertEqual(recovery.gotFrame(at: now), [.report(.running)])
            recovery.wasFalseAlarm()
        }
        XCTAssertEqual(waits.prefix(4), [5, 10, 20, 40])
        XCTAssertLessThanOrEqual(try XCTUnwrap(waits.last), 600)
        // 环境变了就重新认真查。
        _ = recovery.environmentChanged(at: now)
        _ = try waitForNextStep()
        _ = recovery.gotFrame(at: now)
        XCTAssertEqual(try waitForNextStep().waited, 5 * Self.second)

        // 有人要求重建时也是。
        recovery.wasFalseAlarm()
        _ = recovery.restart(at: now)
        _ = recovery.gotFrame(at: now)
        XCTAssertEqual(try waitForNextStep().waited, 5 * Self.second)
    }

    func testUpdateThatNeverFinishesRebuilds() throws {
        startRunning()
        recovery.startedUpdate(at: now)
        recovery.finishedUpdate()
        XCTAssertEqual(try waitForNextStep().waited, 5 * Self.second, "改好了就没有别的事")
        recovery.compared(isSame: true, at: now)

        recovery.startedUpdate(at: now)
        now += 1 * Self.second
        XCTAssertEqual(recovery.gotFrame(at: now), [], "旧尺寸的画面还在来，不代表改成了")
        let next = try waitForNextStep()
        XCTAssertEqual(next.waited, 2 * Self.second)
        XCTAssertEqual(next.steps, [.discard, .report(.recovering)])
    }

    func testStopForgetsEverything() {
        startRunning()
        XCTAssertEqual(recovery.stop(), [.discard])
        XCTAssertNil(recovery.wakeAt)
        XCTAssertEqual(recovery.environmentChanged(at: now), [])
        XCTAssertEqual(recovery.tick(at: now + 60 * Self.second), [])
        XCTAssertEqual(recovery.restart(at: now), [.discard, .report(.recovering), .open])
    }

    // MARK: 错误分类

    func testClassifiesSystemErrors() {
        func failure(_ code: SCStreamError.Code, isDisplayGone: Bool = false) -> CaptureFailure {
            CaptureFailure(NSError(domain: SCStreamError.errorDomain, code: code.rawValue), isDisplayGone: isDisplayGone)
        }
        XCTAssertEqual(SCStreamError.Code.userStopped.rawValue, -3817)
        XCTAssertEqual(failure(.userDeclined), .denied)
        XCTAssertEqual(failure(.missingEntitlements), .denied)
        XCTAssertEqual(failure(.userDeclined, isDisplayGone: true), .denied)
        XCTAssertEqual(failure(.userStopped), .stoppedByPerson)
        XCTAssertEqual(failure(.userStopped, isDisplayGone: true), .noDisplay, "被采集的屏消失时系统也报 −3817")
        for code in [.noDisplayList, .noWindowList, .noCaptureSource, .systemStoppedStream, .failedApplicationConnectionInvalid, .failedApplicationConnectionInterrupted,
                     .failedToStart, .internalError] as [SCStreamError.Code] {
            XCTAssertEqual(failure(code, isDisplayGone: true), .noDisplay)
            XCTAssertEqual(failure(code), .other, "屏明明在，系统却说没有，也是采集坏了：不算进失败次数，就永远不会换进程")
        }
        XCTAssertEqual(CaptureFailure(NSError(domain: NSOSStatusErrorDomain, code: -3817), isDisplayGone: false), .other, "别的系统的错误码撞上了也不算")
    }

    /// 屏不存在时系统答 −1，和头文件写的不一样。当成还在，就会把拔线看成有人点了停止，再也不恢复。只读，不改本机的显示器。
    func testUnpluggedDisplayIsGone() {
        XCTAssertTrue(SystemCaptureStream.isGone(0xDEAD))
        for display in DisplayList().displays() { XCTAssertFalse(SystemCaptureStream.isGone(display.id)) }
    }
}

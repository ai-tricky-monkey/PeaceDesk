import CoreGraphics
import PeaceDeskCore
import XCTest
@testable import PeaceDeskHostKit

final class ScreenCoverSequenceTests: XCTestCase {
    private typealias Step = ScreenCoverSequence.Step
    private var now: UInt64 = 1 << 50
    private var sequence = ScreenCoverSequence()
    private var isLocked = false
    private var confirmedAt: UInt64 = 0
    private var isHelperTalking = true, isControllerPresent = true

    private func report(_ state: ScreenCoverState) -> Step { .report(state, lockFailed: false) }

    /// 往后走这么久，到了它定的时刻才叫它。心跳不算在内。
    private func run(for seconds: Double) -> [Step] {
        let end = now + UInt64(seconds * 1_000_000)
        var steps: [Step] = []
        while let wakeAt = sequence.wakeAt, wakeAt <= end {
            now = max(now, wakeAt)
            if isHelperTalking { _ = sequence.heard(.beat, at: now) }
            if isControllerPresent { sequence.controllerSpoke(at: now) }
            steps += sequence.tick(at: now, isLocked: { self.isLocked }, confirmedAt: { self.confirmedAt })
        }
        now = end
        return steps.filter { $0 != .send(.beat) }
    }

    /// 一直做到等小进程黑下来。
    private func prepare() {
        XCTAssertEqual(sequence.cover(at: now), [.checkPassword])
        XCTAssertEqual(sequence.passwordChecked(.immediately, at: now), [.launchHelper])
        XCTAssertEqual(sequence.heard(.placed([7, 8]), at: now), [.exclude([7, 8])])
        XCTAssertEqual(sequence.excluded([7, 8], isDone: true, at: now), [])
        XCTAssertEqual(run(for: 0.1), [.send(.show)])
    }

    private func cover() {
        prepare()
        XCTAssertEqual(sequence.heard(.shown, at: now), [report(.on)])
        XCTAssertEqual(run(for: 0), isLocked ? [] : [.suppressLocalKeyboard(true)])
    }

    // MARK: 遮上

    func testCoversOneStepAtATime() {
        XCTAssertTrue(sequence.isIdle)
        cover()
        XCTAssertTrue(sequence.isCovering)
        XCTAssertEqual(run(for: 3_600), [])
        XCTAssertEqual(sequence.cover(at: now), [report(.on)], "已经遮着，照实再说一遍")
    }

    /// 名单刚换好时，还有按旧名单拼的画面在路上。
    func testWaitsForOldPicturesToPassBeforeGoingBlack() {
        _ = sequence.cover(at: now)
        _ = sequence.passwordChecked(.immediately, at: now)
        _ = sequence.heard(.placed([7]), at: now)
        _ = sequence.excluded([7], isDone: true, at: now)
        XCTAssertEqual(run(for: 0.09), [])
        XCTAssertEqual(run(for: 0.01), [.send(.show)])
    }

    func testAskingTwiceStartsOnce() {
        XCTAssertEqual(sequence.cover(at: now), [.checkPassword])
        XCTAssertEqual(sequence.cover(at: now), [])
        XCTAssertEqual(sequence.passwordChecked(.immediately, at: now), [.launchHelper])
        XCTAssertEqual(sequence.cover(at: now), [])
    }

    /// 锁屏以后不会马上要密码的话，断开时锁了也等于没锁。
    func testRefusesIfLockingWouldNotAskForThePassword() {
        for (password, reason) in [(.later, .passwordNotImmediate), (.unknown, .passwordUnknown)] as [(PasswordAfterLock, ScreenCoverFailure)] {
            XCTAssertEqual(sequence.cover(at: now), [.checkPassword])
            XCTAssertEqual(sequence.passwordChecked(password, at: now), [report(.failed(reason))])
            XCTAssertTrue(sequence.isIdle)
        }
        XCTAssertEqual(sequence.cover(at: now), [.checkPassword])
        XCTAssertEqual(run(for: 6), [report(.failed(.passwordUnknown))], "一直查不出来")
        XCTAssertEqual(sequence.passwordChecked(.immediately, at: now), [], "迟到的不算")
    }

    // MARK: 没遮成，什么都没变

    func testHelperThatNeverAnswersIsGivenUp() {
        _ = sequence.cover(at: now)
        _ = sequence.passwordChecked(.immediately, at: now)
        XCTAssertEqual(run(for: 11), [.killHelper, report(.failed(.interrupted))])
    }

    func testHelperThatCannotStartIsReported() {
        _ = sequence.cover(at: now)
        _ = sequence.passwordChecked(.immediately, at: now)
        XCTAssertEqual(sequence.helperExited(at: now), [report(.failed(.interrupted))])
        XCTAssertEqual(sequence.helperExited(at: now), [])
    }

    func testHelperSaysWhyItCannot() {
        _ = sequence.cover(at: now)
        _ = sequence.passwordChecked(.immediately, at: now)
        XCTAssertEqual(sequence.heard(.failed(.accessibilityDenied), at: now), [.killHelper, report(.failed(.accessibilityDenied))])
        prepare()
        XCTAssertEqual(sequence.heard(.failed(.inputNotBlocked), at: now), [.killHelper, .exclude([]), report(.failed(.inputNotBlocked))])
    }

    /// 去不掉黑窗口就不能黑：远程看到的会是一片黑。
    func testNeverGoesBlackUnlessThePictureLeavesTheWindowsOut() {
        for isAnswered in [true, false] {
            _ = sequence.cover(at: now)
            _ = sequence.passwordChecked(.immediately, at: now)
            _ = sequence.heard(.placed([7]), at: now)
            let steps = isAnswered ? sequence.excluded([7], isDone: false, at: now) : run(for: 11)
            XCTAssertEqual(steps, [.killHelper, .exclude([]), report(.failed(.pictureNotExcluded))])
            XCTAssertTrue(sequence.isIdle)
        }
    }

    /// 等的时候屏幕增减过，窗口换了一批，前一批的结果不算。
    func testOnlyTheLatestWindowsCount() {
        _ = sequence.cover(at: now)
        _ = sequence.passwordChecked(.immediately, at: now)
        XCTAssertEqual(sequence.heard(.placed([7]), at: now), [.exclude([7])])
        XCTAssertEqual(sequence.heard(.placed([8, 9]), at: now), [.exclude([8, 9])])
        XCTAssertEqual(sequence.excluded([7], isDone: false, at: now), [])
        XCTAssertEqual(sequence.excluded([7], isDone: true, at: now), [])
        XCTAssertEqual(run(for: 1), [])
        XCTAssertEqual(sequence.excluded([8, 9], isDone: true, at: now), [])
        XCTAssertEqual(sequence.heard(.placed([9, 10]), at: now), [.exclude([9, 10])])
        XCTAssertEqual(run(for: 1), [], "又换了一批，重新等")
        XCTAssertEqual(sequence.excluded([9, 10], isDone: true, at: now), [])
        XCTAssertEqual(run(for: 0.1), [.send(.show)])
    }

    func testHelperThatNeverGoesBlackIsGivenUp() {
        prepare()
        XCTAssertEqual(run(for: 4), [.killHelper, .exclude([]), report(.failed(.interrupted))])
    }

    func testTurningOffBeforeItIsBlackJustStops() {
        _ = sequence.cover(at: now)
        XCTAssertEqual(sequence.uncover(at: now), [report(.off)])
        XCTAssertEqual(sequence.passwordChecked(.immediately, at: now), [])
        prepare()
        XCTAssertEqual(sequence.uncover(at: now), [.killHelper, .exclude([]), report(.off)])
        XCTAssertEqual(sequence.uncover(at: now), [report(.off)])
    }

    // MARK: 遮着的时候

    func testScreenChangesAreFollowed() {
        cover()
        XCTAssertEqual(sequence.heard(.placed([8, 9]), at: now), [.exclude([8, 9])])
        XCTAssertEqual(sequence.excluded([8, 9], isDone: true, at: now), [])
        XCTAssertEqual(run(for: 10), [])
        XCTAssertTrue(sequence.isCovering)
    }

    func testPictureThatShowsTheCoverEndsIt() {
        cover()
        _ = sequence.heard(.placed([8, 9]), at: now)
        XCTAssertEqual(sequence.excluded([8, 9], isDone: false, at: now), [.suppressLocalKeyboard(false), .send(.leave(locksFirst: true))])
        XCTAssertEqual(sequence.captureLostWindows(at: now), [], "只收一次")
        XCTAssertEqual(sequence.helperExited(at: now), [.lock])
        XCTAssertEqual(sequence.lockFinished(true, at: now), [.exclude([]), report(.failed(.pictureNotExcluded))])

        cover()
        XCTAssertEqual(sequence.captureLostWindows(at: now), [.suppressLocalKeyboard(false), .send(.leave(locksFirst: true))])
    }

    /// 锁着屏时人要输密码。
    func testKeyboardIsOnlySuppressedWhileUnlocked() {
        isLocked = true
        cover()
        confirmedAt = now
        isLocked = false
        XCTAssertEqual(run(for: 0.5), [.suppressLocalKeyboard(true)])
        isLocked = true
        XCTAssertEqual(run(for: 0.5), [.suppressLocalKeyboard(false)])
        XCTAssertEqual(run(for: 60), [])
    }

    func testUnlockingFromTheControllerKeepsTheCover() {
        isLocked = true
        cover()
        _ = run(for: 60)
        confirmedAt = now
        // 忙的时候，验证密码要这么久。
        _ = run(for: 6.9)
        isLocked = false
        XCTAssertEqual(run(for: 0.5), [.suppressLocalKeyboard(true)])
        XCTAssertTrue(sequence.isCovering)
    }

    /// 坐在它前面的人自己解了锁，那就是他要用，不能再锁一次。
    func testUnlockingInFrontOfTheMacEndsItWithoutLocking() {
        isLocked = true
        cover()
        confirmedAt = now
        _ = run(for: 60)
        isLocked = false
        XCTAssertEqual(run(for: 0.5), [.send(.leave(locksFirst: false))])
        XCTAssertEqual(sequence.helperExited(at: now), [.exclude([]), report(.takenBack)])
        XCTAssertEqual(sequence.cover(at: now), [report(.failed(.takenBackRecently))])
    }

    // MARK: 撤

    func testTurningOffDoesNotLock() {
        cover()
        XCTAssertEqual(sequence.uncover(at: now), [.suppressLocalKeyboard(false), .send(.leave(locksFirst: false))])
        XCTAssertFalse(sequence.isWanted)
        XCTAssertEqual(sequence.uncover(at: now), [])
        XCTAssertEqual(sequence.helperExited(at: now), [.exclude([]), report(.off)])
        XCTAssertTrue(sequence.isIdle)
    }

    func testTurningOnAgainWhileItIsLeavingStartsOver() {
        cover()
        _ = sequence.uncover(at: now)
        XCTAssertEqual(sequence.cover(at: now), [])
        XCTAssertTrue(sequence.isWanted)
        XCTAssertEqual(sequence.helperExited(at: now), [.exclude([]), report(.off), .checkPassword])

        XCTAssertEqual(sequence.uncover(at: now), [report(.off)])
        cover()
        _ = sequence.uncover(at: now)
        _ = sequence.cover(at: now)
        XCTAssertEqual(sequence.uncover(at: now), [], "又改了主意")
        XCTAssertEqual(sequence.helperExited(at: now), [.exclude([]), report(.off)])
    }

    func testTakenBackMeansNoCoverForTenMinutes() {
        cover()
        XCTAssertEqual(sequence.heard(.takenBack, at: now), [.suppressLocalKeyboard(false)])
        XCTAssertEqual(sequence.helperExited(at: now), [.lock], "它说锁过了，自己再锁一遍才放心")
        XCTAssertEqual(sequence.lockFinished(true, at: now), [.exclude([]), report(.takenBack)])
        XCTAssertEqual(sequence.cover(at: now), [report(.failed(.takenBackRecently))])
        _ = run(for: 599)
        XCTAssertEqual(sequence.cover(at: now), [report(.failed(.takenBackRecently))])
        _ = run(for: 1)
        cover()
    }

    // MARK: 出事

    /// 它一没，黑幕和拦截都没了，桌面正露着。
    func testHelperThatDiesLocksAtOnce() {
        cover()
        XCTAssertEqual(sequence.helperExited(at: now), [.suppressLocalKeyboard(false), .lock])
        XCTAssertEqual(sequence.lockFinished(true, at: now), [.exclude([]), report(.failed(.interrupted))])
    }

    /// 重启、关机走到最后，系统会请小进程退出。
    func testNothingIsLockedWhileTheMacIsShuttingDown() {
        cover()
        XCTAssertEqual(sequence.heard(.loggingOut, at: now), [.suppressLocalKeyboard(false)])
        XCTAssertEqual(sequence.helperExited(at: now), [.exclude([]), report(.failed(.interrupted))])
        prepare()
        XCTAssertEqual(sequence.heard(.loggingOut, at: now), [])
        XCTAssertEqual(sequence.helperExited(at: now), [.exclude([]), report(.failed(.interrupted))])
    }

    func testHelperThatHangsIsLockedAwayThenEnded() {
        cover()
        isHelperTalking = false
        XCTAssertEqual(run(for: 9.5), [])
        XCTAssertEqual(run(for: 1), [.suppressLocalKeyboard(false), .lock])
        XCTAssertEqual(sequence.lockFinished(true, at: now), [.killHelper, .exclude([]), report(.failed(.interrupted))])
    }

    /// 断线、会话卡死、哪条路上忘了收，都归到这一条：没人再说主控端还在。
    func testAbsentControllerLocksAndUncovers() {
        cover()
        isControllerPresent = false
        XCTAssertEqual(run(for: 9.5), [])
        XCTAssertEqual(run(for: 1), [.suppressLocalKeyboard(false), .send(.leave(locksFirst: true))])
        XCTAssertEqual(sequence.helperExited(at: now), [.lock])
        XCTAssertEqual(sequence.lockFinished(true, at: now), [.exclude([]), report(.off)], "什么都没坏，回来以后可以再遮")
        cover()
    }

    /// 十秒从它最后一次有动静算起，不是从会话发现它没了算起。
    func testSilenceCountsFromTheLastWord() {
        cover()
        isControllerPresent = false
        _ = run(for: 6)
        sequence.controllerSpoke(at: now - 3_000_000)
        XCTAssertEqual(run(for: 6.9), [])
        XCTAssertEqual(run(for: 0.1), [.suppressLocalKeyboard(false), .send(.leave(locksFirst: true))])
    }

    func testControllerThatComesBackInTimeKeepsTheCover() {
        cover()
        for _ in 0..<10 {
            isControllerPresent = false
            XCTAssertEqual(run(for: 9), [])
            isControllerPresent = true
            XCTAssertEqual(run(for: 1), [])
        }
    }

    func testLockThatFailsOrHangsIsTold() {
        cover()
        _ = sequence.helperExited(at: now)
        XCTAssertEqual(sequence.lockFinished(false, at: now), [.exclude([]), .report(.failed(.interrupted), lockFailed: true)])
        cover()
        _ = sequence.helperExited(at: now)
        XCTAssertEqual(run(for: 7.9), [])
        XCTAssertEqual(run(for: 0.2), [.exclude([]), .report(.failed(.interrupted), lockFailed: true)])
        XCTAssertEqual(sequence.lockFinished(true, at: now), [])
    }

    func testHelperThatWillNotLeaveIsEndedAfterEightSeconds() {
        cover()
        _ = sequence.uncover(at: now)
        XCTAssertEqual(run(for: 7.9), [])
        XCTAssertEqual(run(for: 0.2), [.killHelper, .exclude([]), report(.off)])

        cover()
        isControllerPresent = false
        _ = run(for: 11)
        XCTAssertEqual(run(for: 8), [.killHelper, .lock], "它说好先锁屏，没锁成就由这边锁")
    }
}

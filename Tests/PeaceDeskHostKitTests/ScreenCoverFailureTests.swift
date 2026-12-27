import CoreGraphics
import PeaceDeskCore
import XCTest
@testable import PeaceDeskHostKit

/// 一台假的 Mac，上面两个假的进程，中间一条假管道，时钟也是假的。谁在什么时候死掉、卡住，都由测试定。
///
/// 两边的次序都用真的，合在一起看：不管哪里出事，都不能把人关在外面，也不能把桌面露给他看。
private final class FakeCoveredMac {
    enum Trouble: CaseIterable {
        case helperDies, helperHangs, hostDies, hostHangs
        case controllerVanishes, pictureShowsTheCover, inputBlockBreaks, personTakesItBack
    }
    enum Locking: CaseIterable { case works, fails, hangs }

    var locking = Locking.works
    private(set) var now: UInt64 = 1 << 50
    private var later: [(at: UInt64, work: () -> Void)] = []
    /// 会话每四分之一秒说一次主控端还在。
    private var presenceAt: UInt64 = 1 << 50
    private(set) var isLocked = false
    private var lockedAt: UInt64 = 0

    private var host = ScreenCoverSequence()
    private(set) var isHostAlive = true
    private var isHostStuck = false
    private var isControllerPresent = true
    private var excluded: Set<CGWindowID> = []
    private(set) var isKeyboardSuppressed = false
    private(set) var reports: [ScreenCoverState] = []

    private var helper: ScreenCoverGuard?
    private var isHelperStuck = false, isInputBlockBroken = false, isHelperLeaving = false
    /// 见 `ScreenCoverHelperSession.System.limitLife`。
    private var helperDiesAt = UInt64.max
    private(set) var isBlack = false
    private(set) var isInputBlocked = false
    private(set) var blackSince: UInt64?
    /// 黑幕撤掉时屏没锁着，桌面就露出来了。
    private(set) var exposedAt: UInt64?
    private(set) var secondsExposed = 0.0
    private(set) var wasBlackInThePicture = false

    var hasHelper: Bool { helper != nil }

    // MARK: 时间

    private func after(_ seconds: Double, _ work: @escaping () -> Void) { later.append((now + UInt64(seconds * 1_000_000), work)) }

    /// 一次跳到下一件事该发生的时候。
    func run(for seconds: Double, until isDone: () -> Bool = { false }) {
        let end = now + UInt64(seconds * 1_000_000)
        while now < end, !isDone() {
            let before = now, wakes = [later.map(\.at).min(), helperDiesAt, isHelperStuck ? nil : helper?.wakeAt, isHostAlive && !isHostStuck ? host.wakeAt : nil, presenceAt]
            now = min(end, max(now + 1_000, wakes.compactMap { $0 }.min()!))
            if exposedAt != nil, !isLocked { secondsExposed += Double(now - before) / 1_000_000 }
            let due = later.filter { $0.at <= now }
            later.removeAll { $0.at <= now }
            for item in due.sorted(by: { $0.at < $1.at }) { item.work() }
            if now >= helperDiesAt { endHelper() }
            if !isHelperStuck, let wakeAt = helper?.wakeAt, now >= wakeAt { stepHelper { $0.tick(at: now, sight) } }
            if now >= presenceAt {
                presenceAt = now + 250_000
                if isControllerPresent { stepHost { $0.controllerSpoke(at: now); return [] } }
            }
            if let wakeAt = host.wakeAt, now >= wakeAt { stepHost { $0.tick(at: now, isLocked: { isLocked }, confirmedAt: { now }) } }
            if isBlack, !excluded.isSuperset(of: [7, 8]), !isLocked { wasBlackInThePicture = true }
        }
    }

    // MARK: 被控端

    func cover() { stepHost { $0.cover(at: now) } }
    func uncover() { stepHost { $0.uncover(at: now) } }

    private func stepHost(_ advance: (inout ScreenCoverSequence) -> [ScreenCoverSequence.Step]) {
        guard isHostAlive, !isHostStuck else { return }
        for step in advance(&host) {
            switch step {
            case .checkPassword: after(0.05) { [self] in stepHost { $0.passwordChecked(.immediately, at: now) } }
            case .launchHelper: after(0.2) { [self] in startHelper() }
            case .send(let command): after(0.001) { [self] in stepHelper { $0.handle(command, isLocked: { isLocked }, at: now) } }
            case .killHelper: endHelper()
            case .exclude(let windows):
                after(0.1) { [self] in
                    excluded = windows
                    stepHost { $0.excluded(windows, isDone: true, at: now) }
                }
            case .suppressLocalKeyboard(let suppresses): isKeyboardSuppressed = suppresses
            case .lock: lock { [self] isLocked in stepHost { $0.lockFinished(isLocked, at: now) } }
            case .report(let state, _): reports.append(state)
            }
        }
    }

    private func lock(_ completion: @escaping (Bool) -> Void) {
        switch locking {
        case .works:
            after(0.3) { [self] in
                if !isLocked { (isLocked, lockedAt) = (true, now) }
                completion(true)
            }
        case .fails: after(6) { completion(false) }
        case .hangs: break
        }
    }

    // MARK: 小进程

    private var sight: ScreenCoverGuard.Sight {
        .init(isLocked: { self.isLocked }, isInputBlocked: { !self.isInputBlockBroken }, isLockScreenDrawn: { self.isLocked && self.now - self.lockedAt > 200_000 })
    }

    private func startHelper() {
        guard isHostAlive else { return }
        helper = ScreenCoverGuard(at: now)
        (isHelperStuck, isInputBlockBroken, isHelperLeaving) = (false, false, false)
        stepHelper { _ in [.reply(.placed([7, 8]))] }
    }

    private func stepHelper(_ advance: (inout ScreenCoverGuard) -> [ScreenCoverGuard.Step]) {
        guard !isHelperStuck, var state = helper else { return }
        let steps = advance(&state)
        helper = state
        // 和 `ScreenCoverHelperSession` 一样。
        if !state.isLeaving {
            helperDiesAt = now + ScreenCoverHelperSession.longestStuck
        } else if !isHelperLeaving {
            isHelperLeaving = true
            helperDiesAt = now + ScreenCoverHelperSession.longestLeaving
        }
        for step in steps {
            switch step {
            case .reply(let reply): after(0.001) { [self] in stepHost { $0.heard(reply, at: now) } }
            case .placeWindows: break
            case .show:
                (isBlack, blackSince) = (true, now)
                after(0.01) { [self] in stepHelper { $0.showed(nil, isLocked: isLocked, at: now) } }
            case .blockInput(let blocks): isInputBlocked = blocks
            case .lock: lock { [self] isLocked in stepHelper { $0.lockFinished(isLocked, at: now) } }
            case .killHost: isHostAlive = false
            case .exit: endHelper()
            }
        }
    }

    /// 进程一没，系统就收走它的窗口和拦截。
    private func endHelper() {
        guard helper != nil else { return }
        if isBlack, !isLocked { exposedAt = now }
        (helper, helperDiesAt, isBlack, isInputBlocked) = (nil, .max, false, false)
        after(0.001) { [self] in stepHost { $0.helperExited(at: now) } }
    }

    // MARK: 出事

    func suffer(_ trouble: Trouble) {
        switch trouble {
        case .helperDies: endHelper()
        case .helperHangs: isHelperStuck = true
        case .hostDies:
            isHostAlive = false
            // 管道断了。它要是还能动，就自己收尾；动不了的话，还有那个硬上限。
            guard helper != nil else { return }
            if !isHelperLeaving { helperDiesAt = now + ScreenCoverHelperSession.longestLeaving }
            stepHelper { $0.lockThenLeave(at: now) }
        case .hostHangs: isHostStuck = true
        case .controllerVanishes: isControllerPresent = false
        case .pictureShowsTheCover: stepHost { $0.captureLostWindows(at: now) }
        case .inputBlockBreaks: isInputBlockBroken = true
        case .personTakesItBack: stepHelper { $0.takeBack(at: now) }
        }
    }
}

final class ScreenCoverFailureTests: XCTestCase {
    private typealias Trouble = FakeCoveredMac.Trouble

    /// 从开始遮到稳稳遮着，每隔一点出一次事。
    private static let moments = stride(from: 0.0, through: 3.0, by: 0.07)

    private func covered(for seconds: Double = 5, locking: FakeCoveredMac.Locking = .works) -> FakeCoveredMac {
        let mac = FakeCoveredMac()
        mac.locking = locking
        mac.cover()
        mac.run(for: seconds)
        return mac
    }

    /// 出事以后，人最多再对着黑屏多久，秒。
    private func longestInTheDark(_ mac: FakeCoveredMac, after troubles: [Trouble]) -> Double {
        let begin = mac.now
        troubles.forEach(mac.suffer)
        // 出事的时候可能还没黑下来，之后才黑。
        mac.run(for: 30) { !mac.hasHelper && mac.now > begin + 2_000_000 }
        XCTAssertFalse(mac.isBlack, "还黑着")
        XCTAssertFalse(mac.isInputBlocked, "键鼠还没还给人")
        guard let blackSince = mac.blackSince else { return 0 }
        return Double(mac.now - max(begin, blackSince)) / 1_000_000
    }

    func testCoveringWorksInTheFirstPlace() {
        let mac = covered()
        XCTAssertEqual(mac.reports, [.on])
        XCTAssertTrue(mac.isBlack && mac.isInputBlocked && mac.isKeyboardSuppressed)
        mac.run(for: 3_600)
        XCTAssertEqual(mac.reports, [.on])
        XCTAssertFalse(mac.wasBlackInThePicture)
    }

    /// 最坏十八秒：十秒发现卡死，八秒收尾。
    func testNoTroubleKeepsAnyoneInTheDarkForMoreThanEighteenSeconds() {
        for trouble in Trouble.allCases {
            for locking in FakeCoveredMac.Locking.allCases {
                for moment in Self.moments {
                    let mac = covered(for: moment, locking: locking)
                    // 还没有小进程，也就没有什么好出事的。
                    if !mac.hasHelper, [.helperDies, .helperHangs, .inputBlockBreaks, .personTakesItBack].contains(trouble) { continue }
                    if !mac.isBlack, [.pictureShowsTheCover, .personTakesItBack].contains(trouble) { continue }
                    XCTAssertLessThanOrEqual(longestInTheDark(mac, after: [trouble]), 18.05, "\(trouble)，锁屏\(locking)，第 \(moment) 秒")
                    XCTAssertFalse(mac.wasBlackInThePicture, "\(trouble)，第 \(moment) 秒")
                }
            }
        }
    }

    /// 两边一起坏掉，也一样。
    func testEvenTwoTroublesAtOnceEndWithinEighteenSeconds() {
        for first in Trouble.allCases {
            for second in Trouble.allCases where second != first {
                for locking in FakeCoveredMac.Locking.allCases {
                    XCTAssertLessThanOrEqual(longestInTheDark(covered(locking: locking), after: [first, second]), 18.05, "\(first) 加 \(second)，锁屏\(locking)")
                }
            }
        }
    }

    /// 只要锁屏管用，黑幕撤掉时屏一定锁着。只有小进程自己死了来不及，也要马上锁上。
    func testDesktopIsNotExposed() {
        for trouble in Trouble.allCases {
            for moment in Self.moments {
                let mac = covered(for: moment)
                guard mac.isBlack else { continue }
                _ = longestInTheDark(mac, after: [trouble])
                mac.run(for: 2)
                if trouble == .helperDies {
                    XCTAssertLessThan(mac.secondsExposed, 0.5, "第 \(moment) 秒")
                } else {
                    XCTAssertNil(mac.exposedAt, "\(trouble)，第 \(moment) 秒")
                }
                XCTAssertTrue(mac.isLocked, "\(trouble)，第 \(moment) 秒")
            }
        }
    }

    /// 锁不上也撤：宁可露出桌面，也不能把人关在外面。
    func testExposesTheDesktopRatherThanKeepingAnyoneOut() {
        for trouble in Trouble.allCases {
            let mac = covered(locking: .hangs)
            _ = longestInTheDark(mac, after: [trouble])
            XCTAssertNotNil(mac.exposedAt, "\(trouble)")
        }
    }

    func testControllerIsToldWhatHappened() {
        for trouble in Trouble.allCases where trouble != .hostDies && trouble != .hostHangs {
            let mac = covered()
            _ = longestInTheDark(mac, after: [trouble])
            mac.run(for: 1)
            let expected: ScreenCoverState = switch trouble {
            case .personTakesItBack: .takenBack
            case .pictureShowsTheCover: .failed(.pictureNotExcluded)
            case .inputBlockBreaks: .failed(.inputNotBlocked)
            case .controllerVanishes: .off
            case .helperDies, .helperHangs, .hostDies, .hostHangs: .failed(.interrupted)
            }
            XCTAssertEqual(mac.reports, [.on, expected], "\(trouble)")
            XCTAssertFalse(mac.isKeyboardSuppressed, "\(trouble)")
        }
    }

    /// 卡死的被控端不会自己好，结束它，系统会再拉起一份。
    func testStuckHostIsEnded() {
        let mac = covered()
        _ = longestInTheDark(mac, after: [.hostHangs])
        XCTAssertFalse(mac.isHostAlive)
    }

    func testTurningOffIsQuickAndDoesNotLock() {
        let mac = covered()
        mac.uncover()
        mac.run(for: 0.1)
        XCTAssertFalse(mac.isBlack || mac.isInputBlocked || mac.isKeyboardSuppressed || mac.isLocked)
        XCTAssertEqual(mac.reports, [.on, .off])
        mac.cover()
        mac.run(for: 2)
        XCTAssertTrue(mac.isBlack)
    }
}

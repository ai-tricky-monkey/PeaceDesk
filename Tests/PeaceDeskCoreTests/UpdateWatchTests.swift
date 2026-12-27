@testable import PeaceDeskCore
import Foundation
import XCTest

/// 什么时候去问 GitHub，问完说什么。时间、网络、偏好、提示框都是替身。
@MainActor final class UpdateWatchTests: XCTestCase {
    @MainActor private final class StandIn {
        var now = Date(timeIntervalSince1970: 1_800_000_000), memory = UpdateWatch.Memory()
        var latest: Result<PublishedRelease, UpdateProblem> = .success(.sample("0.9.1"))
        /// GitHub 一直不回答。
        var isSilent = false
        var timesAsked = 0, opened: [URL] = [], shown: [UpdateNotice] = []
        var wantsPage = false, isAnswered = true
        private var naps = 0, wakes = 0
        /// 正等着下一次看表。
        var isResting: Bool { naps > wakes }

        /// 过了一个小时，醒来看一眼。
        func passAnHour() { (now, wakes) = (now + 3_600, wakes + 1) }

        func makeWatch(_ current: String = "0.9", in app: UpdateWatch.App = .controller) throws -> UpdateWatch {
            UpdateWatch(current: try XCTUnwrap(AppVersion(current)), in: app, system: .init(
                now: { self.now },
                sleep: { duration in
                    XCTAssertEqual(duration, .seconds(3_600))
                    self.naps += 1
                    let nap = self.naps
                    while self.wakes < nap { try await Task.sleep(for: .milliseconds(1)) }
                },
                latestRelease: {
                    self.timesAsked += 1
                    while self.isSilent { try? await Task.sleep(for: .milliseconds(1)) }
                    return self.latest
                },
                load: { self.memory }, save: { self.memory = $0 }, open: { self.opened.append($0) },
                show: { notice in
                    self.shown.append(notice)
                    while !self.isAnswered { try? await Task.sleep(for: .milliseconds(1)) }
                    return self.wantsPage
                }))
        }
    }

    private func expect(_ what: String, line: UInt = #line, _ condition: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition() {
            if ContinuousClock.now > deadline { return XCTFail(what, line: line) }
            try? await Task.sleep(for: .milliseconds(1))
        }
    }

    /// 给它足够的机会去做不该做的事。
    private func letThingsSettle() async {
        for _ in 0..<20 { try? await Task.sleep(for: .milliseconds(1)) }
    }

    // MARK: 自动查

    /// 什么都没答应过，就一个请求都不发。
    func testNothingIsAskedUntilSomeoneAgrees() async throws {
        let standIn = StandIn()
        for checksDaily in [nil, false] as [Bool?] {
            standIn.memory.checksDaily = checksDaily
            let watch = try standIn.makeWatch()
            watch.start()
            await letThingsSettle()
            XCTAssertEqual(watch.dailyChecks, checksDaily == nil ? .notAsked : .off)
        }
        XCTAssertEqual(standIn.timesAsked, 0)
    }

    func testAsksOnceADayWhileOpen() async throws {
        let standIn = StandIn(), watch = try standIn.makeWatch()
        watch.start()
        watch.setChecksDaily(true)
        await expect("打开以后马上查一次") { standIn.timesAsked == 1 && standIn.isResting }
        XCTAssertEqual(watch.status, .newer(.sample("0.9.1")))
        for hour in 1...72 {
            standIn.passAnHour()
            await expect("第 \(hour) 小时看过了") { standIn.isResting }
            XCTAssertEqual(standIn.timesAsked, 1 + hour / 24, "第 \(hour) 小时")
        }
        XCTAssertEqual(standIn.shown, [], "自动查到了也不弹窗")
    }

    /// 离上次不到一天，重新打开应用也不问；上次查到的还记得。
    func testReopeningWithinADayDoesNotAskAgain() async throws {
        let standIn = StandIn()
        standIn.memory.checksDaily = true
        var watch = try standIn.makeWatch()
        watch.start()
        await expect("第一次打开时查") { standIn.timesAsked == 1 && watch.status != .checking }
        standIn.now += 23 * 3_600
        watch = try standIn.makeWatch()
        watch.start()
        await letThingsSettle()
        XCTAssertEqual(standIn.timesAsked, 1)
        XCTAssertEqual(watch.newer, .sample("0.9.1"))
        standIn.now += 2 * 3_600
        watch = try standIn.makeWatch()
        watch.start()
        await expect("过了一天再打开，查") { standIn.timesAsked == 2 }
    }

    /// 合上盖子三天再打开：只补查一次。
    func testWakingFromALongSleepAsksOnlyOnce() async throws {
        let standIn = StandIn(), watch = try standIn.makeWatch()
        watch.setChecksDaily(true)
        await expect("查过一次") { standIn.timesAsked == 1 && standIn.isResting }
        standIn.now += 3 * 86_400
        await letThingsSettle()
        XCTAssertEqual(standIn.timesAsked, 1, "睡着的时间不算，醒来不会马上到点")
        for _ in 0..<5 {
            standIn.passAnHour()
            await expect("看过一眼") { standIn.isResting }
        }
        XCTAssertEqual(standIn.timesAsked, 2)
    }

    /// 没问到就一小时后再试，一声不出；以前查到的新版不会因此忘掉。
    func testAFailedDailyCheckIsQuietAndTriesAgain() async throws {
        let standIn = StandIn(), watch = try standIn.makeWatch()
        watch.setChecksDaily(true)
        await expect("查过一次") { standIn.timesAsked == 1 && standIn.isResting }
        standIn.now += 86_400
        for problem in [UpdateProblem.offline, .unreachable, .askedTooOften, .unreadable] {
            standIn.latest = .failure(problem)
            let before = standIn.timesAsked
            standIn.passAnHour()
            await expect("又试了一次") { standIn.timesAsked == before + 1 && standIn.isResting }
            XCTAssertEqual(watch.status, .failed(problem))
            XCTAssertEqual(watch.newer, .sample("0.9.1"))
        }
        standIn.latest = .success(.sample("0.9.2"))
        standIn.passAnHour()
        await expect("连上了") { watch.newer == .sample("0.9.2") && standIn.isResting }
        standIn.passAnHour()
        await expect("看过一眼") { standIn.isResting }
        XCTAssertEqual(standIn.timesAsked, 6)
        XCTAssertEqual(standIn.shown, [])
    }

    /// 「还没有发布过」也算回答过了，不用每小时问。撤掉的那一版不再提。
    func testNothingPublishedCountsAsAnAnswer() async throws {
        let standIn = StandIn(), watch = try standIn.makeWatch()
        standIn.memory.latest = .sample("0.9.1")
        standIn.latest = .failure(.nothingPublished)
        watch.setChecksDaily(true)
        await expect("查过一次") { standIn.timesAsked == 1 && standIn.isResting }
        XCTAssertNil(watch.newer)
        standIn.passAnHour()
        await expect("看过一眼") { standIn.isResting }
        XCTAssertEqual(standIn.timesAsked, 1)
    }

    /// 时钟往回拨过，上一次就在将来。不能一直等到那一天。
    func testTurningTheClockBackDoesNotStopTheChecks() async throws {
        let standIn = StandIn()
        (standIn.memory.checksDaily, standIn.memory.answeredAt) = (true, standIn.now + 400 * 86_400)
        let watch = try standIn.makeWatch()
        watch.start()
        await expect("照样查") { standIn.timesAsked == 1 && watch.status != .checking }
        XCTAssertEqual(standIn.memory.answeredAt, standIn.now)
    }

    func testTurningItOffStopsTheChecks() async throws {
        let standIn = StandIn(), watch = try standIn.makeWatch()
        watch.setChecksDaily(true)
        await expect("查过一次") { standIn.timesAsked == 1 && standIn.isResting }
        watch.setChecksDaily(false)
        XCTAssertEqual(standIn.memory.checksDaily, false)
        standIn.now += 2 * 86_400
        standIn.passAnHour()
        await letThingsSettle()
        XCTAssertEqual(standIn.timesAsked, 1)
        XCTAssertEqual(watch.dailyChecks, .off)
        XCTAssertFalse(standIn.isResting, "表也不看了")
    }

    /// 连着开关几下，不能留下好几个各查各的。
    func testTogglingBackAndForthLeavesOneTimer() async throws {
        let standIn = StandIn(), watch = try standIn.makeWatch()
        for _ in 0..<5 {
            watch.setChecksDaily(true)
            watch.setChecksDaily(false)
        }
        watch.setChecksDaily(true)
        await expect("查过一次") { standIn.timesAsked == 1 && watch.status != .checking && standIn.isResting }
        await letThingsSettle()
        XCTAssertEqual(standIn.timesAsked, 1)
    }

    func testTheTimerDoesNotKeepTheModelAlive() async throws {
        let standIn = StandIn()
        weak var gone: UpdateWatch?
        do {
            let watch = try standIn.makeWatch()
            watch.setChecksDaily(true)
            await expect("在等下一次") { standIn.isResting && watch.status != .checking }
            gone = watch
        }
        await expect("没人用了就放掉") { gone == nil }
        standIn.now += 86_400
        standIn.passAnHour()
        await letThingsSettle()
        XCTAssertEqual(standIn.timesAsked, 1)
        XCTAssertFalse(standIn.isResting, "跟着停下来")
    }

    // MARK: 手动查

    func testCheckingByHandAlwaysTells() async throws {
        let standIn = StandIn(), watch = try standIn.makeWatch()
        let expected: [(Result<PublishedRelease, UpdateProblem>, String, UpdateWatch.Status)] = [
            (.success(.sample("0.9.1")), "有新版 0.9.1", .newer(.sample("0.9.1"))), (.success(.sample("0.9")), "已经是最新的", .upToDate), (.success(.sample("0.8")), "已经是最新的", .upToDate),
            (.failure(.offline), "没查成", .failed(.offline)), (.failure(.nothingPublished), "没查成", .failed(.nothingPublished))
        ]
        for (index, (latest, title, status)) in expected.enumerated() {
            standIn.latest = latest
            watch.checkAndTell()
            await expect(title) { standIn.shown.count == index + 1 }
            XCTAssertEqual(standIn.shown.last?.title, title)
            XCTAssertEqual(watch.status, status)
            await letThingsSettle()
        }
        XCTAssertEqual(standIn.timesAsked, expected.count, "手动查不管上次是什么时候")
        XCTAssertEqual(standIn.opened, [])
        XCTAssertEqual(watch.dailyChecks, .notAsked)
    }

    /// 早就知道有新版的话，菜单里直接写着。点了照样再问一次，说不定又出了更新的；没问到就说知道的那一版。
    func testTheMenuNamesTheNewVersion() async throws {
        let standIn = StandIn(), watch = try standIn.makeWatch()
        XCTAssertEqual(watch.menuTitle, "检查更新…")
        let expected: [(Result<PublishedRelease, UpdateProblem>, String)] = [(.success(.sample("0.9.1")), "0.9.1"), (.failure(.offline), "0.9.1"), (.success(.sample("0.9.2")), "0.9.2")]
        for (index, (latest, version)) in expected.enumerated() {
            standIn.latest = latest
            watch.checkAndTell()
            await expect("说了") { standIn.shown.count == index + 1 }
            XCTAssertEqual(standIn.shown.last?.title, "有新版 \(version)")
            XCTAssertEqual(watch.menuTitle, "有新版 \(version)…")
            await letThingsSettle()
        }
        XCTAssertEqual(standIn.timesAsked, 3)
    }

    /// 连点几下只查一次、只弹一个；正好碰上自动查，就等那一次的结果。
    func testClickingTwiceShowsOneAlert() async throws {
        let standIn = StandIn(), watch = try standIn.makeWatch()
        (standIn.isSilent, standIn.isAnswered) = (true, false)
        watch.setChecksDaily(true)
        await expect("自动查在问") { standIn.timesAsked == 1 }
        XCTAssertEqual(watch.status, .checking)
        for _ in 0..<3 { watch.checkAndTell() }
        await letThingsSettle()
        standIn.isSilent = false
        await expect("说了") { standIn.shown.count == 1 }
        for _ in 0..<3 {
            watch.checkAndTell()
            watch.tellAboutNewer()
        }
        await letThingsSettle()
        XCTAssertEqual(standIn.shown.count, 1)
        XCTAssertEqual(standIn.timesAsked, 1)
        standIn.isAnswered = true
        await letThingsSettle()
        watch.checkAndTell()
        await expect("点完了可以再查") { standIn.shown.count == 2 }
    }

    func testWhatTheAlertAnswersIsDone() async throws {
        let standIn = StandIn(), watch = try standIn.makeWatch()
        standIn.wantsPage = true
        watch.checkAndTell()
        await expect("打开了页面") { !standIn.opened.isEmpty }
        XCTAssertEqual(standIn.opened, [PublishedRelease.sample("0.9.1").page])

        standIn.wantsPage = false
        watch.checkAndTell()
        await expect("又说了一次") { standIn.shown.count == 2 }
        await letThingsSettle()
        XCTAssertEqual(standIn.opened.count, 1)
    }

    /// 要不要每天查，只在「我的 Mac」底下问一次。答过「不用」的人点了「检查更新…」，不能又被问一遍。
    func testTheAlertNeverAsksAboutDailyChecks() async throws {
        for app in [UpdateWatch.App.controller, .host] {
            for checksDaily in [nil, false, true] as [Bool?] {
                let standIn = StandIn()
                standIn.memory.checksDaily = checksDaily
                let watch = try standIn.makeWatch(in: app), answers: [Result<PublishedRelease, UpdateProblem>] = [.success(.sample("0.9.1")), .success(.sample("0.9")), .failure(.offline)]
                for (index, latest) in answers.enumerated() {
                    standIn.latest = latest
                    watch.checkAndTell()
                    await expect("说了") { standIn.shown.count == index + 1 }
                    XCTAssertFalse(standIn.shown[index].makeAlert().showsSuppressionButton, "\(app)，\(standIn.shown[index].title)")
                    await letThingsSettle()
                }
                XCTAssertEqual(standIn.memory.checksDaily, checksDaily, "看完一个提示框，选过的不变")
            }
        }
    }

    /// 点「有新版 0.9.1…」说的是已经知道的，不再发请求。
    func testTellingAboutAKnownVersionDoesNotAsk() async throws {
        let standIn = StandIn()
        standIn.memory.latest = .sample("0.9.1")
        let watch = try standIn.makeWatch()
        watch.tellAboutNewer()
        await expect("说了") { standIn.shown.count == 1 }
        XCTAssertEqual(standIn.shown[0].title, "有新版 0.9.1")
        watch.openDownloadPage()
        XCTAssertEqual(standIn.opened, [PublishedRelease.sample("0.9.1").page])
        XCTAssertEqual(standIn.timesAsked, 0)

        let updated = try standIn.makeWatch("0.9.1")
        XCTAssertNil(updated.newer, "换上新版以后就不再说")
        updated.tellAboutNewer()
        updated.openDownloadPage()
        await letThingsSettle()
        XCTAssertEqual(standIn.shown.count, 1)
        XCTAssertEqual(standIn.opened.count, 1)
    }

    // MARK: 问一次要不要每天查

    func testAsksAboutDailyChecksOnlyFromTheSecondOpening() throws {
        let standIn = StandIn(), first = try standIn.makeWatch()
        first.start()
        XCTAssertFalse(first.asksAboutDailyChecks, "头一次打开时人在忙着配对")
        for wants in [true, false] {
            standIn.memory.checksDaily = nil
            let second = try standIn.makeWatch()
            second.start()
            XCTAssertTrue(second.asksAboutDailyChecks)
            second.setChecksDaily(wants)
            XCTAssertFalse(second.asksAboutDailyChecks, "答过就不再问")
            let third = try standIn.makeWatch()
            third.start()
            XCTAssertFalse(third.asksAboutDailyChecks)
        }
    }

    // MARK: 那台 Mac

    func testTheOtherMacIsComparedWithWhatIsKnown() async throws {
        let standIn = StandIn(), watch = try standIn.makeWatch("0.9.1")
        XCTAssertFalse(watch.isOutdated("0.9"), "没查过就不说")
        watch.checkAndTell()
        await expect("查过了") { standIn.shown.count == 1 }
        XCTAssertNil(watch.newer, "这台已经是新的")
        XCTAssertTrue(watch.isOutdated("0.9"))
        for version in ["0.9.1", "v0.9.1", "1.0", "看不懂", "", nil] { XCTAssertFalse(watch.isOutdated(version), version ?? "没报") }
        XCTAssertEqual(standIn.timesAsked, 1)
    }

    // MARK: 说的话

    private func notice(_ status: UpdateWatch.Status, in app: UpdateWatch.App = .controller) throws -> UpdateNotice {
        try XCTUnwrap(UpdateNotice(about: status, current: XCTUnwrap(AppVersion("0.9")), app: app))
    }

    func testWhatTheAlertsSay() throws {
        XCTAssertEqual(try notice(.upToDate).detail, "这台 Mac 上装的是 0.9 版。")
        XCTAssertEqual(try notice(.newer(.sample("0.9.1"))).detail, "修好了断线后连不回来。\n\n两台 Mac 都要换，先换那台。换的时候最好有人在它前面。")
        XCTAssertEqual(try notice(.newer(.sample("0.9.1", summary: "")), in: .host).detail, "两台 Mac 都要换，先换这台。")
        XCTAssertEqual(try notice(.failed(.offline)).detail, "这台 Mac 没有联网，连上再试。")
        XCTAssertNil(UpdateNotice(about: .checking, current: try XCTUnwrap(AppVersion("0.9")), app: .host))
    }

    func testButtons() throws {
        for status in [UpdateWatch.Status.upToDate, .failed(.unreachable), .newer(.sample("0.9.1"))] {
            let notice = try notice(status), alert = notice.makeAlert(), isNewer = notice.page != nil
            XCTAssertEqual(alert.buttons.map(\.title), isNewer ? ["去下载", "以后再说"] : ["好"])
            XCTAssertEqual(alert.buttons.map(\.keyEquivalent), isNewer ? ["\r", "\u{1B}"] : ["\r"])
            XCTAssertEqual(notice.wantsPage(.alertFirstButtonReturn), isNewer)
            XCTAssertFalse(notice.wantsPage(.alertSecondButtonReturn))
        }
    }
}

extension PublishedRelease {
    static func sample(_ version: String, summary: String = "修好了断线后连不回来。") -> Self {
        Self(version: AppVersion(version)!, page: URL(string: "https://github.com/ai-tricky-monkey/PeaceDesk/releases/tag/v\(version)")!, summary: summary)
    }
}

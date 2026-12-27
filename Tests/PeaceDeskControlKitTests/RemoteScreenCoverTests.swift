import AppKit
import PeaceDeskCore
import PeaceDeskLink
import XCTest
@testable import PeaceDeskControlKit

/// 「遮住那台 Mac 的屏幕」：菜单里的一项，各种结果怎么说，以后连上要不要自动遮。
@MainActor final class RemoteScreenCoverTests: XCTestCase {
    private let did = Recorder<SessionAction>()
    private lazy var model = makeModel()

    override func setUp() async throws {
        Offscreen.prepare()
        let before = RemoteTips.rules
        RemoteTips.rules = .inMemory()
        addTeardownBlock { @MainActor in RemoteTips.rules = before }
    }

    private func makeModel() -> RemoteSessionModel {
        let model = RemoteSessionModel(id: .sample(1), hostName: "书房的 Mac mini") { [did] in did.record($0) }
        (model.phase, model.hasPicture) = (.connected, true)
        (model.hostSystem, model.abilities) = ("Mac mini · macOS 26.4", [.coversScreen])
        return model
    }

    /// 那台 Mac 说了一句，这边跟人说了什么。
    private func hear(_ state: ScreenCoverState) -> String? {
        model.notice = nil
        model.screenCoverChanged(to: state)
        return model.notice
    }

    /// 顶上留着的那一条：标题、正文、按钮。没有就是空的。
    private var tip: [String] {
        let tips = RemoteTips()
        tips.follow(model)
        return tips.current?.looks.filter { !$0.isEmpty } ?? []
    }

    private func press(_ title: String, file: StaticString = #filePath, line: UInt = #line) {
        let tips = RemoteTips()
        tips.follow(model)
        guard let button = tips.current?.buttons.first(where: { $0.title == title }) else { return XCTFail("没有「\(title)」", file: file, line: line) }
        button.press()
    }

    private let notCovered = "那台 Mac 的屏幕没遮住"

    func testTheFirstTimeSaysWhatItMeans() {
        XCTAssertNil(hear(.off))
        XCTAssertEqual(did.take(), [], "没要求过就不遮")
        model.coverScreen(true)
        XCTAssertEqual(did.take(), [.coverScreen(true)])
        XCTAssertFalse(model.screenCover.isOn, "那台 Mac 说遮上了才算")
        XCTAssertEqual(hear(.on), "那边的人看到黑屏，按不动键盘鼠标；断开后会锁屏。")
        XCTAssertTrue(model.screenCover.isOn)
        XCTAssertEqual(did.take(), [.rememberScreenCover(true)])
        XCTAssertNil(hear(.on), "没变就不再说")

        model.coverScreen(false)
        XCTAssertEqual(did.take(), [.rememberScreenCover(false), .coverScreen(false)])
        XCTAssertNil(hear(.off), "自己刚关掉的，不用告诉他")
        XCTAssertFalse(model.screenCover.isOn)
        XCTAssertEqual(did.take(), [], "也不会又遮上")

        model.coverScreen(true)
        XCTAssertEqual(hear(.on), "那台 Mac 的屏幕遮住了", "意思说过一次就够了")
    }

    func testItIsCoveredAgainOnEveryConnection() {
        model.screenCover.isAutomatic = true
        XCTAssertNil(hear(.off))
        XCTAssertEqual(did.take(), [.coverScreen(true)])
        XCTAssertEqual(hear(.on), "那台 Mac 的屏幕遮住了")
        // 断线时那边锁了屏、撤了黑幕，接回来以后从头说起。
        XCTAssertNil(hear(.off))
        XCTAssertFalse(model.screenCover.isOn)
        XCTAssertEqual(did.take(), [.coverScreen(true)])
        XCTAssertEqual(hear(.on), "那台 Mac 的屏幕遮住了")
        XCTAssertEqual(did.take(), [], "没人改过主意")
    }

    /// 刚点了要遮，线就断了，那句话没送到。
    func testAClickLostOnTheWayIsSentAgain() {
        model.coverScreen(true)
        XCTAssertNil(hear(.off))
        XCTAssertEqual(did.take(), [.coverScreen(true), .coverScreen(true)])
        XCTAssertNotNil(hear(.on))
        XCTAssertEqual(did.take(), [.rememberScreenCover(true)])
    }

    /// 人家就坐在跟前，不能跟他抢。
    func testTakenBackByThePersonThere() {
        model.screenCover.isAutomatic = true
        XCTAssertNotNil(hear(.on))
        // 马上再点也遮不上，不给按钮。
        for _ in 0..<2 {
            _ = hear(model.screenCover.isOn ? .takenBack : .failed(.takenBackRecently))
            XCTAssertEqual(tip, [notCovered, "那边的人刚把屏幕收回去，过 10 分钟才能再遮。"])
            XCTAssertFalse(model.screenCover.isOn)
        }
        XCTAssertEqual(did.take(), [], "不马上再遮。下次连上还自动遮")
        model.coverScreen(true)
        XCTAssertNil(hear(.failed(.takenBackRecently)))
        XCTAssertEqual(did.take(), [.coverScreen(true)], "过一阵就好，照样记着")
    }

    /// 人以为它遮着、其实敞着，这句话不能一闪就过去。
    func testEveryFailureSaysWhyAndStays() {
        let reasons: [(ScreenCoverFailure, String?)] = [
            (.passwordNotImmediate, "它锁屏后不会马上要密码。在它的「系统设置 → 锁定屏幕」里把「需要密码」改成「立即」。"),
            (.passwordUnknown, "没查到它锁屏后要不要密码。"),
            (.accessibilityDenied, Wording.howToAllowControl(onHost: model.hostSystem, controlsOnlyChosenApps: false) + "。"),
            (.inputNotBlocked, "挡不住它的键盘鼠标。"), (.pictureNotExcluded, "遮上的话，这边也只看得到黑屏。"),
            (.interrupted, nil), (ScreenCoverFailure(rawValue: "以后才有的原因"), nil),
        ]
        for (failure, reason) in reasons {
            model.coverScreen(true)
            XCTAssertNil(hear(.failed(failure)), "已经有一条留着了，不用再闪一句")
            XCTAssertEqual(tip, [notCovered] + [reason].compactMap(\.self) + ["再试一次"])
            XCTAssertFalse(model.screenCover.isOn)
        }
        XCTAssertEqual(did.take(), reasons.map { _ in .coverScreen(true) }, "从没遮成过，没有什么要改的")
    }

    /// 点了也没遮上，还是要自动遮：人没说不要。不然下次连上就敞着，也没人告诉他。
    func testFailingAfterAClickKeepsCoveringByItself() {
        model.screenCover.isAutomatic = true
        XCTAssertNil(hear(.off))
        XCTAssertNil(hear(.failed(.passwordNotImmediate)))
        XCTAssertEqual(did.take(), [.coverScreen(true)])
        press("再试一次")
        XCTAssertNil(hear(.failed(.passwordNotImmediate)))
        XCTAssertEqual(did.take(), [.coverScreen(true)], "没有去改记着的")
        XCTAssertEqual(model.screenCover.isAutomatic, true)
        XCTAssertEqual(tip.first, notCovered)
        XCTAssertNil(hear(.off))
        XCTAssertEqual(did.take(), [.coverScreen(true)], "下次连上照样试")
    }

    /// 遮上要等十几秒。点下去没有动静，人会以为没点着。
    func testTryingAgainSaysSo() {
        model.coverScreen(true)
        XCTAssertEqual(tip, [], "头一次点，成不成都还没说")
        XCTAssertNil(hear(.failed(.passwordUnknown)))
        press("再试一次")
        XCTAssertEqual(did.take(), [.coverScreen(true), .coverScreen(true)])
        XCTAssertEqual(tip, [notCovered, "正在再试…"])
        XCTAssertEqual(hear(.on), "那边的人看到黑屏，按不动键盘鼠标；断开后会锁屏。")
        XCTAssertNil(model.screenCover.failure, "遮上了，那一条就走")
        XCTAssertEqual(did.take(), [.rememberScreenCover(true)])
        // 断了重连，它自己又在试。
        XCTAssertNil(hear(.failed(.interrupted)))
        XCTAssertNil(hear(.off))
        XCTAssertEqual(tip, [notCovered, "正在再试…"])
    }

    /// 关掉过的，自己重试又没成也不再说；人又点了一次，才是新的一回。
    func testAClosedTipComesBackWhenThePersonTriesAgain() async throws {
        /// 模型的变化要在主线程上转一圈才送到。
        func settle() async { for _ in 0..<20 { await Task.yield() } }
        let tips = RemoteTips()
        model.screenCover.isAutomatic = true
        XCTAssertNil(hear(.failed(.interrupted)))
        tips.follow(model)
        tips.close(try XCTUnwrap(tips.current))
        XCTAssertNil(tips.current)
        for state in [ScreenCoverState.off, .failed(.interrupted)] {
            XCTAssertNil(hear(state))
            await settle()
            XCTAssertNil(tips.current)
        }
        model.coverScreen(true)
        XCTAssertNil(hear(.failed(.interrupted)))
        await settle()
        XCTAssertEqual(tips.current?.title, notCovered)
        XCTAssertEqual(tips.current?.stay, .untilClosed)
    }

    /// 用着用着不再遮着了，也是同一条。
    func testLosingTheCoverIsSaid() {
        XCTAssertNotNil(hear(.on))
        XCTAssertNil(hear(.failed(.interrupted)))
        XCTAssertEqual(tip, [notCovered, "再试一次"])
        XCTAssertFalse(model.screenCover.isOn)
        // 别的主控端遮的，这边接着用。断线那会儿撤掉了，不替他再遮，但要说一声。
        XCTAssertNotNil(hear(.on))
        XCTAssertNil(model.screenCover.failure, "又遮上了，那一条就走")
        XCTAssertNil(hear(.off))
        XCTAssertEqual(tip, [notCovered, "再试一次"])
        XCTAssertEqual(did.take(), [])
    }

    /// 小窗里不说要人动手的事，可屏幕露出来了，盯着小窗的人也该知道。
    func testTheMiniWindowIsToldToo() {
        model.isMini = true
        XCTAssertNotNil(hear(.on))
        for state in [ScreenCoverState.takenBack, .failed(.passwordNotImmediate)] { XCTAssertEqual(hear(state), notCovered) }
        XCTAssertEqual(hear(.on), "那边的人看到黑屏，按不动键盘鼠标；断开后会锁屏。")
        XCTAssertEqual(hear(.off), notCovered)
        model.isMini = false
        XCTAssertEqual(tip.first, notCovered, "回到大窗口，那一条还在")
    }

    func testItIsInTheMoreMenu() throws {
        let controller = RemoteWindowController(model: model, screenView: StandInPicture(), noticeLifetime: { _ in .seconds(60) }), screen = Offscreen(controller.window!)
        defer { controller.close() }
        func item() throws -> NSMenuItem? {
            screen.settle()
            let more = try XCTUnwrap(screen.window.toolbar?.items.first { $0.itemIdentifier.rawValue == "更多" } as? NSMenuToolbarItem)
            more.menu.update()
            return more.menu.item(withTitle: "遮住那台 Mac 的屏幕")
        }
        func choose() throws {
            let item = try XCTUnwrap(item()), menu = try XCTUnwrap(item.menu)
            menu.performActionForItem(at: menu.index(of: item))
        }
        try choose()
        XCTAssertEqual(did.take(), [.coverScreen(true)])
        XCTAssertEqual(try item()?.state, .off, "还没遮上")
        XCTAssertNotNil(hear(.on))
        XCTAssertEqual(try item()?.state, .on)
        XCTAssertEqual(did.take(), [.rememberScreenCover(true)])
        try choose()
        XCTAssertEqual(did.take(), [.rememberScreenCover(false), .coverScreen(false)])
        XCTAssertNil(hear(.off))
        try choose()
        XCTAssertNil(hear(.failed(.inputNotBlocked)))
        XCTAssertNotNil(try item(), "遮不上也留着，点了再试")
        model.abilities = []
        XCTAssertNil(try item(), "旧版的那台 Mac 不会")
    }

    /// 一直遮不上的那台：上面那一项总是没勾着，点它只会再试一次。得有地方说「算了」，不然每次连上都要试、都要说，解锁也一直等着它。
    func testCoveringByItselfCanBeGivenUp() throws {
        let controller = RemoteWindowController(model: model, screenView: StandInPicture(), noticeLifetime: { _ in .seconds(60) }), screen = Offscreen(controller.window!)
        defer { controller.close() }
        func item() throws -> NSMenuItem? {
            screen.settle()
            let more = try XCTUnwrap(screen.window.toolbar?.items.first { $0.itemIdentifier.rawValue == "更多" } as? NSMenuToolbarItem)
            more.menu.update()
            return more.menu.item(withTitle: "连上时不再自动遮")
        }
        model.screenCover.isAutomatic = true
        XCTAssertNil(try item(), "还不知道遮不遮得上")
        XCTAssertNil(hear(.failed(.passwordNotImmediate)))
        let found = try XCTUnwrap(item()), menu = try XCTUnwrap(found.menu)
        XCTAssertEqual(controller.state.tips.current?.title, notCovered)
        menu.performActionForItem(at: menu.index(of: found))
        XCTAssertEqual(did.take(), [.rememberScreenCover(false), .coverScreen(false)])
        XCTAssertNil(try item())
        XCTAssertNil(controller.state.tips.current)
        XCTAssertNil(hear(.off))
        XCTAssertEqual(did.take(), [])
    }

    func testTheChoiceIsSavedWithThatMac() throws {
        var host = SavedHost.sample(1, "书房的 Mac mini")
        let old = try JSONEncoder().encode(host)
        XCTAssertFalse(String(decoding: old, as: UTF8.self).contains("coversScreen"))
        XCTAssertNil(try JSONDecoder().decode(SavedHost.self, from: old).coversScreen, "旧版存下的没有这一项")
        host.coversScreen = true
        XCTAssertEqual(try JSONDecoder().decode(SavedHost.self, from: JSONEncoder().encode(host)), host)
    }

    /// 每句话存一张图，给人看。平时跳过，要看时设 `PEACEDESK_SHOTS=<文件夹>` 再跑。
    func testPictures() throws {
        try XCTSkipIf(Offscreen.shotsFolder == nil, "没设 PEACEDESK_SHOTS")
        let normal = NSSize(width: 1000, height: 620), smallest = NSSize(width: 640, height: 420)
        let states: [(name: String, state: ScreenCoverState, isDark: Bool, size: NSSize)] = [
            ("cover-first-time", .on, false, normal), ("cover-taken-back-dark", .takenBack, true, normal), ("cover-lost", .failed(.interrupted), false, normal),
            ("cover-password-not-immediate", .failed(.passwordNotImmediate), false, normal), ("cover-password-not-immediate-dark", .failed(.passwordNotImmediate), true, normal),
            ("cover-accessibility-narrow-dark", .failed(.accessibilityDenied), true, smallest),
            ("cover-password-not-immediate-narrow", .failed(.passwordNotImmediate), false, smallest),
        ]
        func save(_ name: String, isDark: Bool, size: NSSize) {
            let controller = RemoteWindowController(model: model, screenView: StandInPicture(), noticeLifetime: { _ in .seconds(60) })
            controller.window!.setContentSize(size)
            Offscreen(controller.window!, dark: isDark).save(name)
            controller.close()
        }
        for (name, state, isDark, size) in states {
            model = makeModel()
            model.screenCoverChanged(to: state)
            save(name, isDark: isDark, size: size)
        }
        model = makeModel()
        model.screenCover.isAutomatic = true
        for state in [ScreenCoverState.failed(.passwordNotImmediate), .off] { model.screenCoverChanged(to: state) }
        save("cover-trying-again", isDark: false, size: normal)
    }
}

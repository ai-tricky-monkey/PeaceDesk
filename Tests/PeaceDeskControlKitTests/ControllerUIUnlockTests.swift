import AppKit
import PeaceDeskCore
import SwiftUI
import XCTest
@testable import PeaceDeskControlKit

/// 替人解锁那台 Mac：提示、菜单和记密码的小窗说什么，点下去做什么。
@MainActor final class ControllerUIUnlockTests: XCTestCase {
    private var did: [String] = [], entered: [ControllerMessage] = []
    private lazy var model = makeModel()
    private lazy var screen = makeScreen()

    override func setUp() async throws { Offscreen.prepare() }

    private func makeModel() -> RemoteSessionModel {
        let model = RemoteSessionModel(id: .sample(1), hostName: "书房的 Mac mini")
        (model.phase, model.hasPicture, model.abilities) = (.connected, true, [.unlock])
        (model.unlock.userName, model.unlock.hasPassword) = ("demo", true)
        model.unlock.perform = { [unowned self] action in
            switch action {
            case .unlock: did.append("解锁")
            case .startRemembering: did.append("去记")
            case .remember(let password): entered.append(password.message)
            case .stopRemembering: did.append("不记了")
            case .forget: did.append("忘掉")
            case .declineQuestion: did.append("不要")
            case .questionWasRead: did.append("问过了")
            }
        }
        return model
    }

    /// 和真的窗口一样，把说话的那一层铺满。
    private func makeScreen() -> Offscreen {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 560), styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = RemoteOverlayView(rootView: RemoteOverlay(model: model, window: RemoteWindowState(), areas: ClickableAreas()))
        return Offscreen(window)
    }

    // MARK: 提示

    func testALockedMacOffersTheFingerprint() {
        model.screen = .locked
        screen.settle()
        XCTAssertTrue(screen.says("已锁屏"))
        screen.press("按指纹解锁")
        XCTAssertEqual(did, ["解锁"])
    }

    /// 没存过的，头一次就告诉他可以存：输一次，既解了锁又记下来。
    func testALockedMacWithoutASavedPasswordOffersToRememberIt() {
        (model.unlock.hasPassword, model.screen) = (false, .locked)
        screen.settle()
        XCTAssertTrue(screen.says("已锁屏，直接输密码"))
        XCTAssertEqual(screen.buttonNames.sorted(), ["关掉这条提示", "记住密码…"].sorted())
        screen.press("记住密码…")
        XCTAssertEqual(did, ["去记"])
        // 停用了的，自己输一次以后会问要不要更新。不会替人解锁的、还不知道是哪个账号的，点了也没用。
        let changes: [(RemoteSessionModel) -> Void] = [{ ($0.unlock.hasPassword, $0.unlock.wasRejected) = (true, true) }, { $0.abilities = [] }, { $0.unlock.userName = nil }]
        for change in changes {
            let other = makeModel()
            (other.unlock.hasPassword, other.screen) = (false, .locked)
            change(other)
            let tips = RemoteTips()
            tips.follow(other)
            XCTAssertEqual(tips.current?.title, "已锁屏，直接输密码")
            XCTAssertEqual(tips.current?.buttons.map(\.title), [])
            XCTAssertEqual(tips.current?.stay, .whileReading, "没有要点的，读完自己走")
        }
    }

    /// 解开了桌面就露出来。说好了遮着的，没遮住、为什么，都要在他点之前说。那边有人收回去的，那台也锁着。
    func testUnlockingWithoutACoverSaysSo() {
        (model.screen, model.screenCover.isAutomatic) = (.locked, true)
        screen.settle()
        XCTAssertTrue(screen.says("已锁屏"))
        XCTAssertFalse(screen.says("没遮住"), "还不知道遮不遮得上")
        for (failure, isTryingAgain, reason) in [(ScreenCoverFailure.interrupted, true, "正在再试…"), (.takenBackRecently, false, "那边的人刚把屏幕收回去"), (.passwordNotImmediate, false, "它锁屏后不会马上要密码")] {
            (model.screenCover.failure, model.screenCover.isAwaited) = (failure, isTryingAgain)
            screen.settle()
            XCTAssertTrue(screen.says("已锁屏，那台 Mac 的屏幕没遮住") && screen.says(reason), reason)
        }
        screen.press("照样解锁")
        XCTAssertEqual(did, ["解锁"])
        // 关掉它，还有一条能再试着遮。
        screen.press("关掉这条提示")
        XCTAssertEqual(screen.buttonNames.sorted(), ["关掉这条提示", "再试一次"].sorted())
        // 没锁着的时候桌面正敞着，先说这个。
        (model.unlock.question, model.screen) = (.remember, .unlocked)
        screen.settle()
        XCTAssertTrue(screen.says("它锁屏后不会马上要密码"))
    }

    func testEveryOutcomeSaysWhatToDoNext() {
        model.screen = .locked
        let outcomes: [(UnlockModel.Stage, String, [String])] = [
            (.unlocking, "正在解锁", []), (.failed(.rejected), "密码可能改过了", []), (.failed(.neverWorked), "存着的密码可能打错了", []), (.failed(.notReady), "一个字都没打", ["再试一次"]),
            (.failed(.interrupted), "停下了", []), (.failed(.noAnswer), "没说解开没有", ["再试一次"]), (.failed(.unreadable), "打不开", []),
        ]
        for (stage, says, buttons) in outcomes {
            (model.unlock.stage, model.unlock.wasRejected) = (stage, [.failed(.rejected), .failed(.neverWorked)].contains(stage))
            screen.settle()
            XCTAssertTrue(screen.says(says), "\(stage)：\(screen.texts)")
            XCTAssertEqual(screen.buttonNames.filter { $0 != "关掉这条提示" }, buttons)
            // 不能再试的，都要说怎么办。
            if buttons.isEmpty, stage != .unlocking { XCTAssertTrue(screen.says("手动输一次"), "\(stage)") }
            // 「更多」一打开看不到「忘掉」，它在里面一层。
            if stage == .failed(.unreadable) { XCTAssertTrue(screen.says("在「更多 → \(rarely)」里忘掉它"), "\(screen.texts)") }
            guard let tip = UnlockTip(about: model) else { return XCTFail("\(stage) 没有提示") }
            XCTAssertNotNil(NSImage(systemSymbolName: tip.symbol, accessibilityDescription: nil), tip.symbol)
        }
    }

    func testQuestionsComeAfterTheMacIsOpen() throws {
        for (question, says, no, yes) in [(UnlockModel.Question.remember, "要记住那台 Mac 的密码吗", "不要", "记住…"), (.update, "要更新存着的密码吗", "不用", "更新…")] {
            (model.unlock.question, model.screen) = (question, .locked)
            screen.settle()
            XCTAssertFalse(screen.says(says), "锁着的时候先解锁")
            model.screen = .unlocked
            screen.settle()
            XCTAssertTrue(screen.says(says))
            screen.press(yes)
            screen.press(no)
            XCTAssertEqual(did, ["去记", "不要"])
            did = []
            XCTAssertNotNil(NSImage(systemSymbolName: try XCTUnwrap(UnlockTip(about: model)).symbol, accessibilityDescription: nil))
        }
    }

    /// 只问一次，所以要真的摆出来、够他读完一遍，才算问过。
    func testTheQuestionCountsOnlyOnceItWasRead() {
        let clock = HandClock(), before = RemoteTips.rules
        RemoteTips.rules = .inMemory()
        RemoteTips.rules.wait = clock.wait
        addTeardownBlock { @MainActor in RemoteTips.rules = before }
        // 前面有更要紧的占着。
        (model.unlock.hasPassword, model.unlock.question, model.problems) = (false, .remember, [.lockFailed])
        clock.pass(20, on: screen)
        XCTAssertTrue(screen.says("没锁上屏"))
        XCTAssertEqual(did, [])
        model.problems = []
        clock.pass(5, on: screen)
        XCTAssertTrue(screen.says("要记住那台 Mac 的密码吗"))
        XCTAssertEqual(did, [], "一闪就过去的不算")
        clock.pass(1, on: screen)
        XCTAssertEqual(did, ["问过了"])
        XCTAssertTrue(screen.says("要记住那台 Mac 的密码吗"), "还留着等他答")
    }

    /// 那台 Mac 是旧版，或者现在打不了字：什么都不出现。断线以后，说过的都是旧的。
    func testNothingShowsWhenTheMacCannotDoIt() throws {
        (model.unlock.question, model.unlock.stage) = (.remember, .failed(.rejected))
        let changes: [(RemoteSessionModel) -> Void] = [{ $0.abilities = [] }, { ($0.abilities, $0.problems) = ([.unlock], [.accessibilityDenied]) }, { ($0.problems, $0.phase) = ([], .reconnecting(since: .now)) }]
        for change in changes {
            change(model)
            for state in [ScreenState.locked, .unlocked, .loginWindow] {
                model.screen = state
                XCTAssertNil(UnlockTip(about: model))
            }
        }
        (model.phase, model.abilities) = (.connected, [])
        XCTAssertEqual(try offered(), [])
        XCTAssertEqual(try offered(in: rarely), [])
    }

    // MARK: 菜单

    private let rarely = "不常改的", remember = "记住那台 Mac 的密码…", forget = "忘掉那台 Mac 的密码…"
    private lazy var remote = RemoteWindowController(model: model, screenView: NSView())
    private lazy var remoteWindow = Offscreen(remote.window!)

    /// - Parameter submenu: 「更多」里的哪一层，nil 是第一层。
    private func menu(_ submenu: String? = nil) throws -> NSMenu {
        remoteWindow.settle()
        var menu = try XCTUnwrap(remoteWindow.window.toolbar?.items.first { $0.itemIdentifier.rawValue == "更多" } as? NSMenuToolbarItem).menu
        menu.update()
        if let submenu { menu = try XCTUnwrap(menu.item(withTitle: submenu)?.submenu, "没有「\(submenu)」，只有 \(menu.items.map(\.title))") }
        menu.update()
        return menu
    }

    /// 和密码有关的几项。
    private func offered(in submenu: String? = nil) throws -> [String] {
        try menu(submenu).items.filter { $0.title.contains("密码") || $0.title.contains("解锁") }.map { $0.isEnabled ? $0.title : "（点不了）\($0.title)" }
    }

    private func choose(_ title: String, in submenu: String? = nil) throws {
        let menu = try menu(submenu), index = menu.indexOfItem(withTitle: title)
        guard index >= 0 else { return XCTFail("没有「\(title)」，只有 \(menu.items.map(\.title))") }
        menu.performActionForItem(at: index)
    }

    /// 锁着的时候马上要用的放第一层，记住和忘掉一年用不了一次。
    func testMenuFitsWhatIsSaved() throws {
        func check(_ now: [String], _ saved: [String], _ why: String = "", line: UInt = #line) throws {
            XCTAssertEqual(try offered(), now, why, line: line)
            XCTAssertEqual(try offered(in: rarely), saved, why, line: line)
        }
        try check([], [forget])
        model.screen = .locked
        try check(["按指纹解锁"], [forget])
        // 点了也没有用的时候不出现。
        model.problems = [.accessibilityDenied]
        try check([], [forget])
        (model.problems, model.phase) = ([], .reconnecting(since: .now))
        try check([], [forget])
        model.phase = .connected
        model.unlock.wasRejected = true
        try check(["更新密码…"], [forget])
        (model.unlock.hasPassword, model.unlock.wasRejected) = (false, false)
        try check([], [remember])
        model.unlock.userName = nil
        try check([], ["（点不了）\(remember)"], "还不知道是哪个账号的")
    }

    func testTheMenuUnlocksAndRemembers() throws {
        model.screen = .locked
        try choose("按指纹解锁")
        model.unlock.wasRejected = true
        try choose("更新密码…")
        (model.unlock.hasPassword, model.unlock.wasRejected) = (false, false)
        try choose(remember, in: rarely)
        XCTAssertEqual(did, ["解锁", "去记", "去记"])
    }

    /// 点错一下，密码就要再输一遍才存得回来。
    func testForgettingThePasswordAsksFirst() throws {
        var asked: [RemoteQuestion] = []
        _ = remoteWindow
        remote.state.ask = { asked.append($0) }
        try choose(forget, in: rarely)
        XCTAssertEqual(did, [], "还没答应")
        let question = try XCTUnwrap(asked.first), alert = question.makeAlert()
        XCTAssertEqual([alert.messageText, alert.informativeText], ["忘掉「书房的 Mac mini」的密码？", "以后锁屏时要自己输。"])
        XCTAssertEqual(alert.buttons.map(\.title), ["忘掉", "取消"])
        question.proceed()
        XCTAssertEqual(did, ["忘掉"])
    }

    // MARK: 小窗

    private func openSheet() throws -> (Offscreen, NSSecureTextField) {
        model.unlock.entry = .typing()
        let sheet = Offscreen(RememberPasswordSheet(session: model), width: 380)
        return (sheet, try XCTUnwrap(sheet.find(NSSecureTextField.self)))
    }

    private func type(_ text: String, into field: NSSecureTextField, of sheet: Offscreen) throws {
        XCTAssertTrue(sheet.window.makeFirstResponder(field))
        try XCTUnwrap(field.currentEditor() as? NSTextView).insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
        sheet.settle()
    }

    func testTheSheetHandsOverThePasswordAndForgetsIt() throws {
        model.screen = .locked
        let (sheet, field) = try openSheet()
        XCTAssertNotNil(field.currentEditor(), "一出来就能打字")
        XCTAssertTrue(sheet.says("记住「书房的 Mac mini」的密码") && sheet.says("先用它解锁一次") && sheet.says("想好再存"))
        XCTAssertEqual(field.placeholderString, "demo 的登录密码")
        XCTAssertEqual(sheet.buttons.first { $0.label == "记住" }?.isEnabled, false, "还没输")
        try type("open sesame", into: field, of: sheet)
        sheet.press("记住")
        XCTAssertEqual(entered, [.unlock(password: Data("open sesame".utf8))])
        XCTAssertEqual(field.stringValue, "", "交出去以后，框里不留")

        // 回车和点按钮一样。
        try type("again", into: field, of: sheet)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(field.action), to: field.target, from: field))
        XCTAssertEqual(entered.count, 2)
        // 空着按回车什么都不会发生。点「取消」、换到别处，也不能当成输完了。
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(field.action), to: field.target, from: field))
        try type("half", into: field, of: sheet)
        sheet.window.makeFirstResponder(nil)
        sheet.press("取消")
        XCTAssertEqual(entered.count, 2)
        XCTAssertEqual(did, ["不记了"])
    }

    func testTheSheetSaysWhatWillHappen() throws {
        let (sheet, field) = try openSheet()
        XCTAssertTrue(sheet.says("现在没锁着，先存下来"))
        try type("open sesame", into: field, of: sheet)
        model.phase = .reconnecting(since: .now)
        sheet.settle()
        XCTAssertTrue(sheet.says("连接断了"))
        XCTAssertEqual(sheet.buttons.first { $0.label == "记住" }?.isEnabled, false)
        (model.phase, model.screen, model.unlock.entry) = (.connected, .locked, .checking)
        sheet.settle()
        XCTAssertTrue(sheet.says("正在用它解锁"))
        XCTAssertFalse(field.isEnabled)
        XCTAssertNil(field.currentEditor(), "试的时候打的字不能再进去")
        model.unlock.entry = .typing(problem: "没能存下来：磁盘满了")
        sheet.settle()
        XCTAssertTrue(sheet.says("磁盘满了"))
        XCTAssertNotNil(field.currentEditor(), "再输一次，不用先点一下")
        model.unlock.entry = .stopped("密码不对，没有存。")
        sheet.settle()
        XCTAssertTrue(sheet.says("密码不对，没有存。"))
        XCTAssertEqual(sheet.buttonNames, ["关闭"], "这次锁屏不能再试了")
        sheet.press("关闭")
        XCTAssertEqual(did, ["不记了"])
    }

    func testAPasswordTheLockScreenCannotTakeIsRefusedHere() throws {
        let (sheet, field) = try openSheet()
        try type(String(repeating: "a", count: 257), into: field, of: sheet)
        sheet.press("记住")
        XCTAssertEqual(entered, [])
        XCTAssertTrue(sheet.says("锁屏界面输不了"))
    }
}

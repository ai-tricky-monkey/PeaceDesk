import AppKit
import PeaceDeskCore
import SwiftUI
import XCTest
@testable import PeaceDeskControlKit

/// 存密码、按指纹解锁的每个样子各存一张图，给人看。平时跳过，要看时设 `PEACEDESK_SHOTS=<文件夹>` 再跑。
@MainActor final class ControllerUIUnlockScreenshotTests: XCTestCase {
    private static let longName = "工作室里那台名字特别特别长长到一行放不下的 Mac Studio（二楼靠窗）"
    private static let smallest = NSSize(width: 640, height: 420)

    override func setUp() async throws {
        try XCTSkipIf(Offscreen.shotsFolder == nil, "没设 PEACEDESK_SHOTS")
        Offscreen.prepare()
    }

    private func makeSession(_ name: String = "书房的 Mac mini") -> RemoteSessionModel {
        let model = RemoteSessionModel(id: .sample(1), hostName: name)
        (model.phase, model.hasPicture) = (.connected, true)
        model.route = ConnectionRoute(kind: .localNetwork, address: "192.0.2.10")
        model.features = [.sound, .clipboard, .files]
        model.abilities = [.unlock]
        (model.unlock.userName, model.unlock.hasPassword) = ("demo", true)
        return model
    }

    func testTips() {
        func save(_ name: String, dark: Bool = false, size: NSSize = NSSize(width: 1000, height: 620), change: (RemoteSessionModel) -> Void) {
            let model = makeSession()
            change(model)
            let controller = RemoteWindowController(model: model, screenView: StandInPicture())
            controller.window!.setContentSize(size)
            Offscreen(controller.window!, dark: dark).save("unlock-tip-\(name)")
            controller.close()
        }
        save("ready") { $0.screen = .locked }
        save("ready-dark", dark: true) { $0.screen = .locked }
        save("ready-narrow", size: Self.smallest) { $0.screen = .locked }
        save("ready-not-covered") { ($0.screen, $0.screenCover.failure) = (.locked, .takenBackRecently) }
        save("ready-not-covered-narrow-dark", dark: true, size: Self.smallest) { ($0.screen, $0.screenCover.failure) = (.locked, .passwordNotImmediate) }
        save("unlocking-dark", dark: true) { ($0.screen, $0.unlock.stage) = (.locked, .unlocking) }
        for failure in [UnlockModel.Failure.rejected, .neverWorked, .notReady, .interrupted, .noAnswer, .unreadable] {
            save("failed-\(failure)", size: Self.smallest) { ($0.screen, $0.unlock.stage) = (.locked, .failed(failure)) }
        }
        func lockedOutOfSight(_ model: RemoteSessionModel) { (model.screen, model.hasPicture, model.problems) = (.locked, false, [.captureFailed]) }
        save("out-of-sight", change: lockedOutOfSight)
        save("out-of-sight-dark", dark: true, change: lockedOutOfSight)
        save("out-of-sight-not-covered") { lockedOutOfSight($0); $0.screenCover.failure = .takenBackRecently }
        save("out-of-sight-unlocking") { lockedOutOfSight($0); $0.unlock.stage = .unlocking }
        save("out-of-sight-failed", size: Self.smallest) { lockedOutOfSight($0); $0.unlock.stage = .failed(.notReady) }
        save("remember") { $0.unlock.question = .remember }
        save("remember-narrow-dark", dark: true, size: Self.smallest) { $0.unlock.question = .remember }
        save("update") { $0.unlock.question = .update }
    }

    func testSheet() {
        func save(_ name: String, _ entry: UnlockModel.Entry, dark: Bool = false, host: String = "书房的 Mac mini", change: (RemoteSessionModel) -> Void = { _ in }) {
            let model = makeSession(host)
            // 总是先输了才去试。
            (model.unlock.entry, model.screen) = (entry == .checking ? .typing() : entry, .locked)
            change(model)
            let sheet = Offscreen(RememberPasswordSheet(session: model), width: 380, dark: dark)
            model.unlock.entry = entry
            sheet.save("unlock-sheet-\(name)")
        }
        save("locked", .typing())
        save("locked-dark", .typing(), dark: true)
        save("not-locked", .typing()) { $0.screen = .unlocked }
        save("checking-dark", .checking, dark: true)
        save("try-again", .typing(problem: "密码框没出来，一个字都没打。再点一次「记住」。"))
        save("wrong", .stopped("没解开，密码可能打错了，没有存。先在画面里自己输一次，解开以后再来记。"))
        save("disconnected", .typing()) { $0.phase = .reconnecting(since: .now) }
        save("long-name", .typing(), host: Self.longName)
    }

    func testMenu() throws {
        let model = makeSession(), controller = RemoteWindowController(model: model, screenView: NSView()), window = Offscreen(try XCTUnwrap(controller.window))
        let menu = try XCTUnwrap(window.window.toolbar?.items.first { $0.itemIdentifier.rawValue == String(localized: "更多") } as? NSMenuToolbarItem).menu
        func save(_ name: String) {
            window.settle()
            Offscreen.save(menu, opening: "不常改的", as: "unlock-menu-\(name)")
        }
        save("saved")
        model.screen = .locked
        save("saved-locked")
        model.unlock.wasRejected = true
        save("rejected")
        (model.unlock.hasPassword, model.unlock.wasRejected) = (false, false)
        save("not-saved")
        model.abilities = []
        save("old-host")
    }

    func testForgetQuestion() throws {
        for (name, host, dark) in [("forget", "书房的 Mac mini", false), ("forget-dark", "书房的 Mac mini", true), ("forget-long", Self.longName, false)] {
            let model = makeSession(host), controller = RemoteWindowController(model: model, screenView: NSView()), window = Offscreen(try XCTUnwrap(controller.window))
            var asked: RemoteQuestion?
            controller.state.ask = { asked = $0 }
            let more = try XCTUnwrap(window.window.toolbar?.items.first { $0.itemIdentifier.rawValue == String(localized: "更多") } as? NSMenuToolbarItem).menu
            let rarely = try XCTUnwrap(more.item(withTitle: String(localized: "不常改的"))?.submenu)
            rarely.performActionForItem(at: rarely.indexOfItem(withTitle: String(localized: "忘掉那台 Mac 的密码…")))
            let alert = try XCTUnwrap(asked).makeAlert()
            alert.layout()
            Offscreen(alert.window, dark: dark).save("unlock-\(name)")
            controller.close()
        }
    }
}

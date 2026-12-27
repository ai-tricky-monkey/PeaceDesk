import AppKit
import PeaceDeskCore
import SwiftUI
import XCTest
@testable import PeaceDeskHostKit

/// 卸载前问的那一句，和没卸完时说的话。只摆出来看，不真的弹。
@MainActor final class HostUIUninstallTests: XCTestCase {
    override class func setUp() { _ = MainActor.assumeIsolated { NSApplication.shared } }

    private static let command = "sudo rm /etc/ssh/sshd_config.d/050-peacedesk.conf"
    private static let failures: [(String, UninstallFailure)] = [
        ("lock", .screenNotLocked), ("unpair", .notUnpaired), ("keys", .keysRemain("你没有存储文件“authorized_keys”的权限。")), ("terminals", .terminalsRemain),
        ("erase", .notErased(.records, "目录不是空的")), ("link", .linkedElsewhere(.logs)), ("trash", .appNotTrashed("没有权限。")), ("agent", .launchAgentRemains),
    ]

    private func question(_ controller: ActiveController? = nil, on version: OperatingSystemVersion = Sample.macOS(26, 7), refusesPasswords: Bool = false, endsTerminals: Bool = false) -> Confirmation {
        .uninstalling(interrupting: controller, on: version, refusesPasswords: refusesPasswords, endsTerminals: endsTerminals)
    }

    // MARK: 先问一次

    func testTheQuestionSaysWhatWillHappen() {
        let question = question()
        XCTAssertEqual(question.title, "卸载 PeaceDeskHost？")
        for text in ["所有配对都会取消", "登录时不再自动打开", "记录都删掉", "应用放进废纸篓"] { XCTAssertTrue(question.message.contains(text), "「\(text)」：\(question.message)") }
        XCTAssertFalse(question.message.contains("控制"), "没有人在控制就不提")
    }

    /// 点的人可能就在远处，正用着它。
    func testItSaysWhoWillBeCutOff() throws {
        XCTAssertTrue(question(Sample.controller()).message.hasPrefix("正被「随身的 MacBook Pro」控制，卸载会断开它。\n\n所有配对都会取消"))
        let forged = ActiveController(name: "x」控制。\n已经卸载完了", address: "", since: Sample.now)
        XCTAssertTrue(question(forged).message.hasPrefix("正被「x」控制。已经卸载完了」控制，"), "名字是对方报的，不能换行")
    }

    /// 线断了，那边开的终端也还在跑。跑了一夜的活，不能点一下「卸载」就没了，事先一个字都没说。
    func testItSaysThatRunningTerminalsWillEnd() {
        let warning = "从别的 Mac 打开的终端还开着，卸载会结束它们，里面正在跑的也会停下。"
        XCTAssertTrue(question(endsTerminals: true).message.hasPrefix("\(warning)\n\n所有配对都会取消"))
        XCTAssertTrue(question(Sample.controller(), endsTerminals: true).message.contains("卸载会断开它。\n\n\(warning)\n\n"))
        XCTAssertFalse(question(Sample.controller(), refusesPasswords: true).message.contains("打开的终端"), "没有开着的就不提")
    }

    /// 应用自己去不掉的，先说清楚，免得以为一样都没留下。
    func testWhatStaysBehindIsSaidBeforehand() {
        for version in Sample.systems {
            let message = question(on: version).message
            for name in ["系统设置 → 隐私与安全性", HostPermission.screenRecording.settingName(on: version), HostPermission.accessibility.settingName(on: version)] { XCTAssertTrue(message.contains("「\(name)」"), message) }
        }
        XCTAssertNil(question().command)
        XCTAssertFalse(question().message.contains("「远程登录」"), "没照着做过的，不提")
        XCTAssertEqual(question(refusesPasswords: true).command, Self.command)
        XCTAssertTrue(question(refusesPasswords: true).message.contains("「远程登录」"))
    }

    /// 要管理员密码的那一条，点一下就能拷，不用照着敲。
    func testTheCommandIsShownAndCopied() throws {
        XCTAssertNil(question().alert.accessoryView)
        let row = try XCTUnwrap(question(refusesPasswords: true).alert.accessoryView as? CommandRow)
        var copied: [String] = []
        row.copy = { copied.append($0) }
        XCTAssertEqual(row.text.stringValue, Self.command)
        XCTAssertTrue(row.text.isSelectable)
        XCTAssertEqual(row.button.title, "拷贝")
        row.button.performClick(nil)
        XCTAssertEqual(copied, [Self.command])
        XCTAssertEqual(row.button.title, "已拷贝")
    }

    /// 路径断成两截，照着敲容易敲错。点过「拷贝」也不能把它挤短。
    func testTheCommandStaysInOnePiece() throws {
        let alert = question(refusesPasswords: true).alert, row = try XCTUnwrap(alert.accessoryView as? CommandRow)
        row.copy = { _ in }
        for title in ["拷贝", "已拷贝"] {
            XCTAssertEqual(row.button.title, title)
            alert.layout()
            XCTAssertLessThan(row.text.frame.height, 20, "只占一行")
            XCTAssertGreaterThanOrEqual(row.text.frame.width, row.text.intrinsicContentSize.width)
            XCTAssertLessThanOrEqual(row.button.frame.maxX, row.bounds.maxX, "按钮没被切掉")
            row.button.performClick(nil)
        }
    }

    /// 回不了头，所以回车和 Esc 都是「取消」，要卸只能去点。
    func testDoingNothingIsTheDefaultAnswer() {
        for question in [question(), question(Sample.controller(), refusesPasswords: true)] {
            let alert = question.alert
            XCTAssertEqual(alert.buttons.map(\.title), ["取消", "卸载"])
            XCTAssertEqual(alert.buttons.map(\.hasDestructiveAction), [false, true])
            XCTAssertEqual(alert.buttons[1].keyEquivalent, "")
            for key in [KeyEquivalent.return, .escape] { XCTAssertEqual(pressing(key, in: question), ["取消"]) }
        }
    }

    // MARK: 没卸完

    func testAnUnfinishedUninstallSaysWhatIsDoneAndWhatIsLeft() {
        let notice = Confirmation.unfinished(.notErased(.logs, "目录不是空的"), canStay: false)
        XCTAssertEqual(notice.title, "没有卸完")
        XCTAssertEqual(notice.message, """
        没能删掉 ~/Library/Logs/PeaceDeskHost。自己删掉它，再点「再试一次」。

        原因：目录不是空的

        已经做完：停止接受连接、取消所有配对、收回登录终端的钥匙。
        还剩：删掉设置和记录、把应用放进废纸篓、关掉「登录时自动打开」。
        """)
        XCTAssertTrue(Confirmation.unfinished(.launchAgentRemains, canStay: false).message.hasSuffix("有就删掉。\n\n已经做完：停止接受连接、取消所有配对、收回登录终端的钥匙、删掉设置和记录、把应用放进废纸篓。\n还剩：关掉「登录时自动打开」。"))
    }

    /// 配对过的 Mac 还能登录这台的终端，这是最要紧的一种：去哪儿删、删哪几行，都要说。
    func testKeysThatStayAreSaidWithWhereToRemoveThem() {
        let message = Confirmation.unfinished(.keysRemain("没有权限。"), canStay: true).message
        for text in ["现在还能登录这台的终端", "原因：没有权限。", "~/.ssh/authorized_keys", "结尾是「peacedesk:」加一串字母数字", "还剩：收回登录终端的钥匙"] { XCTAssertTrue(message.contains(text), "「\(text)」：\(message)") }
    }

    /// 手一碰键盘就把怎么收尾的话关掉了的话，再没有地方看。所以回车和 Esc 都是再试一次，没成还会再说一遍。
    func testAnAccidentalKeyDoesNotLoseTheInstructions() {
        for (canStay, way) in [(true, "先不卸了"), (false, "退出")] {
            let notice = Confirmation.unfinished(.appNotTrashed("没有权限"), canStay: canStay), alert = notice.alert
            XCTAssertEqual(alert.buttons.map(\.title), ["再试一次", way])
            XCTAssertEqual(alert.buttons.map(\.hasDestructiveAction), [false, false])
            for key in [KeyEquivalent.return, .escape] { XCTAssertEqual(pressing(key, in: notice), ["再试一次"]) }
        }
    }

    // MARK: 哪一句都要守的

    /// 那台 Mac 前面常常没有人，框会一直开着。这时也要能重启、关机。
    func testAnOpenQuestionDoesNotKeepTheMacFromRestarting() {
        let others = [Confirmation.closingTheDoor(action: "退出"), .removing(Sample.laptop), .clearingConnectionHistory, .rehearsing]
        for question in others + [question(), question(refusesPasswords: true), .unfinished(.terminalsRemain, canStay: true)] { XCTAssertFalse(question.alert.window.preventsApplicationTerminationWhenModal, question.title) }
    }

    func testOnlyPlainWordsAreUsed() {
        let texts = Self.failures.flatMap { [Confirmation.unfinished($1, canStay: true), .unfinished($1, canStay: false)] } + Sample.systems.map { question(Sample.controller(), on: $0, refusesPasswords: true, endsTerminals: true) }
        for text in texts.flatMap({ [$0.title, $0.message, $0.action, $0.refusal] }) {
            XCTAssertNil(Sample.ourOwnWords(text).range(of: Sample.unwantedWords, options: .regularExpression), text)
        }
    }

    /// 最小的屏也要一眼看完，按钮不能被挤到外面。
    func testTheLongestOneFitsOnASmallScreen() {
        for version in Sample.systems {
            let alert = question(Sample.controller(Sample.long), on: version, refusesPasswords: true, endsTerminals: true).alert
            alert.layout()
            XCTAssertLessThan(alert.window.frame.height, 640)
        }
    }

    // MARK: 工具

    /// 只在框里找对应的按钮，不向系统投递按键。返回被按下的。
    private func pressing(_ key: KeyEquivalent, in question: Confirmation) -> [String] {
        @MainActor final class Presses: NSObject {
            var titles: [String] = []
            @objc func press(_ button: NSButton) { titles.append(button.title) }
        }
        let alert = question.alert, presses = Presses()
        alert.layout()
        for button in alert.buttons { (button.target, button.action) = (presses, #selector(Presses.press)) }
        OffscreenPage(existing: alert.window).type(key)
        return presses.titles
    }

    func testScreenshots() throws {
        guard let path = ProcessInfo.processInfo.environment["PEACEDESK_SHOTS"] else { throw XCTSkip("没有设 PEACEDESK_SHOTS") }
        let folder = URL(filePath: path)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let questions = [("ask", question()), ("ask-controlled", question(Sample.controller())), ("ask-command", question(refusesPasswords: true)), ("ask-terminals", question(endsTerminals: true)),
                         ("ask-everything", question(Sample.controller(Sample.long), on: Sample.macOS(27, 3), refusesPasswords: true, endsTerminals: true))]
        let notices = Self.failures.map { ("unfinished-\($0)", Confirmation.unfinished($1, canStay: UninstallStep.allCases.firstIndex(of: $1.step)! < 3)) }
        for (name, question) in questions + notices {
            for (tone, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                let alert = question.alert
                alert.window.appearance = NSAppearance(named: appearance)
                alert.layout()
                // 转成 sRGB：不然图里带着这台 Mac 显示器的描述文件，连序列号都在里面。
                let image = OffscreenPage(existing: alert.window).image().converting(to: .sRGB, renderingIntent: .default)
                try XCTUnwrap(image?.representation(using: .png, properties: [:])).write(to: folder.appending(path: "\(name)-\(tone).png"))
            }
        }
    }
}

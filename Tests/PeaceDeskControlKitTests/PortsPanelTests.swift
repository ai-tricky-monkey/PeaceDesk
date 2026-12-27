import AppKit
import PeaceDeskCore
import PeaceDeskLink
import SwiftUI
import XCTest
@testable import PeaceDeskControlKit

/// 「端口映射」面板：说得对不对，按下去做什么。
@MainActor final class PortsPanelTests: XCTestCase {
    private let did = Recorder<PortsAction>()
    private let web = PortMapping(port: 3_000, localPort: 3_000), printer = PortMapping(address: "192.0.2.30", port: 80, localPort: 8_080)
    private let authorized = TerminalAccess(userName: "me", hostKeys: [], isRemoteLoginOn: true, isKeyAuthorized: true, isForwardingAuthorized: true)

    override func setUp() async throws { Offscreen.prepare() }

    private func makeModel(_ mappings: [PortMapping] = [], link: TerminalConnection.Status? = nil, answers: [PortMapping.ID: PortAnswer] = [:]) -> PortsModel {
        let model = PortsModel(hostName: "书房的 Mac mini") { [did] in did.record($0) }
        (model.mappings, model.access, model.link, model.answers) = (mappings, authorized, link, answers)
        return model
    }

    private func show(_ model: PortsModel, patience: Duration = .seconds(5)) -> Offscreen { Offscreen(PortsPanel(model: model, patience: patience), width: 460, height: 420) }

    // MARK: 加一条

    func testAnEmptyPanelSaysWhatItIsFor() {
        let screen = show(makeModel())
        XCTAssertTrue(screen.says("那台 Mac 上跑着的网页和服务，加进来以后，在这台用 localhost 就能打开。"))
        XCTAssertFalse(screen.buttonNames.contains("打开"))
        XCTAssertEqual(screen.buttons.first { $0.label == "加上" }?.isEnabled, false, "还没填")
    }

    func testAddingTakesOneNumber() throws {
        let model = makeModel([printer]), screen = show(model)
        try screen.type("3000", into: "端口")
        XCTAssertEqual(did.take(), [])
        screen.press("加上")
        guard case .save(let mappings) = did.take().first else { return XCTFail("没存") }
        XCTAssertEqual(mappings.first, printer, "原来的不动")
        XCTAssertEqual(mappings.last.map { [$0.address ?? "它自己", "\($0.port)", "\($0.localPort)", "\($0.isOn)"] }, ["它自己", "3000", "3000", "true"])
        // 加完清空，接着填下一条。
        XCTAssertEqual(screen.buttons.first { $0.label == "加上" }?.isEnabled, false)
    }

    /// 打字的时候不挑错，点了「加上」才说，一改就不说了。
    func testMistakesAreSaidOnlyWhenAdding() throws {
        let screen = show(makeModel([web]))
        try screen.type("3000", into: "端口")
        XCTAssertFalse(screen.says("已经加过"))
        screen.press("加上")
        XCTAssertTrue(screen.says("这个端口已经加过了"))
        XCTAssertEqual(did.take(), [])
        try screen.type("1", into: "端口")
        XCTAssertFalse(screen.says("已经加过"))
    }

    // MARK: 状态

    func testEachStateSaysOnlyWhatIsKnown() {
        func says(_ link: TerminalConnection.Status?, _ answer: PortAnswer? = nil, of mapping: PortMapping? = nil) -> String? {
            let mapping = mapping ?? web, status = makeModel([mapping], link: link, answers: answer.map { [mapping.id: $0] } ?? [:]).status(of: mapping)
            return status.map { "\($0.dot) \($0.text)" }
        }
        XCTAssertEqual(says(.connecting), "unknown 正在连")
        XCTAssertEqual(says(.connected), "unknown 正在看通不通", "ssh 连上了，不等于那边有服务")
        XCTAssertEqual(says(.connected, .listening), "good 通了")
        XCTAssertEqual(says(.connected, .nobodyListening), "attention 那台 Mac 的 3000 端口没有东西在听")
        XCTAssertEqual(says(.connected, .nobodyListening, of: printer), "attention 192.0.2.30 的 80 端口没有东西在听")
        XCTAssertEqual(says(.connected, .silent, of: printer), "attention 192.0.2.30 没有回音")
        XCTAssertEqual(says(.connected, .unknownAddress, of: PortMapping(address: "nas.local", port: 80, localPort: 8_080)), "attention 那台 Mac 找不到 nas.local")
        XCTAssertEqual(says(.connected, .forbidden), "attention 那台 Mac 不让用这个端口")
        XCTAssertEqual(says(.connected, .failed), "attention 没接通")
        // 断线以后，以前的结果不算数。
        for link in [.waiting(reason: "那台 Mac 没有回音", seconds: 2), .stopped(reason: "登录被拒绝")] as [TerminalConnection.Status] { XCTAssertEqual(says(link, .listening), "unknown 没连上") }
        XCTAssertNil(says(.connected, .listening, of: PortMapping(port: 3_000, localPort: 3_000, isOn: false)), "关着的不说话")
    }

    func testOnlyPortsThatMayWorkCanBeOpened() {
        for (link, answer, canOpen): (TerminalConnection.Status?, PortAnswer?, Bool) in [
            (nil, nil, false), (.connecting, nil, false), (.waiting(reason: "", seconds: 1), nil, false), (.stopped(reason: ""), nil, false),
            (.connected, nil, true), (.connected, .listening, true), (.connected, .silent, true),
            (.connected, .nobodyListening, false), (.connected, .unknownAddress, false), (.connected, .forbidden, false), (.connected, .failed, false)
        ] { XCTAssertEqual(makeModel([web], link: link, answers: answer.map { [web.id: $0] } ?? [:]).canOpen(web), canOpen, "\(String(describing: link)) \(String(describing: answer))") }
        var off = web
        off.isOn = false
        XCTAssertFalse(makeModel([off], link: .connected, answers: [web.id: .listening]).canOpen(off))
    }

    /// 本机的端口可能换过，打开的要是真正在用的那个。
    func testOpeningUsesThePortInUse() throws {
        let model = makeModel([web], link: .connected, answers: [web.id: .listening])
        model.localPorts = [web.id: 3_001]
        let screen = show(model)
        XCTAssertTrue(screen.says("3000 → localhost:3001"))
        XCTAssertTrue(screen.says("这台 Mac 的 3000 端口有别的应用在用，换成了 3001"))
        screen.press("打开")
        XCTAssertEqual(did.take(), [.open(try XCTUnwrap(URL(string: "http://localhost:3001")))])
        for port in [443, 8_443] as [UInt16] { XCTAssertEqual(model.url(of: PortMapping(port: port, localPort: 8_443))?.absoluteString, "https://localhost:8443") }
    }

    func testTurningOffAndDeleting() throws {
        let screen = show(makeModel([web, printer], link: .connected))
        XCTAssertTrue(screen.says("192.0.2.30 的 80 → localhost:8080"))
        let toggle = try XCTUnwrap(screen.elements.first { $0.label == "映射 3000 → localhost:3000" })
        _ = toggle.press()
        screen.settle()
        var off = web
        off.isOn = false
        XCTAssertEqual(did.take(), [.save([off, printer])])
        screen.press("删除 192.0.2.30 的 80 → localhost:8080")
        XCTAssertEqual(did.take(), [.save([web])])
    }

    // MARK: 提示

    func testEachMissingStepOffersItsOwnButton() {
        let model = makeModel([web]), screen = show(model)
        for (isHostConnected, access, text, button, action): (Bool, TerminalAccess?, String, String?, PortsAction?) in [
            (false, nil, "先连接一次「书房的 Mac mini」", "连接", .connect),
            (true, TerminalAccess(userName: "me", hostKeys: [], isRemoteLoginOn: false, isKeyAuthorized: false, isForwardingAuthorized: false), "「系统设置 → 通用 → 共享」", nil, nil),
            (true, TerminalAccess(userName: "me", hostKeys: [], isRemoteLoginOn: true, isKeyAuthorized: false, isForwardingAuthorized: false), "授权以后", "授权", .authorize),
            (true, TerminalAccess(userName: "me", hostKeys: [], isRemoteLoginOn: true, isKeyAuthorized: true, isForwardingAuthorized: false), "以前的授权只能开终端", "授权", .authorize)
        ] {
            (model.isHostConnected, model.access) = (isHostConnected, access)
            screen.settle()
            XCTAssertTrue(screen.says(text), "\(text)：\(screen.texts)")
            XCTAssertEqual(screen.buttonNames.filter { ["连接", "授权", "现在就试", "再试"].contains($0) }, button.map { [$0] } ?? [])
            if let button, let action, model.access?.isKeyAuthorized != true {
                screen.press(button)
                XCTAssertEqual(did.take(), [action])
            }
        }
        // 都关着的时候，差哪一步都不用说。
        model.mappings[0].isOn = false
        XCTAssertNil(model.notice)
    }

    func testLostConnectionsSayWhyAndOfferToTryNow() {
        let model = makeModel([web], link: .waiting(reason: "那台 Mac 没有回音", seconds: 8)), screen = show(model)
        XCTAssertTrue(screen.says("那台 Mac 没有回音。8 秒后再试。"))
        screen.press("现在就试")
        model.link = .stopped(reason: "没有确认是你本人")
        screen.settle()
        XCTAssertTrue(screen.says("没有确认是你本人。"))
        screen.press("再试")
        XCTAssertEqual(did.take(), [.retry, .retry])
        model.link = .connected
        screen.settle()
        XCTAssertNil(model.notice, "好了就不说话")
    }

    /// 授权是那台 Mac 来做的。它一直没有回话，就要说没成，不能让按钮一直灰着。
    func testAuthorizingThatNeverFinishesSaysSo() {
        let model = makeModel([web])
        (model.isHostConnected, model.access) = (true, TerminalAccess(userName: "me", hostKeys: [], isRemoteLoginOn: true, isKeyAuthorized: false, isForwardingAuthorized: false))
        let screen = show(model, patience: .milliseconds(100))
        screen.press("授权")
        XCTAssertEqual(screen.buttons.first { $0.label == "授权" }?.isEnabled, false)
        XCTAssertTrue(screen.wait { screen.says("没授权成") })
        screen.press("授权")
        XCTAssertFalse(screen.says("没授权成"))
        XCTAssertEqual(did.take(), [.authorize, .authorize])
    }
}

private extension Offscreen {
    /// 像人一样打字：先把光标放进去，再一个个输进去。
    func type(_ text: String, into label: String) throws {
        func look(in view: NSView) -> NSTextField? {
            if let field = view as? NSTextField, field.isEditable, field.accessibilityLabel() == label || field.placeholderString?.contains(label) == true { return field }
            return view.subviews.lazy.compactMap(look).first
        }
        let field = try XCTUnwrap(window.contentView.flatMap(look), "没有「\(label)」")
        window.makeFirstResponder(field)
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.insertText(text, replacementRange: editor.selectedRange())
        settle()
    }
}

/// 每个状态存一张图，给人看。平时跳过，要看时设 `PEACEDESK_SHOTS=<文件夹>` 再跑。
@MainActor final class PortsPanelScreenshotTests: XCTestCase {
    private let web = PortMapping(port: 3_000, localPort: 3_000), api = PortMapping(port: 8_000, localPort: 8_000), database = PortMapping(port: 5_432, localPort: 5_432, isOn: false)
    private let nas = PortMapping(address: "nas.local", port: 443, localPort: 8_443)
    private let long = PortMapping(address: "a-very-long-name-that-does-not-fit.example.net", port: 8_080, localPort: 8_080)
    private let authorized = TerminalAccess(userName: "me", hostKeys: [], isRemoteLoginOn: true, isKeyAuthorized: true, isForwardingAuthorized: true)

    override func setUp() async throws {
        try XCTSkipIf(Offscreen.shotsFolder == nil, "没设 PEACEDESK_SHOTS")
        Offscreen.prepare()
    }

    private func save(_ name: String, _ mappings: [PortMapping], dark: Bool = false, size: NSSize? = nil, hostName: String = "书房的 Mac mini", prepare: (PortsModel) -> Void = { _ in }) {
        let model = PortsModel(hostName: hostName)
        (model.mappings, model.access, model.link) = (mappings, authorized, .connected)
        prepare(model)
        let controller = PortsWindowController(model: model)
        if let size { controller.window!.setContentSize(size) }
        Offscreen(controller.window!, dark: dark).save(name)
    }

    func testPanel() {
        save("ports-empty", [])
        save("ports-empty-dark", [], dark: true)
        for (name, dark) in [("ports-list", false), ("ports-list-dark", true)] {
            save(name, [web, api, nas, database], dark: dark) { [web, api, nas] in
                $0.answers = [web.id: .listening, api.id: .nobodyListening, nas.id: .silent]
                $0.localPorts = [web.id: 3_001, api.id: 8_000, nas.id: 8_443]
            }
        }
        save("ports-connecting", [web, api, database]) { $0.link = .connecting }
        save("ports-waiting", [web, api]) { $0.link = .waiting(reason: "那台 Mac 没有回音", seconds: 8) }
        save("ports-stopped-dark", [web], dark: true) { $0.link = .stopped(reason: "没有确认是你本人") }
        save("ports-narrow", [web, long, nas], size: NSSize(width: 400, height: 260)) { [web, long] in
            $0.answers = [web.id: .listening, long.id: .nobodyListening]
            $0.localPorts = [long.id: 8_081]
        }
    }

    func testMissingSteps() {
        func access(isRemoteLoginOn: Bool = true, isKeyAuthorized: Bool = false) -> TerminalAccess {
            TerminalAccess(userName: "me", hostKeys: [], isRemoteLoginOn: isRemoteLoginOn, isKeyAuthorized: isKeyAuthorized, isForwardingAuthorized: false)
        }
        save("ports-connect-first", [web]) { ($0.link, $0.access) = (nil, nil) }
        save("ports-remote-login-off", [web]) { ($0.link, $0.isHostConnected, $0.access) = (nil, true, access(isRemoteLoginOn: false)) }
        save("ports-authorize-dark", [web], dark: true) { ($0.link, $0.isHostConnected, $0.access) = (nil, true, access()) }
        save("ports-authorize-again-long-name", [web], size: NSSize(width: 400, height: 260), hostName: "工作室里那台名字特别特别长长到一行放不下的 Mac Studio（二楼靠窗）") {
            ($0.link, $0.isHostConnected, $0.access) = (nil, true, access(isKeyAuthorized: true))
        }
    }
}

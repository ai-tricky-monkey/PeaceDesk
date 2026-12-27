import AppKit
import XCTest
@testable import PeaceDeskControlKit
@testable import PeaceDeskCore

/// 「设置…」：几个开关各管各的，画出来的和记着的一样。
@MainActor final class SettingsTests: XCTestCase {
    private let did = Recorder<ControllerAction>()
    private lazy var model = ControllerModel { [did] in did.record($0) }
    private var controllers: [SettingsWindowController] = []

    override func setUp() async throws {
        Offscreen.prepare()
        addTeardownBlock { @MainActor [rules = RemoteTips.rules] in RemoteTips.rules = rules }
    }
    override func tearDown() async throws { controllers = [] }

    private func show(dark: Bool = false) throws -> Offscreen {
        let controller = SettingsWindowController(model: model)
        controllers.append(controller)
        return Offscreen(try XCTUnwrap(controller.window), dark: dark)
    }

    /// 从上到下。
    private func switches(_ screen: Offscreen) -> [NSSwitch] {
        func look(in view: NSView) -> [NSSwitch] { (view as? NSSwitch).map { [$0] } ?? view.subviews.flatMap(look) }
        return (screen.window.contentView.map(look) ?? []).sorted { $0.convert($0.bounds, to: nil).midY > $1.convert($1.bounds, to: nil).midY }
    }

    private func states(_ screen: Offscreen) -> [NSControl.StateValue] { switches(screen).map(\.state) }

    func testEachSwitchDoesItsOwnThing() throws {
        let standIn = StandInUpdates()
        model.updates = try standIn.makeWatch(in: .controller)
        let screen = try show()
        XCTAssertEqual(states(screen), [.on, .on, .on, .on, .off], "检查更新要人自己打开")

        let withoutBells = NotificationChoices(whenTerminalRings: false)
        for (index, action) in [ControllerAction.setCapturesSystemShortcuts(false), .setNotifies(withoutBells), .setNotifies(.init(whenTerminalStops: false)),
                                .setNotifies(.init(whenFilesFinish: false))].enumerated() {
            _ = switches(screen)[index].accessibilityPerformPress()
            screen.settle()
            XCTAssertEqual(did.take(), [action])
        }
        _ = switches(screen)[4].accessibilityPerformPress()
        screen.settle()
        XCTAssertEqual(standIn.memory.checksDaily, true)

        (model.capturesSystemShortcuts, model.notifies) = (false, withoutBells)
        screen.settle()
        XCTAssertEqual(states(screen), [.off, .off, .on, .on, .on], "照记着的画")
        XCTAssertEqual(did.take(), [], "只是换了个样子，不能又去改一次")
    }

    private let whatItDoes = "⌘Tab、⌘空格这些，控制的时候在那边起作用。"

    /// 给没给授权，画出来的是哪一种。
    private func allow(_ isGranted: Bool, onlyChosenApps isLimited: Bool = false, on version: OperatingSystemVersion = .macOS(26, 7)) {
        RemoteTips.rules.systemVersion = version
        (model.isAccessibilityGranted, model.isAccessibilityLimitedToChosenApps) = (isGranted, isLimited)
    }

    /// 开关是蓝的，⌘Tab 却留在这台 Mac 上，是因为没给授权。不在这里说，就没有地方告诉人为什么。
    func testShortcutsThatAreNotAllowedYetSayWhatIsMissing() throws {
        for (version, name) in [(OperatingSystemVersion.macOS(26, 7), "「辅助功能」"), (.macOS(27, 1), "「设备控制和数据访问」"), (.macOS(27, 3), "「系统与 App 保护覆盖」")] {
            allow(false, on: version)
            let screen = try show()
            XCTAssertTrue(screen.says("还没生效：要先给 PeaceDesk\(name)授权。"), "\(screen.texts)")
            XCTAssertFalse(screen.says(whatItDoes))
            screen.press("去打开")
            XCTAssertEqual(did.take(), [.openAccessibilitySettings])
        }
        // 只放行几个 App 的，⌘Tab 一样送不过去，要做的事却不一样。
        allow(false, onlyChosenApps: true, on: .macOS(27, 3))
        let screen = try show()
        for part in ["还没生效", "只放行了几个 App", "移除 PeaceDesk"] { XCTAssertTrue(screen.says(part), "\(screen.texts)") }
        screen.press("去打开")
        XCTAssertEqual(did.take(), [.openAccessibilitySettings])
    }

    /// 给好了就不再提。自己关掉的，送不过去是他要的，也不提。
    func testShortcutsThatWorkOrAreOffSayNothingMore() throws {
        allow(false)
        let screen = try show()
        XCTAssertTrue(screen.says("还没生效"))
        allow(true)
        screen.settle()
        XCTAssertTrue(screen.says(whatItDoes), "\(screen.texts)")
        XCTAssertFalse(screen.buttonNames.contains("去打开"))
        allow(false)
        model.capturesSystemShortcuts = false
        screen.settle()
        XCTAssertTrue(screen.says(whatItDoes), "\(screen.texts)")
        XCTAssertFalse(screen.says("还没生效"))
        XCTAssertFalse(screen.buttonNames.contains("去打开"))
        XCTAssertEqual(did.take(), [])
    }

    /// 在这里找剪贴板、声音的人，要知道该去哪里找。
    func testTheLastLineSaysWhereTheRestIs() throws {
        model.updates = try StandInUpdates().makeWatch(in: .controller)
        let screen = try show(), line = try XCTUnwrap(screen.elements.first { ($0.label + $0.value).contains("每台 Mac 各记各的") }, "\(screen.texts)")
        XCTAssertTrue(screen.says("剪贴板、声音、断开后锁屏，每台 Mac 各记各的，\n在远程窗口右上角的「更多」里。"), "自己分成两行，不把「更多」拆开")
        for one in switches(screen) { XCTAssertLessThan(line.frame.maxY, one.convert(one.bounds, to: nil).minY, "在最下面") }
    }

    /// 没有版本号的开发版没法比，不留一个打开了也没用的开关。
    func testNoDailyCheckWithoutAVersion() throws {
        let screen = try show()
        XCTAssertEqual(switches(screen).count, 4)
        XCTAssertFalse(screen.says("检查更新"))
    }

    /// 窗口拉不动，所以每一行都要露在外面。开着的时候授权变了，说明长短不一样，窗口也要跟着变高变矮。
    func testEverythingFits() throws {
        model.updates = try StandInUpdates().makeWatch(in: .controller)
        let screen = try show()
        XCTAssertFalse(screen.window.styleMask.contains(.resizable))
        let top = screen.window.frame.maxY
        var heights: [CGFloat] = []
        for (isGranted, isLimited) in [(true, false), (false, false), (false, true), (true, false)] {
            allow(isGranted, onlyChosenApps: isLimited, on: .macOS(27, 3))
            screen.settle()
            let content = try XCTUnwrap(screen.window.contentView?.bounds)
            XCTAssertEqual(content.width, SettingsView.width)
            XCTAssertEqual(content.height, content.height.rounded(), "带着小数的话，系统会在两个大小之间来回改，最后抛异常")
            for one in switches(screen) {
                XCTAssertTrue(content.contains(one.convert(one.bounds, to: nil)), "\(one.frame) 不在 \(content) 里")
                XCTAssertEqual(one.frame.size, switches(screen).last?.frame.size, "几个开关一样大")
            }
            for one in screen.elements where !(one.label + one.value).isEmpty && one.frame.width > 0 { XCTAssertTrue(content.insetBy(dx: -1, dy: -1).contains(one.frame), "\(one.label)\(one.value) 在 \(one.frame)，不在 \(content) 里") }
            XCTAssertTrue(screen.says("只问 GitHub 最新的是哪一版。"))
            XCTAssertEqual(screen.window.frame.maxY, top, "只往下长，标题栏不跳")
            heights.append(content.height)
        }
        XCTAssertGreaterThan(heights[2], heights[0], "说明有几行，窗口就高一些")
        XCTAssertEqual(heights[3], heights[0], "给好了又收回去")
    }

    func testScreenshots() throws {
        try XCTSkipIf(Offscreen.shotsFolder == nil, "没说存到哪里")
        model.updates = try StandInUpdates().makeWatch(in: .controller)
        for dark in [false, true] {
            let tone = dark ? "-dark" : ""
            model.notifies.whenFilesFinish = !dark
            allow(true)
            try show(dark: dark).save("settings" + tone)
            allow(false)
            try show(dark: dark).save("settings-not-allowed" + tone)
            // 字最多的两种。
            allow(false, on: .macOS(27, 3))
            try show(dark: dark).save("settings-not-allowed-27.3" + tone)
            allow(false, onlyChosenApps: true, on: .macOS(27, 3))
            try show(dark: dark).save("settings-chosen-apps" + tone)
        }
    }
}

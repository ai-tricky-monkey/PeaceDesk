import AppKit
import PeaceDeskLink
import SwiftUI
import XCTest
@testable import PeaceDeskControlKit
@testable import PeaceDeskCore

/// 「检查更新」在主控端露面的几处：应用菜单、「我的 Mac」最底下那一行、那台 Mac 的卡片。
@MainActor final class ControllerUIUpdateTests: XCTestCase {
    private let study = SavedHost.sample(1, "书房的 Mac mini", lastAddress: "192.0.2.10", minutesAgo: 90)
    private let livingRoom = SavedHost.sample(2, "客厅的 MacBook Air", minutesAgo: 900)
    private let bedroom = NearbyHost(id: .sample(9), name: "卧室的 iMac")
    private var controllers: [ControllerWindowController] = []

    override func setUp() async throws { Offscreen.prepare() }
    override func tearDown() async throws { controllers = [] }

    private func makeModel(_ standIn: StandInUpdates?, hosts: [SavedHost], nearby: [NearbyHost] = []) throws -> ControllerModel {
        let model = ControllerModel()
        (model.hosts, model.nearby, model.updates) = (hosts, nearby, try standIn?.makeWatch(in: .controller))
        return model
    }

    private func show(_ model: ControllerModel, dark: Bool = false) throws -> Offscreen {
        let controller = ControllerWindowController(model: model, privateNetworkAddresses: { ["100.64.0.2"] })
        controllers.append(controller)
        return Offscreen(try XCTUnwrap(controller.window), dark: dark)
    }

    /// 除了最底下那一行，别的东西各在哪里。从窗口顶边往下量。
    private func layout(_ screen: Offscreen) -> [String: NSRect] {
        let height = screen.window.frame.height
        return Dictionary(screen.elements.filter { !$0.label.isEmpty || !$0.value.isEmpty }.map { ("\($0.role) \($0.label) \($0.value)", $0.frame.offsetBy(dx: 0, dy: -height)) }) { first, _ in first }
    }

    /// 转着运行循环等，排在主线程上的任务才轮得到。
    private func wait(_ what: String, line: UInt = #line, until condition: () -> Bool) {
        let end = Date.now.addingTimeInterval(10)
        while !condition() {
            guard Date.now < end else { return XCTFail(what, line: line) }
            RunLoop.main.run(mode: .default, before: .now.addingTimeInterval(0.01))
        }
    }

    // MARK: 应用菜单

    func testTheApplicationMenu() throws {
        let standIn = StandInUpdates(), model = try makeModel(standIn, hosts: [])
        let menu = try XCTUnwrap(ControllerMenu.make(model: model) {}.items.first?.submenu)
        XCTAssertEqual(menu.items.prefix(4).map(\.title), ["关于 PeaceDesk", "检查更新…", "", "设置…"])
        menu.update()
        XCTAssertTrue(menu.items[1].isEnabled)

        standIn.isSilent = true
        menu.performActionForItem(at: 1)
        wait("在问") { standIn.timesAsked == 1 }
        menu.update()
        XCTAssertFalse(menu.items[1].isEnabled, "正在查的时候点不了")
        standIn.isSilent = false
        wait("说了") { standIn.shown.map(\.title) == ["有新版 0.9.1"] }
        XCTAssertFalse(standIn.shown[0].makeAlert().showsSuppressionButton, "要不要每天查，只在「我的 Mac」底下问一次")
        XCTAssertTrue(standIn.shown[0].detail.contains("最好有人在它前面"), "换到一半连不上的话，要有人在那边点")
        menu.update()
        XCTAssertTrue(menu.items[1].isEnabled)
        XCTAssertEqual(menu.items[1].title, "有新版 0.9.1…", "知道有新版以后，菜单里直接写着")
    }

    /// 没有版本号的开发版没法比，不留一个点了没用的菜单项。
    func testNothingIsShownWithoutAVersion() throws {
        let model = try makeModel(nil, hosts: [study])
        let menu = try XCTUnwrap(ControllerMenu.make(model: model) {}.items.first?.submenu)
        XCTAssertEqual(menu.items.prefix(3).map(\.title), ["关于 PeaceDesk", "", "设置…"])
        XCTAssertFalse(try show(model).says("新版"))
    }

    // MARK: 「我的 Mac」最底下那一行

    func testTheNewVersionIsMentionedAtTheBottom() throws {
        let standIn = StandInUpdates()
        standIn.memory.latest = .sample("0.9.1")
        let screen = try show(makeModel(standIn, hosts: [study]))
        XCTAssertTrue(screen.says("有新版 0.9.1"))
        XCTAssertFalse(screen.says("要每天看一次"), "一次只说一件")
        screen.press("去下载")
        XCTAssertEqual(standIn.opened, [PublishedRelease.sample("0.9.1").page])
        XCTAssertEqual(standIn.shown, [])
        XCTAssertEqual(standIn.timesAsked, 0)
    }

    func testAsksOnceWhetherToCheckDaily() throws {
        for (answer, checksDaily) in [("要", true), ("不用", false)] {
            let standIn = StandInUpdates()
            standIn.latest = .failure(.offline)
            let screen = try show(makeModel(standIn, hosts: [study]))
            XCTAssertTrue(screen.says("要每天看一次有没有新版吗？"))
            XCTAssertTrue(screen.says("只问 GitHub 最新是哪一版，不说你是谁。"))
            screen.press(answer)
            XCTAssertEqual(standIn.memory.checksDaily, checksDaily)
            XCTAssertFalse(screen.says("要每天看一次"))
            XCTAssertFalse(screen.buttonNames.contains { ["要", "不用"].contains($0) })
            if checksDaily { wait("马上问一次") { standIn.timesAsked == 1 } }
            screen.settle()
            XCTAssertEqual(standIn.timesAsked, checksDaily ? 1 : 0, "答应了才去问")
            XCTAssertFalse(try show(makeModel(standIn, hosts: [study])).says("要每天看一次"), "答过就不再问")
        }
    }

    /// 头一次打开、一台都没配对过、正在配对、答应过了，都不问。
    func testWhenItStaysSilent() throws {
        let firstTime = StandInUpdates()
        firstTime.memory.hasOpened = false
        XCTAssertFalse(try show(makeModel(firstTime, hosts: [study])).says("要每天看一次"))

        let standIn = StandInUpdates()
        XCTAssertFalse(try show(makeModel(standIn, hosts: [])).says("要每天看一次"), "一台都没配对过")
        XCTAssertFalse(try show(makeModel(standIn, hosts: [], nearby: [bedroom])).says("要每天看一次"))
        let pairing = try makeModel(standIn, hosts: [study])
        pairing.pairing = .comparing(code: "123456", hostName: "卧室的 iMac")
        XCTAssertFalse(try show(pairing).says("要每天看一次"), "正在配对")
        standIn.memory.latest = .sample("0.9.1")
        let known = try makeModel(standIn, hosts: [study])
        known.pairing = pairing.pairing
        XCTAssertFalse(try show(known).says("有新版"), "正在配对")
        (standIn.memory.latest, standIn.memory.checksDaily, standIn.memory.answeredAt) = (.sample("0.9"), true, standIn.now)
        XCTAssertFalse(try show(makeModel(standIn, hosts: [study])).says("新版"), "已经是最新的就不说话")
    }

    /// 这一行出来的时候，别的都不能动，也不能盖住谁。
    func testNothingMovesWhenItAppears() throws {
        let pages: [(String, [SavedHost], [NearbyHost])] = [
            ("只有一台", [study], []), ("一台都没有", [], []), ("附近有一台没配对的", [], [bedroom]), ("一台，附近还有一台", [study], [bedroom]), ("两台", [study, livingRoom], []), ("两台，附近还有一台", [study, livingRoom], [bedroom])
        ]
        for (name, hosts, nearby) in pages {
            for isDenied in [false, true] {
                let standIn = StandInUpdates()
                standIn.memory.checksDaily = false
                let model = try makeModel(standIn, hosts: hosts, nearby: nearby)
                model.isLocalNetworkDenied = isDenied
                let screen = try show(model), before = layout(screen), size = screen.window.frame.size
                for note in ["有新版 0.9.1", "要每天看一次有没有新版吗？"] {
                    if note.hasPrefix("要"), hosts.isEmpty { continue }
                    (standIn.memory.latest, standIn.memory.checksDaily) = note.hasPrefix("有") ? (.sample("0.9.1"), false) : (nil, nil)
                    model.updates = try standIn.makeWatch(in: .controller)
                    screen.settle()
                    let line = try XCTUnwrap(screen.elements.first { $0.value == note || $0.label == note }, "\(name)：\(screen.texts)").frame
                    for (element, frame) in before {
                        let now = try XCTUnwrap(layout(screen)[element], "\(name)：没有「\(element)」了")
                        XCTAssertEqual(now.minX, frame.minX, accuracy: 0.6, "\(name)：\(element)")
                        XCTAssertEqual(now.maxY, frame.maxY, accuracy: 0.6, "\(name)：\(element)")
                    }
                    for button in screen.buttons where !["去下载", "要", "不用"].contains(button.label) {
                        XCTAssertGreaterThan(button.frame.minY, line.maxY + 4, "\(name)：碰到了「\(button.label)」")
                    }
                    XCTAssertGreaterThan(line.minY, 8, name)
                    let alone = nearby.isEmpty && hosts.count < 2 || hosts.isEmpty
                    XCTAssertEqual(screen.window.frame.width, size.width, name)
                    if alone { XCTAssertEqual(screen.window.frame.height, size.height, "\(name)：下面本来就空着，窗口不用变") }
                    model.updates = nil
                    screen.settle()
                    XCTAssertEqual(screen.window.frame.size, size, "\(name)：收回去以后和原来一样")
                }
            }
        }
    }

    /// 顶上有一条提醒，那台又落后：只有一台的那一页最挤的时候。
    func testStaysClearOfTheCardAtItsTallest() throws {
        var behind = study
        behind.hostVersion = "0.8"
        for checksDaily in [nil, true] as [Bool?] {
            // 这台装的就是 0.9，所以底下问的是要不要每天查；`true` 的那次装的是旧的，底下说的是有新版。
            let standIn = StandInUpdates(current: checksDaily == nil ? "0.9" : "0.8")
            (standIn.memory.latest, standIn.memory.checksDaily, standIn.memory.answeredAt) = (.sample("0.9"), checksDaily, standIn.now)
            let model = try makeModel(standIn, hosts: [behind])
            model.isLocalNetworkDenied = true
            let screen = try show(model), line = checksDaily == nil ? "要每天看一次有没有新版吗？" : "有新版 0.9"
            XCTAssertTrue(screen.says("那台上的 PeaceDeskHost 有新版"))
            XCTAssertEqual(screen.window.frame.size, NSSize(width: 420, height: 420))
            let note = try XCTUnwrap(screen.elements.first { $0.value == line || $0.label == line }, "\(screen.texts)"), connect = try XCTUnwrap(screen.buttons.first { $0.label == "连接" })
            XCTAssertGreaterThan(connect.frame.minY, note.frame.maxY + 8)
        }
    }

    /// 一台都没有的那页字最多，刚点的网址又没连上：顶上再多一条的时候。
    func testStaysClearOfTheEmptyPageAtItsTallest() throws {
        let standIn = StandInUpdates()
        standIn.memory.latest = .sample("0.9.1")
        let screen = try show(makeModel(standIn, hosts: []))
        for problem in ["配对过的 Mac 里没有叫「客厅」的。", "配对过的 Mac 里没有叫「工作室里那台名字特别特别长长到一行放不下的 Mac Studio（二楼靠窗）」的。"] {
            controllers.last?.state.linkProblem = problem
            screen.settle()
            let note = try XCTUnwrap(screen.elements.first { $0.value == "有新版 0.9.1" || $0.label == "有新版 0.9.1" }, "\(screen.texts)"), byAddress = try XCTUnwrap(screen.buttons.first { $0.label.hasPrefix("用地址") })
            XCTAssertGreaterThan(byAddress.frame.minY, note.frame.maxY + 8)
            XCTAssertGreaterThan(note.frame.minY, 8)
        }
    }

    /// 几十台把窗口撑到头的时候，这一行也要看得见。
    func testStaysVisibleBelowALongList() throws {
        let standIn = StandInUpdates()
        standIn.memory.latest = .sample("0.9.1")
        let screen = try show(makeModel(standIn, hosts: (1...40).map { .sample($0, "第 \($0) 台") }))
        XCTAssertLessThanOrEqual(screen.window.frame.height, 640)
        let button = try XCTUnwrap(screen.buttons.first { $0.label == "去下载" })
        XCTAssertGreaterThan(button.frame.minY, 8)
        XCTAssertLessThan(button.frame.maxY, 60)
    }

    // MARK: 那台 Mac

    func testSaysWhenTheOtherMacIsBehind() throws {
        let sentence = "那台上的 PeaceDeskHost 有新版", standIn = StandInUpdates(current: "0.9.1")
        standIn.memory.checksDaily = true
        standIn.memory.answeredAt = standIn.now
        var behind = study, upToDate = livingRoom
        (behind.hostVersion, upToDate.hostVersion) = ("0.9", "0.9.1")
        XCTAssertFalse(try show(makeModel(standIn, hosts: [behind])).says(sentence), "还不知道最新的是哪一版")
        standIn.memory.latest = .sample("0.9.1")
        let screen = try show(makeModel(standIn, hosts: [behind, upToDate]))
        XCTAssertEqual(screen.texts.filter { $0 == sentence }.count, 1)
        XCTAssertFalse(screen.says("有新版 0.9.1"), "这台 Mac 已经是新的")
        XCTAssertFalse(try show(makeModel(standIn, hosts: [upToDate])).says(sentence))
        XCTAssertFalse(try show(makeModel(standIn, hosts: [study])).says(sentence), "那台没报过版本")
        XCTAssertEqual(standIn.timesAsked, 0, "不为它单独去问")
    }

    /// 从这边更新不了那台，要有人在它前面。点开才说怎么做，还要提醒出门在外的人留条后路。
    func testTellsHowToUpdateTheOtherMac() throws {
        let standIn = StandInUpdates(current: "0.9.1"), did = Recorder<ControllerAction>()
        (standIn.memory.latest, standIn.memory.checksDaily, standIn.memory.answeredAt) = (.sample("0.9.1"), true, standIn.now)
        var behind = study
        behind.hostVersion = "0.9"
        let state = DevicesWindowState(model: try makeModel(standIn, hosts: [behind]))
        Offscreen(SavedMac(host: behind, style: .card, isUsual: true, state: state), width: 420).press("怎么更新…")
        XCTAssertEqual(state.sheet, .howToUpdate)

        var closed = 0
        let sheet = Offscreen(HowToUpdateSheet(copyAddress: { did.record(.copyAddress(.guide)) }, close: { closed += 1 }), width: 400)
        for text in ["更新那台 Mac 上的 PeaceDeskHost", "点「移到「应用程序」并重新打开」", "会断开十几秒，然后自己接回来", "先确认它的「屏幕共享」连得进去"] { XCTAssertTrue(sheet.says(text), "\(text)：\(sheet.texts)") }
        sheet.press("拷贝下载页网址")
        XCTAssertEqual(did.take(), [.copyAddress(.guide)])
        XCTAssertTrue(sheet.buttonNames.contains("已拷贝"))
        XCTAssertEqual(closed, 0, "拷完还要照着做")
        _ = sheet.window.performKeyEquivalent(with: .pressing("\r", code: 36, in: sheet.window))
        XCTAssertEqual(closed, 1)
    }

    // MARK: 截图

    func testScreenshots() throws {
        try XCTSkipIf(Offscreen.shotsFolder == nil, "没说存到哪里")
        for dark in [false, true] {
            let tone = dark ? "dark" : "light"
            func save(_ name: String, _ standIn: StandInUpdates, hosts: [SavedHost], nearby: [NearbyHost] = [], change: (ControllerModel) -> Void = { _ in }) throws {
                let model = try makeModel(standIn, hosts: hosts, nearby: nearby)
                change(model)
                try show(model, dark: dark).save("\(name)-\(tone)")
            }
            var mini = study, air = livingRoom
            (mini.macModel, mini.hostVersion, air.macModel, air.hostVersion) = ("Mac16,10", "0.9", "Mac15,12", "0.9.1")
            let asks = StandInUpdates(), knows = StandInUpdates(), isNew = StandInUpdates(current: "0.9.1")
            for standIn in [knows, isNew] { (standIn.memory.latest, standIn.memory.checksDaily, standIn.memory.answeredAt) = (.sample("0.9.1"), true, standIn.now) }
            try save("c-card-asks", asks, hosts: [study.with(model: "Mac16,10")])
            try save("c-card-newer", knows, hosts: [study.with(model: "Mac16,10")])
            try save("c-card-both-behind", knows, hosts: [mini])
            try save("c-card-other-behind", isNew, hosts: [mini])
            try save("c-card-notice", knows, hosts: [mini]) { $0.isLocalNetworkDenied = true }
            try save("c-card-neighbour", asks, hosts: [study.with(model: "Mac16,10")], nearby: [bedroom])
            try save("c-searching-newer", knows, hosts: [])
            let fullest = try show(makeModel(knows, hosts: []), dark: dark)
            controllers.last?.state.linkProblem = "配对过的 Mac 里没有叫「客厅」的。"
            fullest.save("c-searching-notice-\(tone)")
            try save("c-list-asks", asks, hosts: [study.with(model: "Mac16,10"), air])
            try save("c-list-newer", knows, hosts: [mini, air])

            for (name, status) in [("c-alert-newest", UpdateWatch.Status.upToDate), ("c-alert-newer", .newer(.sample("0.9.1", summary: "- 断线后自己连回来\n- 文件拖进来就传\n- 修好了锁屏时偶尔黑屏"))),
                                   ("c-alert-newer-plain", .newer(.sample("0.9.1", summary: ""))), ("c-alert-failed", .failed(.unreachable)), ("c-alert-failed-often", .failed(.askedTooOften))] {
                let alert = try XCTUnwrap(UpdateNotice(about: status, current: XCTUnwrap(AppVersion("0.9")), app: .controller)).makeAlert()
                alert.layout()
                Offscreen(alert.window, dark: dark).save("\(name)-\(tone)")
            }
        }
    }
}

private extension SavedHost {
    func with(model: String) -> SavedHost {
        var host = self
        host.macModel = model
        return host
    }
}

/// 时间、网络、偏好、提示框都是替身：不发请求，不弹框，不打开浏览器。
@MainActor final class StandInUpdates {
    var now = Date(timeIntervalSince1970: 1_800_000_000), memory = UpdateWatch.Memory(hasOpened: true)
    var latest: Result<PublishedRelease, UpdateProblem> = .success(.sample("0.9.1"))
    /// GitHub 一直不回答。
    var isSilent = false
    private(set) var timesAsked = 0, opened: [URL] = [], shown: [UpdateNotice] = []
    private let current: String

    init(current: String = "0.9") { self.current = current }

    /// 像刚打开应用那样。
    func makeWatch(in app: UpdateWatch.App) throws -> UpdateWatch {
        let watch = UpdateWatch(current: try XCTUnwrap(AppVersion(current)), in: app, system: .init(
            now: { self.now }, sleep: { _ in try await Task.sleep(for: .seconds(3_600)) },
            latestRelease: {
                self.timesAsked += 1
                while self.isSilent { try? await Task.sleep(for: .milliseconds(1)) }
                return self.latest
            },
            load: { self.memory }, save: { self.memory = $0 }, open: { self.opened.append($0) },
            show: { notice in
                self.shown.append(notice)
                return false
            }))
        watch.start()
        return watch
    }
}

extension PublishedRelease {
    static func sample(_ version: String, summary: String = "修好了断线后连不回来。") -> Self {
        Self(version: AppVersion(version)!, page: URL(string: "https://github.com/ai-tricky-monkey/PeaceDesk/releases/tag/v\(version)")!, summary: summary)
    }
}

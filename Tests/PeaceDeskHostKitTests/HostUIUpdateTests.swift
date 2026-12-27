import AppKit
import SwiftUI
import XCTest
@testable import PeaceDeskCore
@testable import PeaceDeskHostKit

/// 「检查更新」在被控端露面的几处：菜单、首页的开关和右下角。它常常没人在跟前，所以自己从不弹窗。
@MainActor final class HostUIUpdateTests: XCTestCase {
    private let log = ActionLog(), standIn = StandInUpdates(), state = HostWindowState()

    override class func setUp() { _ = MainActor.assumeIsolated { NSApplication.shared } }

    private func page() throws -> OffscreenPage {
        let model = log.model()
        model.updates = try standIn.makeWatch()
        return OffscreenPage(HostWindowView(model: model, state: state), size: HostWindowView.initialSize)
    }

    /// 转着运行循环等，排在主线程上的任务才轮得到。
    private func wait(_ what: String, line: UInt = #line, until condition: () -> Bool) {
        let end = Date.now.addingTimeInterval(10)
        while !condition() {
            guard Date.now < end else { return XCTFail(what, line: line) }
            RunLoop.main.run(mode: .default, before: .now.addingTimeInterval(0.01))
        }
    }

    // MARK: 菜单

    func testTheMenuCanCheck() throws {
        let model = log.model()
        model.updates = try standIn.makeWatch()
        let menu = HostMenu(model: model) { _ in }
        XCTAssertEqual(menu.menu.items.suffix(5).map(\.title), ["打开 PeaceDeskHost", "检查更新…", "卸载 PeaceDeskHost…", "", "退出 PeaceDeskHost"])
        let index = menu.menu.indexOfItem(withTitle: "检查更新…")
        XCTAssertTrue(menu.menu.items[index].isEnabled)
        standIn.isSilent = true
        menu.menu.performActionForItem(at: index)
        wait("在问") { standIn.timesAsked == 1 }
        menu.refresh()
        XCTAssertFalse(menu.menu.items[index].isEnabled, "正在查的时候点不了")
        XCTAssertEqual(menu.menu.indexOfItem(withTitle: "检查更新…"), index, "菜单开着时每一项的位置不变")
        standIn.isSilent = false
        wait("说了") { standIn.shown.map(\.title) == ["有新版 0.9.1"] }
        XCTAssertTrue(standIn.shown[0].detail.hasSuffix("两台 Mac 都要换，先换这台。"))
        XCTAssertFalse(standIn.shown[0].makeAlert().showsSuppressionButton, "每天自动查的开关在首页")
        menu.refresh()
        XCTAssertTrue(menu.menu.items[index].isEnabled)
        XCTAssertEqual(menu.menu.items[index].title, "有新版 0.9.1…", "知道有新版以后，菜单里直接写着")
        XCTAssertEqual(log.actions, [])
    }

    // MARK: 首页

    func testTheDailyCheckIsOffUntilTurnedOn() throws {
        let page = try page(), caption = "打开后每天问一次 GitHub 最新是哪一版，不说你是谁、装的是哪一版。"
        XCTAssertFalse(try page.isOn(3))
        XCTAssertTrue(page.shows("每天自动检查更新"))
        XCTAssertTrue(page.shows(caption), "打开以前就说清楚")
        XCTAssertEqual(standIn.timesAsked, 0)
        try page.toggle(3)
        XCTAssertEqual(standIn.memory.checksDaily, true)
        wait("打开就查一次") { standIn.timesAsked == 1 }
        page.settle { page.shows("有新版 0.9.1…") }
        XCTAssertTrue(try page.isOn(3))
        XCTAssertFalse(page.shows(caption))
        XCTAssertEqual(standIn.shown, [], "自己查到的不弹窗")
        try page.toggle(3)
        XCTAssertEqual(standIn.memory.checksDaily, false)
        XCTAssertEqual(log.actions, [])
    }

    /// 平时写着版本；有新版时换成能点的，点了说清楚，不再发请求。
    func testTheVersionBecomesALinkToTheNewOne() throws {
        XCTAssertTrue(try page().shows("版本 0.9.0"))
        standIn.memory.latest = .sample("0.9.1")
        let page = try page()
        XCTAssertFalse(page.shows("版本 0.9.0"))
        XCTAssertEqual(standIn.shown, [])
        try page.press("有新版 0.9.1…")
        wait("说了") { standIn.shown.map(\.title) == ["有新版 0.9.1"] }
        XCTAssertEqual(standIn.timesAsked, 0)
        XCTAssertEqual(standIn.opened, [], "点了「去下载」才打开浏览器")
    }

    func testNothingIsShownWithoutAVersion() throws {
        let model = log.model(), page = OffscreenPage(HostWindowView(model: model, state: state), size: HostWindowView.initialSize)
        XCTAssertFalse(page.shows("检查更新"))
        XCTAssertEqual(HostMenu(model: model) { _ in }.menu.indexOfItem(withTitle: "检查更新…"), -1)
    }

    /// 那台 Mac 前面常常没有人，框会一直开着。这时也要能重启、关机，覆盖安装也要能让它好好退出。
    func testAnOpenAlertDoesNotKeepTheMacFromRestarting() throws {
        for status in [UpdateWatch.Status.upToDate, .newer(.sample("0.9.1")), .failed(.unreachable)] {
            let alert = try XCTUnwrap(UpdateNotice(about: status, current: XCTUnwrap(AppVersion("0.9")), app: .host)).makeAlert()
            XCTAssertFalse(alert.window.preventsApplicationTerminationWhenModal, "\(status)")
        }
    }

    // MARK: 截图

    func testScreenshots() throws {
        guard let path = ProcessInfo.processInfo.environment["PEACEDESK_SHOTS"] else { throw XCTSkip("没有设 PEACEDESK_SHOTS") }
        func save(_ page: OffscreenPage, _ name: String) throws {
            try XCTUnwrap(page.image().representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: path).appendingPathComponent("\(name).png"))
        }
        for isDark in [false, true] {
            let tone = isDark ? "dark" : "light"
            for (name, latest, checksDaily, size) in [("h-home-off", nil, nil, HostWindowView.initialSize), ("h-home-newer", PublishedRelease.sample("0.9.1"), true, HostWindowView.initialSize),
                                                      ("h-home-newer-tall", .sample("0.9.1"), true, CGSize(width: 480, height: 700)), ("h-home-off-tall", nil, nil, CGSize(width: 480, height: 700))] as [(String, PublishedRelease?, Bool?, CGSize)] {
                (standIn.memory.latest, standIn.memory.checksDaily, standIn.memory.answeredAt) = (latest, checksDaily, standIn.now)
                let model = log.model()
                (model.version, model.updates) = ("0.9", try standIn.makeWatch())
                let window = OffscreenPage(isDark: isDark, fill: HostWindowController(model: model).fill)
                window.window.setContentSize(size)
                window.settle()
                try save(window, "\(name)-\(tone)")
            }
            for (name, status) in [("h-alert-newest", UpdateWatch.Status.upToDate), ("h-alert-newer", .newer(.sample("0.9.1", summary: "- 断线后自己连回来\n- 文件拖进来就传\n- 修好了锁屏时偶尔黑屏"))), ("h-alert-failed", .failed(.offline))] {
                let alert = try XCTUnwrap(UpdateNotice(about: status, current: XCTUnwrap(AppVersion("0.9")), app: .host)).makeAlert()
                alert.window.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
                alert.layout()
                try save(OffscreenPage(existing: alert.window), "\(name)-\(tone)")
            }
        }
    }
}

/// 时间、网络、偏好、提示框都是替身：不发请求，不弹框，不打开浏览器。
@MainActor private final class StandInUpdates {
    var now = Date(timeIntervalSince1970: 1_800_000_000), memory = UpdateWatch.Memory(hasOpened: true)
    /// GitHub 一直不回答。
    var isSilent = false
    private(set) var timesAsked = 0, opened: [URL] = [], shown: [UpdateNotice] = []

    /// 像刚打开应用那样。
    func makeWatch() throws -> UpdateWatch {
        let watch = UpdateWatch(current: try XCTUnwrap(AppVersion("0.9")), in: .host, system: .init(
            now: { self.now }, sleep: { _ in try await Task.sleep(for: .seconds(3_600)) },
            latestRelease: {
                self.timesAsked += 1
                while self.isSilent { try? await Task.sleep(for: .milliseconds(1)) }
                return .success(.sample("0.9.1"))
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

private extension PublishedRelease {
    static func sample(_ version: String, summary: String = "修好了断线后连不回来。") -> Self {
        Self(version: AppVersion(version)!, page: URL(string: "https://github.com/ai-tricky-monkey/PeaceDesk/releases/tag/v\(version)")!, summary: summary)
    }
}

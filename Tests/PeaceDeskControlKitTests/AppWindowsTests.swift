import AppKit
@testable import PeaceDeskControlKit
import PeaceDeskCore
@testable import PeaceDeskLink
import PeaceDeskTestKit
import SwiftUI
import XCTest

private let notes = AppWindow(id: 42, app: "备忘录", title: "购物清单", width: 900, height: 600), terminal = AppWindow(id: 43, app: "终端", title: "zsh", width: 1000, height: 700)

/// 「只打开一个应用」：菜单里怎么写，要多大一块屏。
@MainActor final class AppWindowChoicesTests: XCTestCase {
    private let did = Recorder<SessionAction>()
    private lazy var model = {
        let model = RemoteSessionModel(id: .sample(1), hostName: "书房的 Mac mini") { [did] in did.record($0) }
        (model.phase, model.showing, model.abilities) = (.connected, 1, [.extraScreens, .addsScreens, .movesAppWindows])
        model.displays = [.sample(1, "内建显示器", isMain: true)]
        return model
    }()

    override func setUp() async throws { Offscreen.prepare() }

    // MARK: 名字

    private func labels(_ windows: [AppWindow]) -> [String] { AppWindowChoice.all(windows).map(\.label) }

    func testTitlesAreAddedOnlyToTellWindowsApart() {
        XCTAssertEqual(labels([terminal, notes]), ["备忘录", "终端"], "按应用名排")
        let more = [AppWindow(id: 44, app: "备忘录", title: "", width: 640, height: 480), AppWindow(id: 45, app: "备忘录", title: "食谱", width: 900, height: 600)]
        XCTAssertEqual(Set(labels([terminal, notes] + more)), ["终端", "备忘录 · 640 × 480", "备忘录 · 购物清单", "备忘录 · 食谱"], "没有标题的写大小")
        XCTAssertEqual(labels([notes, terminal] + more).last, "终端", "同一个应用的排在一起")
        XCTAssertEqual(AppWindowChoice.all([notes, more[1], AppWindow(id: 41, app: "备忘录", title: "购物清单", width: 900, height: 600)]).map(\.id).firstIndex(of: 41), 0, "名字一样的照编号排，每次打开次序都不变")
        XCTAssertEqual(labels([]), [])
    }

    /// 标题是那台 Mac 上的人和网页起的。
    func testLongAndOddTitlesFitTheMenu() throws {
        let long = String(repeating: "很长的标题", count: 20), windows = [("备忘录", long), ("备忘录", "两行\n的\u{202E}标题"), (long, "")].enumerated().map { AppWindow(id: UInt32($0.offset), app: $0.element.0, title: $0.element.1, width: 900, height: 600) }
        let labels = Dictionary(uniqueKeysWithValues: AppWindowChoice.all(windows).map { ($0.id, $0.label) })
        XCTAssertEqual(labels, [0: "备忘录 · \(long.prefix(40))…", 1: "备忘录 · 两行的标题", 2: "\(long.prefix(40))…"])
    }

    // MARK: 大小

    func testTheScreenIsAsLargeAsTheWindow() {
        let local = LocalScreen(shape: .init(width: 1512, height: 944, scale: 2), room: CGSize(width: 1512, height: 880))
        func shape(_ width: Int, _ height: Int, on local: LocalScreen = local) -> VirtualDisplayShape { AppWindow(id: 1, app: "", title: "", width: width, height: height).screenShape(on: local) }
        XCTAssertEqual(shape(1200, 802), .init(width: 1200, height: 832, scale: 2), "上面多一条菜单栏")
        XCTAssertEqual([shape(1195, 795), shape(1194, 796)], [shape(1200, 800), shape(1200, 800)], "差几点的算同一种，那台 Mac 不用每次都记一块新的屏")
        XCTAssertEqual(shape(300, 200), .init(width: 800, height: 600, scale: 2), "太小了放不下菜单")
        XCTAssertEqual(shape(3000, 2000), .init(width: 1512, height: 880, scale: 2), "这台 Mac 上要放得下")
        XCTAssertEqual(shape(20_000, 20_000, on: LocalScreen(shape: .init(width: 1920, height: 1080, scale: 1), room: CGSize(width: 1919.5, height: 1000))).scale, 1)
        XCTAssertEqual(shape(900, 700, on: LocalScreen(shape: .init(width: 640, height: 400, scale: 1), room: CGSize(width: 640, height: 300))), .init(width: 800, height: 600, scale: 1))
    }

    /// 上次摆在哪还作数，大小照这一次的来。
    func testTheWindowOpensAtActualSizeWhereItWasLeft() throws {
        let size = CGSize(width: 800, height: 600), first = try standIn(), place = placeOnMainScreen(width: 700, height: 600)
        first.place(for: size, at: size, beside: [])
        XCTAssertEqual(first.window!.contentLayoutRect.size, size, "画面不放大也不缩小")
        first.window!.setFrame(place, display: false)
        rememberPlace(of: first.window!)
        first.close()
        let again = try standIn(), smaller = CGSize(width: 640, height: 480)
        again.place(for: size, at: smaller, beside: [])
        XCTAssertEqual(again.window!.contentLayoutRect.size, smaller)
        XCTAssertEqual(CGPoint(x: again.window!.frame.minX, y: again.window!.frame.maxY), CGPoint(x: place.minX, y: place.maxY), "左上角还在那里")
        XCTAssertNotEqual(again.window!.frameAutosaveName, "")
    }

    /// 同一个应用的两个窗口名字一样，后开的不能正好盖住前一个。
    func testTwoWindowsOfOneAppDoNotShareAPlace() throws {
        let size = CGSize(width: 640, height: 480), first = try standIn(), second = try standIn()
        first.place(for: size, at: size, beside: [])
        first.window!.setFrame(placeOnMainScreen(width: 640, height: 508), display: false)
        rememberPlace(of: first.window!)
        second.place(for: size, at: size, beside: [first.window!])
        XCTAssertNotEqual(second.window!.frame, first.window!.frame)
        XCTAssertEqual(second.window!.frameAutosaveName, "", "也不去改前一个记着的位置")
    }

    private func standIn() throws -> ExtraWindowController {
        let screen = ExtraScreen(display: 901, name: "备忘录", request: model.request, view: try PictureView(), system: .standIn, patience: .init(), dial: { _ in throw LinkError.closed }, realtime: { $0 }, onFailure: { _, _ in })
        return ExtraWindowController(screen: screen, model: model)
    }

    // MARK: 菜单

    private let another = "另建一块，在新窗口打开", oneApp = "只打开一个应用（试验）"

    /// 「在新窗口打开」里面。
    private func menu() throws -> NSMenu {
        let menu = NSHostingMenu(rootView: ExtraScreensMenu(model: model, window: RemoteWindowState()))
        menu.update()
        XCTAssertEqual(menu.items.map(\.title), ["在新窗口打开"], "都是开一个新窗口，放在一处")
        let submenu = try XCTUnwrap(menu.items.first?.submenu)
        submenu.update()
        return submenu
    }

    /// 「只打开一个应用」这个小标题下面的几行。
    private func rows() throws -> [NSMenuItem] { try menu().items.filter { !$0.isSeparatorItem }.drop { $0.title != oneApp }.dropFirst().map(\.self) }

    func testWindowsAreOfferedWithTheOtherNewWindows() throws {
        model.appWindows = [terminal, notes]
        let offered = try menu()
        XCTAssertEqual(offered.items.filter { !$0.isSeparatorItem }.map(\.title), [another, oneApp, "备忘录", "终端"], "名单有长有短，放在最后，上面的不会跟着挪")
        XCTAssertEqual(offered.items.filter(\.isSectionHeader).map(\.title), [oneApp])
        offered.performActionForItem(at: offered.indexOfItem(withTitle: "终端"))
        XCTAssertEqual(did.take(), [.openAppWindow(terminal)])
        model.abilities.remove(.movesAppWindows)
        XCTAssertEqual(try menu().items.filter { !$0.isSeparatorItem }.map(\.title), [another], "那台 Mac 还不会，或者没有「辅助功能」授权")
    }

    func testAnEmptyListSaysWhy() throws {
        func line() throws -> String {
            let items = try rows()
            XCTAssertEqual(items.map(\.isEnabled), [false])
            return items[0].title
        }
        XCTAssertEqual(try line(), "正在问那台 Mac…")
        model.appWindows = []
        XCTAssertEqual(try line(), "那台 Mac 上没有开着的窗口")
        model.screen = .locked
        XCTAssertEqual(try line(), "那台 Mac 锁着，解锁以后才看得到")
        model.appWindows = [notes]
        XCTAssertEqual(try rows().map(\.title), ["备忘录"], "新的来之前先显示上一次的")
    }

    /// 两个名额和「另建一块」共用，一起变灰，原因只说一次。
    func testWithNoPlaceLeftItIsGreyAndSaysWhy() throws {
        let shape = VirtualDisplayShape(width: 1512, height: 944, scale: 2)
        model.appWindows = [terminal, notes]
        model.wantedScreens = [AddedScreen(slot: 1, shape: shape), AddedScreen(slot: 2, shape: shape, window: 42, app: "备忘录")]
        XCTAssertEqual(try rows().map(\.title), ["另建的屏幕最多两块，先关掉一个窗口"])
        XCTAssertEqual(try menu().items.filter { !$0.isSeparatorItem && !$0.isSectionHeader }.map(\.isEnabled), [false, false])
        (model.wantedScreens, model.openScreens) = ([], [2, 3, 4])
        XCTAssertEqual(try rows().map(\.title), ["最多开三个新窗口，先关掉一个"])
        model.openScreens = [2, 3]
        XCTAssertEqual(try rows().map(\.title), ["备忘录", "终端"])
    }

    /// 给它加的那块屏在别处也叫应用的名字，「PeaceDesk 2」没有人认得。
    func testItsScreenIsCalledByTheAppsName() {
        model.displays.append(.sample(901, "PeaceDesk 2"))
        (model.wantedScreens, model.addedScreens) = ([AddedScreen(slot: 1, shape: .init(width: 904, height: 632, scale: 2), window: 42, app: "备忘录")], [AddedScreenState(slot: 1, display: 901)])
        let screens = NSHostingMenu(rootView: ScreenChoices(model: model, window: RemoteWindowState()))
        screens.update()
        XCTAssertEqual(screens.items.filter { !$0.isSeparatorItem }.map(\.title), ["看哪块屏幕", "内建显示器 · 3024 × 1964", "备忘录 · 3024 × 1964"])
    }
}

/// 大小定死了的窗口放在哪。
final class FixedSizePlaceTests: XCTestCase {
    private let laptop = CGRect(x: 0, y: 0, width: 1512, height: 944), monitor = CGRect(x: 1512, y: -200, width: 2560, height: 1415)

    func testTheTopLeftCornerStaysUnlessItWouldStickOut() {
        func place(_ width: CGFloat, _ height: CGFloat, from old: CGRect, in areas: [CGRect]? = nil) -> CGRect { FirstPlace.frame(of: CGSize(width: width, height: height), from: old, in: areas ?? [laptop, monitor]) }
        let old = CGRect(x: 100, y: 300, width: 400, height: 300)
        XCTAssertEqual(place(500, 400, from: old), CGRect(x: 100, y: 200, width: 500, height: 400))
        XCTAssertEqual(place(1480, 900, from: old), CGRect(x: 32, y: 0, width: 1480, height: 900), "往回挪")
        XCTAssertEqual(place(2000, 1300, from: old), CGRect(x: 1512, y: -200, width: 2000, height: 1300), "这块屏放不下，换到放得下的那块")
        XCTAssertEqual(place(3000, 2000, from: old, in: [laptop]).maxY, laptop.maxY, "哪块都放不下时标题栏露着")
        XCTAssertEqual(place(500, 400, from: CGRect(x: 9_000, y: 9_000, width: 10, height: 10)), CGRect(x: 1012, y: 544, width: 500, height: 400), "记着的位置在拔掉的屏上")
        XCTAssertEqual(place(500, 400, from: old, in: []), CGRect(x: 100, y: 200, width: 500, height: 400), "合上盖子的那一刻可能一块屏都没有")
    }
}

/// 从选中到送回去。被控端在 127.0.0.1 上，窗口怎么搬是替身，真的搬法见 `AppWindowTests`。
extension ExtraScreensTests {
    private func startWithApps(_ arrange: @Sendable @escaping (inout FakeHostMachine.State) -> Void = { _ in }) async throws -> Rig {
        try await start(displays: 1) { machine in
            machine.arrange {
                $0.appWindows = [notes, terminal]
                arrange(&$0)
            }
        }
    }

    /// 点开随便哪个菜单。
    private func openAMenu() { NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: NSMenu()) }

    /// 选一个，等到窗口开了、有画面。
    private func take(_ window: AppWindow, on rig: Rig, file: StaticString = #filePath, line: UInt = #line) async throws -> ExtraWindowController {
        let before = rig.shown.count
        rig.model.perform(.openAppWindow(window))
        await expect("「\(window.app)」搬过来了，也有画面", file: file, line: line) { rig.shown.count == before + 1 && rig.shown.last?.screen.picture == .live }
        return try XCTUnwrap(rig.shown.last, file: file, line: line)
    }

    func testAnAppIsTakenIntoItsOwnWindowAndPutBack() async throws {
        let rig = try await startWithApps()
        openAMenu()
        await expect("名单来了") { rig.model.appWindows == [notes, terminal] }
        let extra = try await take(notes, on: rig)
        XCTAssertEqual(extra.window?.title, "备忘录 — \(rig.model.hostName)")
        XCTAssertEqual(extra.window?.contentLayoutRect.size, CGSize(width: 904, height: 632), "窗口多大，这边就多大")
        XCTAssertEqual(rig.machine.now.addedScreens, [AddedScreen(slot: 1, shape: .init(width: 904, height: 632, scale: 2), window: 42, app: "备忘录")])
        XCTAssertEqual(rig.machine.now.borrowedWindows, [42])
        XCTAssertEqual(rig.model.showing, 1, "主窗口照旧")
        rig.model.perform(.openAppWindow(notes))
        XCTAssertTrue(rig.shown.count == 2 && rig.shown[1] === extra, "已经开着的带到前面来")
        XCTAssertEqual(rig.model.wantedScreens.count, 1)

        extra.close()
        await expect("送回去，屏撤掉") { rig.machine.now.returnedWindows == [42] && rig.machine.now.addedScreens.isEmpty && rig.model.displays.count == 1 }
        XCTAssertNil(rig.model.notice, "人自己关的，不用告诉他")
        XCTAssertFalse(rig.host.log.contains("备忘录") || rig.host.log.contains("购物清单"), "开着什么不写进日志")
        _ = try await take(notes, on: rig)
    }

    func testEveryMenuAsksForAFreshList() async throws {
        let rig = try await startWithApps { $0.listingWindowsTakes = .milliseconds(200) }
        XCTAssertEqual(rig.machine.now.windowListsAsked, 0)
        for _ in 0..<3 { openAMenu() }
        await expect("来了") { rig.model.appWindows == [notes, terminal] }
        XCTAssertEqual(rig.machine.now.windowListsAsked, 1, "还在列的时候不重复列")
        rig.machine.arrange { $0.appWindows = (1...100).map { AppWindow(id: $0, app: String(repeating: "长", count: 130), title: "", width: 900, height: 600) } }
        openAMenu()
        XCTAssertEqual(rig.model.appWindows, [notes, terminal], "新的来之前先显示上一次的")
        await expect("新的来了，太长的裁掉") { rig.model.appWindows?.count == AppWindow.most && rig.model.appWindows?.first?.app.count == 120 }
        rig.machine.setScreen(.locked)
        await expect("锁上了") { rig.model.screen == .locked }
        openAMenu()
        await expect("锁着的时候不给看") { rig.model.appWindows == [] }

        let asked = rig.machine.now.windowListsAsked
        rig.network.isDown = true
        await expect("正在重连") { rig.isReconnecting }
        openAMenu()
        rig.network.isDown = false
        await expect("回来了") { rig.model.phase == .connected && rig.model.hasPicture }
        XCTAssertEqual(rig.machine.now.windowListsAsked, asked, "断着的时候不问")
    }

    func testAMacThatCannotMoveWindowsIsNotAsked() async throws {
        let old = try await start(displays: 1), denied = try await startWithApps { $0.missingPermissions = [.accessibilityDenied] }
        openAMenu()
        await pause(200)
        for (rig, why) in [(old, "旧版"), (denied, "没有「辅助功能」授权")] {
            XCTAssertTrue(rig.model.offersToAddScreen, why)
            XCTAssertFalse(rig.model.offersToOpenApps, why)
            XCTAssertEqual(rig.machine.now.windowListsAsked, 0, why)
        }
    }

    func testAppsAndAddedScreensShareTwoPlaces() async throws {
        let rig = try await startWithApps(), first = try await take(notes, on: rig)
        XCTAssertNil(rig.model.reasonNotToOpenApp)
        _ = try await take(terminal, on: rig)
        XCTAssertNotNil(rig.model.reasonNotToOpenApp)
        XCTAssertFalse(rig.model.canAddScreen)
        rig.model.perform(.openAppWindow(AppWindow(id: 44, app: "日历", title: "", width: 900, height: 600)))
        XCTAssertEqual(rig.model.wantedScreens.map(\.window), [42, 43])
        first.close()
        XCTAssertNil(rig.model.reasonNotToOpenApp)
        await expect("只送回关掉的这个") { rig.machine.now.returnedWindows == [42] && rig.machine.now.addedScreens.map(\.window) == [43] }
    }

    /// 人换到哪个窗口，那台 Mac 的键盘就跟到哪块屏上。不说的话，打的字会进上一个窗口里的应用，眼前却看不见。
    func testTheKeyboardFollowsTheWindowInFront() async throws {
        let rig = try await startWithApps()
        rig.machine.setDisplays(rig.machine.now.displays + [FakeHostMachine.display(2, name: "屏幕 2")])
        await expect("第二块屏") { rig.model.displays.count == 2 }
        let plain = try await rig.open(2)
        rig.bringToFront(rig.main.window!)
        let app = try await take(notes, on: rig), its = app.screen.display
        await expect("还没有单独打开过应用时不管，键盘归谁由人自己点") { rig.machine.now.focusedDisplays == [its] }

        var expected = [its]
        func switches(to window: NSWindow, showing display: UInt32, _ what: String, line: UInt = #line) async {
            rig.bringToFront(window)
            expected.append(display)
            await expect(what, line: line) { rig.machine.now.focusedDisplays == expected }
        }
        await switches(to: rig.main.window!, showing: 1, "回到主窗口")
        await switches(to: app.window!, showing: its, "又到应用")
        await switches(to: plain.window!, showing: 2, "到另一块屏的窗口")
        await switches(to: rig.main.window!, showing: 1, "再回到主窗口")
        plain.close()
        rig.model.request.display = 2
        expected.append(2)
        await expect("主窗口自己换了一块屏看") { rig.machine.now.focusedDisplays == expected }
        await switches(to: app.window!, showing: its, "到应用")
        app.close()
        await switches(to: rig.main.window!, showing: 2, "应用关掉了")
    }

    /// 断着的时候换的，连回来补上。
    func testTheKeyboardCatchesUpAfterAnOutage() async throws {
        let rig = try await startWithApps(), app = try await take(notes, on: rig), its = app.screen.display
        for (window, display) in [(rig.main.window!, 1), (app.window!, its)] {
            rig.network.isDown = true
            await expect("正在重连") { rig.isReconnecting }
            rig.bringToFront(window)
            rig.network.isDown = false
            await expect("回来了", within: 8) { rig.model.phase == .connected && rig.machine.now.focusedDisplays.last == display }
        }
    }

    /// 线路断一下又自己好了，那台 Mac 却已经换到新的连接上：在旧的那条上刚说的，它没听到。这边一直是连着的，也要再说一次。
    func testTheKeyboardIsAskedForAgainOnANewConnection() async throws {
        let rig = try await startWithApps(), its = try await take(notes, on: rig).screen.display
        rig.desktop.session.reconnect()
        await expect("换了一条") { rig.machine.now.focusedDisplays == [its, its] }
        XCTAssertEqual(rig.model.phase, .connected)
    }

    /// 那台 Mac 上换了一个标签页，系统就算它是另一个窗口了。不跟着改的话，断得久了找不回来，再选一次又会给同一个窗口加一块屏。
    func testTheAppIsStillKnownAfterATabChange() async throws {
        let rig = try await startWithApps(), extra = try await take(terminal, on: rig), tab = AppWindow(id: 50, app: "终端", title: "vim", width: 1000, height: 700)
        rig.machine.switchAppWindow(in: 1, to: tab)
        await expect("名单跟着改") { rig.model.wantedScreens.map(\.window) == [50] && rig.machine.now.addedScreens.map(\.window) == [50] }
        XCTAssertEqual(rig.machine.now.addedScreensMade, 1, "还是那一块")
        rig.model.perform(.openAppWindow(tab))
        XCTAssertTrue(rig.shown.count == 2 && rig.shown[1] === extra, "已经开着的带到前面来")
        XCTAssertEqual(rig.model.wantedScreens.count, 1)

        rig.network.isDown = true
        await expect("送回去，屏撤了", within: 10) { rig.machine.now.addedScreens.isEmpty }
        rig.network.isDown = false
        await expect("又搬过来了", within: 8) { rig.machine.now.borrowedWindows == [43, 50] && extra.screen.picture == .live }
        XCTAssertNil(rig.model.notice)
    }

    /// 刚关掉一个又选了另一个，前一个的消息才到：不能把新选的改成它。
    func testALateReportDoesNotChangeTheNextApp() async throws {
        let rig = try await startWithApps { $0.addingScreenTakes = .milliseconds(300) }
        rig.model.perform(.openAppWindow(notes))
        rig.model.addedScreens = [AddedScreenState(slot: 1, display: 999, window: 50)]
        await expect("照选的来") { rig.shown.count == 1 }
        XCTAssertEqual(rig.machine.now.borrowedWindows, [42])
        XCTAssertEqual(rig.model.wantedScreens.map(\.window), [42])
    }

    /// 那台 Mac 自己的显示器拔掉了：主窗口等着补一块，不去看给应用加的那块。去看的话，应用自己的窗口会当成重复的关掉。
    func testUnpluggingTheDisplayLeavesTheAppOpen() async throws {
        let rig = try await startWithApps(), extra = try await take(notes, on: rig)
        rig.machine.setDisplays(rig.machine.now.displays.filter { $0.id != 1 })
        await expect("主窗口换到补的那块") { rig.model.showing == FakeHostMachine.virtualDisplayID && rig.model.hasPicture }
        XCTAssertEqual(rig.model.openScreens, [extra.screen.display])
        XCTAssertEqual(extra.screen.picture, .live)
        XCTAssertNil(rig.model.notice)
        XCTAssertEqual(rig.machine.now.returnedWindows, [])
    }

    // MARK: 搬不过来，和没有了

    func testWhatCannotBeTakenSaysWhyAndCanBeTriedAgain() async throws {
        let rig = try await startWithApps { $0.stuckWindows = [42] }
        func fails(saying notice: String, line: UInt = #line) async {
            rig.model.notice = nil
            rig.model.perform(.openAppWindow(notes))
            await expect("说一声", line: line) { rig.model.notice == notice }
            XCTAssertTrue(rig.shown.isEmpty, line: line)
            XCTAssertEqual(rig.model.wantedScreens, [], "名额空出来了", line: line)
        }
        await fails(saying: "没能把「备忘录」搬过来：正在全屏的、没有响应的窗口搬不动")
        rig.machine.arrange { ($0.stuckWindows, $0.canAddScreens) = ([], false) }
        await fails(saying: "没能把「备忘录」搬过来，可以再试一次")
        rig.machine.arrange { ($0.canAddScreens, $0.appWindows) = (true, []) }
        await fails(saying: "「备忘录」在那台 Mac 上关掉了")
        rig.machine.arrange { $0.appWindows = [notes] }
        _ = try await take(notes, on: rig)
    }

    func testClosingTheAppThereClosesItsWindowHere() async throws {
        let rig = try await startWithApps()
        _ = try await take(notes, on: rig)
        let other = try await take(terminal, on: rig)
        rig.machine.closeAppWindow(42)
        await expect("跟着关，说一声") { rig.model.openScreens == [other.screen.display] && rig.model.notice == "「备忘录」在那台 Mac 上关掉了，这边的窗口也关了" }
        await expect("另一个照旧") { rig.machine.now.addedScreens.map(\.window) == [43] && other.screen.picture == .live }
        rig.machine.closeAppWindow(43)
        await expect("正用着的也跟着关") { rig.model.openScreens.isEmpty }
        XCTAssertFalse(rig.isMainInFront, "多半是人自己关的，主窗口不用冒出来")
    }

    /// 没了的是给它加的屏，应用还开着。
    func testLosingTheScreenDoesNotSayTheAppIsGone() async throws {
        let rig = try await startWithApps()
        _ = try await take(notes, on: rig)
        rig.machine.loseAddedScreen(1)
        await expect("关掉，说一声") { rig.model.openScreens.isEmpty && rig.model.notice == "「备忘录」的画面断了，它的窗口已经关掉，可以再打开一次" }
        XCTAssertTrue(rig.isMainInFront, "那一句写在主窗口里")
        _ = try await take(notes, on: rig)
    }

    // MARK: 断线和离开

    func testAShortOutageLeavesTheWindowWhereItIs() async throws {
        let rig = try await startWithApps(), extra = try await take(notes, on: rig)
        rig.network.isDown = true
        await expect("正在重连") { rig.isReconnecting && extra.screen.picture == .stale }
        rig.network.isDown = false
        await expect("回来了") { rig.model.phase == .connected && extra.screen.picture == .live }
        XCTAssertEqual(rig.machine.now.borrowedWindows, [42])
        XCTAssertEqual(rig.machine.now.returnedWindows, [])
    }

    /// 断得久了屏撤掉重建过，窗口也再搬过去一次，还在这边原来的窗口里。
    func testALongOutageTakesTheAppAgain() async throws {
        let rig = try await startWithApps(), extra = try await take(notes, on: rig)
        rig.network.isDown = true
        await expect("锁了屏，送回去，再撤", within: 10) { rig.machine.now.addedScreens.isEmpty }
        XCTAssertEqual(rig.machine.now.returnedWindows, [42])
        XCTAssertGreaterThan(rig.machine.now.locks, 0)
        rig.network.isDown = false
        await expect("又搬过去一次", within: 8) { rig.machine.now.borrowedWindows == [42, 42] && extra.screen.picture == .live }
        XCTAssertEqual(rig.shown.count, 1, "没有再开一个，也没有抢到前面来")
        await expect("键盘还归它") { rig.machine.now.focusedDisplays.last == extra.screen.display }
        XCTAssertEqual(extra.window?.title, "备忘录 — \(rig.model.hostName)")
        XCTAssertNil(rig.model.notice)
        extra.close()
        await expect("照样送得回去") { rig.machine.now.returnedWindows == [42, 42] }
    }

    /// 换到主窗口里看的应用，断得久了屏重新建过：主窗口也要跟过去。不跟的话，应用搬到了一块哪个窗口里都没有的屏上。
    func testTheMainWindowFollowsTheAppItShowsThroughALongOutage() async throws {
        // 和真的一样，锁没锁比建好一块屏先知道。
        let rig = try await startWithApps { $0.addingScreenTakes = .milliseconds(300) }, its = try await take(terminal, on: rig).screen.display
        rig.model.request.display = its
        await expect("到主窗口里看") { rig.model.showing == its && rig.model.openScreens.isEmpty }
        rig.machine.switchAppWindow(in: 1, to: AppWindow(id: 50, app: "终端", title: "vim", width: 1000, height: 700))
        await expect("换了标签页也认得") { rig.model.wantedScreens.map(\.window) == [50] }

        rig.network.isDown = true
        await expect("锁了屏再撤", within: 10) { rig.machine.now.addedScreens.isEmpty }
        rig.network.isDown = false
        await expect("又搬过去了", within: 8) { rig.machine.now.borrowedWindows == [43, 50] && rig.model.addedScreens.map(\.display) == [its + 1] }
        await pause(100)
        XCTAssertEqual(rig.model.showing, 1, "锁着的时候看主屏，密码在那儿输")
        rig.machine.setScreen(.unlocked)
        await expect("解了锁就跟过去") { rig.model.showing == its + 1 }
        XCTAssertEqual(rig.shown.count, 1, "没有再开一个")
    }

    /// 主窗口看过的一块早就撤了，编号还记着。新加的碰巧也是这个编号：主窗口不能自己跳过去，应用照样有自己的窗口。
    func testARememberedScreenDoesNotSwallowTheNextApp() async throws {
        let rig = try await startWithApps(), its = FakeHostMachine.virtualDisplayID + 1
        rig.model.request.display = its
        let extra = try await take(notes, on: rig)
        XCTAssertEqual(extra.screen.display, its)
        XCTAssertEqual(rig.model.showing, 1)
        XCTAssertNil(rig.model.request.display)
        await pause(100)
        XCTAssertEqual(rig.model.openScreens, [its])
    }

    func testAnAppThatQuitDuringAnOutageIsNotWaitedFor() async throws {
        let rig = try await startWithApps()
        _ = try await take(notes, on: rig)
        rig.network.isDown = true
        await expect("屏撤了", within: 10) { rig.machine.now.addedScreens.isEmpty }
        rig.machine.arrange { $0.appWindows = [terminal] }
        rig.network.isDown = false
        await expect("说一声", within: 8) { rig.model.openScreens.isEmpty && rig.model.notice == "「备忘录」在那台 Mac 上关掉了，这边的窗口也关了" }
        XCTAssertEqual(rig.model.wantedScreens, [])
    }

    /// 刚选了就断了线，回来接着搬。
    func testTakingGoesOnThroughAnOutage() async throws {
        let rig = try await startWithApps { $0.addingScreenTakes = .milliseconds(800) }
        rig.model.perform(.openAppWindow(notes))
        await expect("那边在建了") { rig.machine.now.addedScreens.count == 1 }
        rig.network.isDown = true
        await expect("正在重连") { rig.isReconnecting }
        rig.network.isDown = false
        await expect("搬过来了，窗口也开了", within: 8) { rig.shown.count == 1 && rig.shown[0].screen.picture == .live }
        XCTAssertEqual(rig.shown[0].window?.title, "备忘录 — \(rig.model.hostName)")
    }

    /// 先送回去的话，人的东西会露在那台 Mac 自己的显示器上，所以先锁屏。
    func testLeavingLocksThenPutsTheAppBack() async throws {
        let ways: [(name: String, leave: @MainActor (Rig) async -> Void)] = [("关掉主窗口", { await $0.desktop.close() }), ("断开", { await $0.desktop.session.disconnect() })]
        for (way, leave) in ways {
            let rig = try await startWithApps { $0.lockingTakes = .milliseconds(200) }
            _ = try await take(notes, on: rig)
            await leave(rig)
            await expect("\(way)，这边关掉，那边送回去") { rig.model.openScreens.isEmpty && rig.machine.now.returnedWindows == [42] && rig.machine.now.addedScreens.isEmpty }
            XCTAssertEqual(rig.machine.now.returnedWhileLocked, [true], way)
        }
    }

    /// 退出之前放回去。这边的窗口留着等它，它重新打开以后接着搬过来。
    func testQuittingPeaceDeskHostPutsTheAppBackUntilItReturns() async throws {
        let rig = try await startWithApps(), extra = try await take(notes, on: rig)
        await rig.host.server.shutDown()
        XCTAssertEqual(rig.machine.now.returnedWindows, [42])
        XCTAssertEqual(rig.machine.now.returnedWhileLocked, [true])
        XCTAssertEqual(rig.machine.now.addedScreens, [])
        await expect("等它回来") { rig.isReconnecting && extra.screen.picture == .stale }
        let again = try await rig.host.restarted()
        await expect("又搬过来了", within: 8) { rig.machine.now.borrowedWindows == [42, 42] && extra.screen.picture == .live }
        XCTAssertEqual(rig.shown.count, 1)
        await rig.desktop.close()
        await again.stop()
    }

    /// 坐在那台 Mac 前的人点的，屏不锁在他面前，窗口马上回到原处。
    func testStoppingSharingPutsTheAppBack() async throws {
        let rig = try await startWithApps()
        _ = try await take(notes, on: rig)
        // 两秒以内还收到过键鼠的，会当成是远程的人点的，那样也先锁屏。
        await pause(2_100)
        await rig.host.server.stopAccepting()
        await expect("送回去，这边也关掉") { rig.machine.now.returnedWindows == [42] && rig.machine.now.addedScreens.isEmpty && rig.model.openScreens.isEmpty }
        XCTAssertEqual(rig.machine.now.returnedWhileLocked, [false])
    }

    /// 换了一台来控制，它没说要，就送回去。
    func testAnotherControllerDoesNotInheritTheApp() async throws {
        let other = try DeviceIdentity.temporary(), rig = try await start(displays: 1, alsoTrusting: [other]) { $0.arrange { $0.appWindows = [notes] } }
        _ = try await take(notes, on: rig)
        let network = try TestNetwork(to: rig.host, as: other), channel = try await network.path.open(.session)
        defer {
            channel.close()
            network.stop()
        }
        try await channel.send(json: ControllerMessage.show(StreamRequest()))
        await expect("送回去") { rig.machine.now.returnedWindows == [42] && rig.model.openScreens.isEmpty }
    }
}

/// 「显示」菜单和单独打开的窗口各存一张图，给人看。平时跳过，要看时设 `PEACEDESK_SHOTS=<文件夹>` 再跑。
@MainActor final class AppWindowsScreenshotTests: XCTestCase {
    override func setUp() async throws {
        try XCTSkipIf(Offscreen.shotsFolder == nil, "没设 PEACEDESK_SHOTS")
        Offscreen.prepare()
    }

    /// 单独打开的「备忘录」：上面是那台 Mac 的菜单栏，下面铺满它的窗口。
    private final class StandInApp: NSView {
        override func draw(_ dirtyRect: NSRect) {
            NSColor(white: 0.98, alpha: 1).setFill()
            bounds.fill()
            NSColor(white: 0.90, alpha: 1).setFill()
            NSRect(x: 0, y: 0, width: bounds.width * 0.28, height: bounds.height - 30).fill()
            NSColor(red: 0.86, green: 0.89, blue: 0.93, alpha: 1).setFill()
            NSRect(x: 0, y: bounds.height - 30, width: bounds.width, height: 30).fill()
            func write(_ text: String, _ x: CGFloat, _ top: CGFloat, _ font: NSFont, _ color: NSColor = .black) { (text as NSString).draw(at: NSPoint(x: x, y: bounds.height - top - font.pointSize * 1.2), withAttributes: [.font: font, .foregroundColor: color]) }
            for (index, name) in ["备忘录", "文件", "编辑", "格式", "显示", "窗口"].enumerated() { write(name, 40 + CGFloat(index) * 56, 7, index == 0 ? .boldSystemFont(ofSize: 13) : .systemFont(ofSize: 13)) }
            for (index, name) in ["购物清单", "食谱", "周末去哪"].enumerated() { write(name, 20, 84 + CGFloat(index) * 44, .systemFont(ofSize: 14, weight: index == 0 ? .semibold : .regular)) }
            write("购物清单", bounds.width * 0.28 + 32, 84, .boldSystemFont(ofSize: 22))
            for (index, line) in ["牛奶", "两盒鸡蛋", "面包"].enumerated() { write("○  " + line, bounds.width * 0.28 + 32, 132 + CGFloat(index) * 28, .systemFont(ofSize: 15)) }
        }
    }

    private func makeSession(_ name: String = "书房的 Mac mini") -> RemoteSessionModel {
        let model = RemoteSessionModel(id: .sample(1), hostName: name)
        (model.phase, model.hasPicture, model.showing) = (.connected, true, 1)
        (model.features, model.abilities) = ([.virtualDisplay], [.extraScreens, .addsScreens, .movesAppWindows])
        model.displays = [.sample(1, "内建显示器", isMain: true)]
        model.appWindows = [notes, terminal, AppWindow(id: 44, app: "备忘录", title: "食谱", width: 900, height: 600), AppWindow(id: 45, app: "Safari 浏览器", title: "今天的天气", width: 1200, height: 900),
                            AppWindow(id: 46, app: "日历", title: "", width: 1100, height: 800)]
        return model
    }

    private func save(_ name: String, _ model: RemoteSessionModel) {
        Offscreen.save(NSHostingMenu(rootView: DisplayMenu(model: model, window: RemoteWindowState())), opening: "在新窗口打开", as: "apps-menu-\(name)")
    }

    func testMenus() {
        save("windows", makeSession())
        let long = makeSession(), asking = makeSession(), empty = makeSession(), locked = makeSession(), full = makeSession()
        long.appWindows = [AppWindow(id: 1, app: "名字特别特别长长到一行放不下的绘图和排版应用专业版二〇二六", title: "", width: 900, height: 600)]
            + ["关于明年春天去哪里玩的一份特别特别长的计划以及它的好几个备选方案（第三稿）最终版.pages", "短的"].enumerated().map { AppWindow(id: UInt32($0.offset) + 2, app: "文稿", title: $0.element, width: 900, height: 600) }
        save("long", long)
        asking.appWindows = nil
        save("asking", asking)
        empty.appWindows = []
        save("empty", empty)
        (locked.appWindows, locked.screen) = ([], .locked)
        save("locked", locked)
        let shape = VirtualDisplayShape(width: 904, height: 632, scale: 2)
        (full.wantedScreens, full.addedScreens) = ([AddedScreen(slot: 1, shape: shape, window: 42, app: "备忘录"), AddedScreen(slot: 2, shape: shape)], [.init(slot: 1, display: 901), .init(slot: 2, display: 902)])
        full.displays += [.sample(901, "PeaceDesk 2"), .sample(902, "PeaceDesk 3")]
        full.openScreens = [901, 902]
        save("full", full)
    }

    func testWindows() throws {
        for (look, name, app, size) in [("light", "书房的 Mac mini", "备忘录", NSSize(width: 904, height: 632)), ("dark", "书房的 Mac mini", "备忘录", NSSize(width: 904, height: 632)),
                                        ("longest", "工作室里那台名字特别特别长长到一行放不下的 Mac Studio（二楼靠窗）", "名字特别特别长长到一行放不下的绘图和排版应用专业版二〇二六", NSSize(width: 800, height: 600))] {
            let model = makeSession(name), screen = ExtraScreen(display: 901, name: app, request: model.request, view: try PictureView(), system: .standIn, patience: .init(), dial: { _ in throw LinkError.closed }, realtime: { $0 }, onFailure: { _, _ in })
            screen.picture = .live
            let controller = ExtraWindowController(screen: screen, model: model), window = controller.window!, picture = StandInApp()
            window.setContentSize(size)
            picture.frame = screen.screen.bounds
            screen.screen.addSubview(picture)
            screen.screen.isControlling = true
            Offscreen(window, dark: look == "dark").save("apps-window-\(look)")
            controller.close()
        }
    }
}

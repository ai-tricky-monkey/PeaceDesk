import CoreGraphics
import PeaceDeskCore
import PeaceDeskLink
import Synchronization
import XCTest
@testable import PeaceDeskHostKit

/// 只打开一个应用：把它的窗口搬到另外加的一块屏上，用完送回原处。屏幕、窗口、小进程都是假的。
final class AppWindowTests: SystemTestCase {
    private let desk = FakeDesk(), told = Told()
    private let notes: CGWindowID = 42, place = CGRect(x: 300, y: 200, width: 900, height: 600)
    /// 和窗口一样大，上面多一条菜单栏。
    private let shape = VirtualDisplayShape(width: 900, height: 630, scale: 2)

    /// 说过的话。
    private final class Told: Sendable {
        private let states = Mutex<[[AddedScreenState]]>([])
        func note(_ now: [AddedScreenState]) { states.withLock { $0.append(now) } }
        var last: [AddedScreenState]? { states.withLock(\.last) }
        var all: [[AddedScreenState]] { states.withLock(\.self) }
    }

    override func setUp() { desk.open(notes, .init(app: "备忘录", title: "购物清单", frame: place)) }

    // MARK: 名单

    func testOnlyOrdinaryWindowsAreListed() {
        // 系统给的数都装在 `NSNumber` 里。
        func info(_ id: Int, process: Int = 500, title: String? = nil, layer: Int = 0, alpha: Double = 1, x: Double = 10, width: Double = 900, height: Double = 600) -> [String: Any] {
            [kCGWindowNumber as String: id as NSNumber, kCGWindowOwnerPID as String: process as NSNumber, kCGWindowLayer as String: layer as NSNumber, kCGWindowAlpha as String: alpha as NSNumber,
             kCGWindowName as String: title ?? "标题 \(id)", kCGWindowIsOnscreen as String: true as NSNumber, kCGWindowBounds as String: ["X": x, "Y": 20.0, "Width": width, "Height": height] as NSDictionary]
        }
        let list = [info(1), info(2, layer: 25), info(3, alpha: 0), info(4, width: 40), info(5, height: 22), info(6, process: 900), info(7, process: 501), info(8, width: .infinity), info(9, height: .nan),
                    info(-10), [:], [kCGWindowNumber as String: "不是数字"]]
        let found = AppWindowSystem.ordinaryWindows(in: list) { [500: "备忘录", 501: "终端"][$0] }
        XCTAssertEqual(found.map(\.id), [1, 7], "菜单、看不见的、太小的、程序坞这些不算应用的，都不要")
        XCTAssertEqual(found.first, .init(id: 1, process: 500, app: "备忘录", title: "标题 1", frame: CGRect(x: 10, y: 20, width: 900, height: 600)))

        let dialogs = [info(1, title: "", width: 400, height: 300), info(2, title: "", x: 2_000), info(3, process: 501, title: ""), info(4), info(5, title: "")]
        XCTAssertEqual(AppWindowSystem.ordinaryWindows(in: dialogs) { _ in "备忘录" }.map(\.id), [2, 3, 4, 5], "弹在自己窗口上的对话框不单独算，别处的、压在下面的才是窗口")
    }

    /// 锁着屏时标题也不能露出去。
    func testTheListIsEmptyWhileLocked() async {
        desk.open(43, .init(process: 501, app: "终端", frame: CGRect(x: 0, y: 30, width: 640.6, height: 480)))
        let list = [AppWindow(id: 43, app: "终端", title: "", width: 640, height: 480), AppWindow(id: notes, app: "备忘录", title: "购物清单", width: 900, height: 600)]
        let shown = await desk.system.list()
        XCTAssertEqual(shown, list, "最前面的在前")
        desk.change { $0.isLocked = true }
        let hidden = await desk.system.list()
        XCTAssertEqual(hidden, [])
    }

    /// 系统哪天不给编号了，还能按位置和标题认出来。
    func testWindowIsRecognised() {
        func seen(_ id: CGWindowID, title: String = "") -> AppWindowSystem.Seen { .init(id: id, process: 500, app: "备忘录", title: title, frame: place) }
        desk.open(43, .init(title: "食谱", frame: place))
        desk.open(44, .init(title: "食谱", frame: place.offsetBy(dx: 40, dy: 40)))
        let all = [44, 43, notes].map { FakeDesk.Handle(desk: desk, number: $0) }
        XCTAssertEqual(seen(43).match(in: all)?.number, 43)
        XCTAssertNil(seen(99).match(in: all), "说得出编号，却没有这一个")
        desk.change { $0.givesNumbers = false }
        XCTAssertEqual(seen(43, title: "食谱").match(in: all)?.number, 43)
        XCTAssertNil(seen(43, title: "都不是").match(in: all), "分不清就不搬")
        XCTAssertEqual(seen(44).match(in: [all[0], .init(desk: desk, number: 77)])?.number, nil, "不在那个位置")
        XCTAssertEqual(seen(43).match(in: [all[0], all[1]])?.number, 43, "那个位置只有它，标题变了也是它")
    }

    // MARK: 搬过去，送回来

    func testWindowGetsAScreenOfItsOwnAndComesBack() async throws {
        desk.open(43, .init(process: 501, app: "终端", frame: CGRect(x: 0, y: 30, width: 640, height: 480)))
        let (added, keeper) = make(), chosen = await desk.system.list().last { $0.app == "备忘录" }
        show([.init(slot: 1, shape: shape, window: try XCTUnwrap(chosen?.id), app: chosen?.app)], on: added)
        try await eventually { self.told.last == [.init(slot: 1, display: 101)] }
        XCTAssertEqual(desk[notes]?.frame, CGRect(x: 1920, y: 30, width: 900, height: 600), "铺满菜单栏下面的地方")
        XCTAssertEqual(told.all.filter { !$0.isEmpty }.count, 1, "搬好了才说")

        show([], on: added)
        await finish(keeper)
        XCTAssertEqual(desk.now.placesWhenLeaving[101]?[notes], place, "先送回去，再撤屏")
        XCTAssertEqual(desk[notes]?.frame, place)
        XCTAssertEqual(desk[43]?.frame, CGRect(x: 0, y: 30, width: 640, height: 480), "别的窗口不碰")
        assertNothingLeft()
    }

    /// 不许改大小的，和有最大尺寸的，都放在正中。
    func testWindowThatCannotFillTheScreenIsCentred() async throws {
        for (window, size) in [(FakeDesk.Window(frame: CGRect(x: 10, y: 40, width: 400, height: 300), canResize: false), CGSize(width: 400, height: 300)),
                               (.init(frame: CGRect(x: 10, y: 40, width: 500, height: 400), largest: CGSize(width: 600, height: 450)), CGSize(width: 600, height: 450))] {
            let desk = FakeDesk(), told = Told()
            desk.open(1, window)
            let keeper = makeKeeper(desk), added = AddedScreens(keeper: keeper, windows: desk.system)
            added.show([.init(slot: 1, shape: .init(width: 800, height: 630, scale: 1), window: 1)]) { told.note($0) }
            try await eventually { told.last == [.init(slot: 1, display: 101)] }
            XCTAssertEqual(desk[1]?.frame, CGRect(x: 1920 + (800 - size.width) / 2, y: 30 + (600 - size.height) / 2, width: size.width, height: size.height))
            added.show([]) { told.note($0) }
            await finish(keeper)
            XCTAssertEqual(desk[1]?.frame, window.frame)
        }
    }

    /// 两块屏各给一个窗口，关掉一个，另一个不受影响。
    func testTwoWindowsEachKeepTheirOwnScreen() async throws {
        let other = CGRect(x: 50, y: 60, width: 1000, height: 700)
        desk.open(43, .init(process: 501, app: "终端", frame: other))
        let (added, keeper) = make(), first = screen(1, notes), second = AddedScreen(slot: 2, shape: .init(width: 1000, height: 730, scale: 2), window: 43)
        show([first, second], on: added)
        try await eventually { self.told.last == [.init(slot: 1, display: 101), .init(slot: 2, display: 102)] }
        XCTAssertEqual(desk[43]?.frame, CGRect(x: 2820, y: 30, width: 1000, height: 700))
        show([second], on: added)
        await finish(keeper)
        XCTAssertEqual(desk[notes]?.frame, place)
        XCTAssertEqual(desk[43]?.frame, CGRect(x: 2820, y: 30, width: 1000, height: 700))
        XCTAssertEqual(told.last, [.init(slot: 2, display: 102)])
    }

    // MARK: 搬不动

    /// 一眼看得出来搬不动的，不白建一块屏。
    func testHopelessWindowsAreRefusedBeforeBuilding() async throws {
        let cases: [(name: String, problem: AddedScreenProblem, change: @Sendable (inout FakeDesk.State) -> Void)] = [
            ("全屏", .windowCannotMove, { $0.windows[42]?.isFullScreen = true }), ("没有反应", .windowCannotMove, { $0.hung = [500] }),
            ("刚关掉", .windowClosed, { $0.windows[42] = nil }), ("重启过，编号是别的窗口了", .windowClosed, { $0.windows[42]?.app = "访达" }),
        ]
        for (name, problem, change) in cases {
            let desk = FakeDesk(), told = Told()
            desk.open(notes, .init(app: "备忘录", frame: place))
            desk.change(change)
            let keeper = makeKeeper(desk), added = AddedScreens(keeper: keeper, windows: desk.system)
            added.show([screen(1, notes)]) { told.note($0) }
            try await eventually { told.last == [.init(slot: 1, display: nil, problem: problem)] }
            XCTAssertEqual(desk.now.launches, 0, name)
        }
    }

    /// 看着能搬，应用却不让：放回去，屏撤掉。
    func testWindowThatRefusesToMoveIsGivenUp() async throws {
        desk.change { $0.windows[42]?.home = CGRect(x: 0, y: 0, width: 1920, height: 1080) }
        let (added, keeper) = make()
        show([screen(1, notes)], on: added)
        try await eventually { self.told.last == [.init(slot: 1, display: nil, problem: .windowCannotMove)] }
        await finish(keeper)
        XCTAssertEqual(desk.now.launches, 1)
        XCTAssertEqual(desk[notes]?.frame, place, "动过的要放回去")
        assertNothingLeft()
    }

    func testMacThatCannotMoveWindowsSaysSo() async throws {
        let keeper = makeKeeper(desk), added = AddedScreens(keeper: keeper)
        show([screen(1, notes)], on: added)
        try await eventually { self.told.last == [.init(slot: 1, display: nil, problem: .windowCannotMove)] }
        XCTAssertEqual(desk.now.launches, 0)
    }

    /// 屏没建成，不是窗口的错，窗口也没有动过。
    func testScreenThatCannotBeBuiltLeavesTheWindowAlone() async throws {
        desk.change { $0.cannotLaunch = true }
        let (added, keeper) = make()
        show([screen(1, notes)], on: added)
        try await eventually { self.told.last == [.init(slot: 1, display: nil)] }
        await finish(keeper)
        XCTAssertEqual(desk[notes]?.frame, place)
        XCTAssertEqual(desk.now.moves, 0)
    }

    // MARK: 用着的时候

    func testTheScreenLeavesWithItsWindow() async throws {
        let endings: [(name: String, change: @Sendable (inout FakeDesk.State) -> Void)] = [
            ("关掉了", { $0.windows[42] = nil }), ("关掉了，应用还留着它", { $0.windows[42]?.isOnScreen = false }), ("应用退出了", { $0.windows[42] = nil; $0.quit = [500] }),
        ]
        for (name, change) in endings {
            let desk = FakeDesk(), told = Told()
            desk.open(notes, .init(app: "备忘录", frame: place))
            let keeper = makeKeeper(desk), added = AddedScreens(keeper: keeper, windows: desk.system)
            added.show([screen(1, notes)]) { told.note($0) }
            try await eventually { told.last == [.init(slot: 1, display: 101)] }
            desk.change(change)
            try await eventually { told.last == [.init(slot: 1, display: nil, problem: .windowClosed)] }
            try await eventually { desk.now.screens.count == 1 }
            XCTAssertEqual(desk.now.living, [], name)
            if let kept = desk[notes] { XCTAssertEqual(kept.frame, place, "应用留着的，再打开时还在原处") }

            added.show([]) { told.note($0) }
            XCTAssertEqual(told.last, [], "名额空出来了")
        }
    }

    /// 看不见不等于关掉了。
    func testWindowThatIsOnlyPutAwayKeepsItsScreen() async throws {
        let states: [(name: String, change: @Sendable (inout FakeDesk.State) -> Void)] = [
            ("收进程序坞", { $0.windows[42]?.isMinimized = true; $0.windows[42]?.isOnScreen = false }), ("隐藏了应用", { $0.hidden = [500]; $0.windows[42]?.isOnScreen = false }),
            ("在这块屏上全屏，又划走了", { $0.windows[42]?.isFullScreen = true; $0.windows[42]?.isOnScreen = false }), ("应用卡住了", { $0.hung = [500]; $0.windows[42]?.isOnScreen = false }),
            ("锁了屏", { $0.isLocked = true; $0.windows[42]?.isOnScreen = false }), ("到了别的桌面上", { $0.windows[42]?.isOnAnotherSpace = true }), ("还开着", { _ in }),
        ]
        for (name, change) in states {
            let desk = FakeDesk(), told = Told()
            desk.open(notes, .init(app: "备忘录", frame: place))
            let keeper = makeKeeper(desk), added = AddedScreens(keeper: keeper, windows: desk.system)
            added.show([screen(1, notes)]) { told.note($0) }
            try await eventually { told.last == [.init(slot: 1, display: 101)] }
            desk.change(change)
            let looks = desk.now.looks
            try await eventually { desk.now.looks > looks + 8 }
            XCTAssertEqual(told.last, [.init(slot: 1, display: 101)], name)
        }
    }

    /// 换一个标签页，系统就算它是另一个窗口了。关掉一个又开了一个也一样，都由它去。
    func testTheScreenFollowsTheAppToAnotherWindow() async throws {
        for closesTheFirst in [false, true] {
            let desk = FakeDesk(), told = Told()
            desk.open(notes, .init(app: "备忘录", frame: place))
            let keeper = makeKeeper(desk), added = AddedScreens(keeper: keeper, windows: desk.system)
            added.show([screen(1, notes)]) { told.note($0) }
            try await eventually { told.last == [.init(slot: 1, display: 101)] }
            let here = try XCTUnwrap(desk[notes]?.frame)
            desk.change {
                if closesTheFirst { $0.windows[42] = nil } else { $0.windows[42]?.isOnScreen = false }
                ($0.windows[50], $0.order) = (.init(app: "备忘录", frame: here), [50, 42])
            }
            try await eventually { told.last == [.init(slot: 1, display: 101, window: 50)] }

            // 主控端跟着改了名单，还是同一块屏。它要是还没听到，说原来那个编号也一样。
            for window in [50, notes, 50] { added.show([screen(1, window)]) { told.note($0) } }
            XCTAssertEqual(told.last, [.init(slot: 1, display: 101)], "\(closesTheFirst)")
            await finish(keeper)
            XCTAssertEqual(desk.now.launches, 1, "没有重建")

            added.show([]) { told.note($0) }
            await finish(keeper)
            XCTAssertEqual(desk[50]?.frame, place, "送回去的是现在看得见的这一个")
            added.show([screen(1, 50)]) { told.note($0) }
            try await eventually { told.last == [.init(slot: 1, display: 102)] }
            XCTAssertEqual(desk[50]?.frame, here, "断得久了重新建的，也还是它")
        }
    }

    /// 借来的窗口看不见了，屏上还有同一个应用另外开的：另外开的不能顶替它，更不能塞进它的原处。
    func testAnotherWindowOfTheAppDoesNotTakeItsPlace() async throws {
        let ways: [(name: String, hide: @Sendable (inout FakeDesk.Window) -> Void)] = [
            ("收进程序坞", { ($0.isMinimized, $0.isOnScreen) = (true, false) }), ("到了别的桌面上", { $0.isOnAnotherSpace = true }), ("应用自己收着", { $0.isOnScreen = false }),
        ]
        for (name, hide) in ways {
            for comesBack in [true, false] {
                let desk = FakeDesk(), told = Told(), size = CGSize(width: 500, height: 400)
                desk.open(notes, .init(app: "备忘录", frame: place))
                let keeper = makeKeeper(desk), added = AddedScreens(keeper: keeper, windows: desk.system)
                added.show([screen(1, notes)]) { told.note($0) }
                try await eventually { told.last == [.init(slot: 1, display: 101)] }
                let shown = try XCTUnwrap(desk[notes])
                desk.open(50, .init(app: "备忘录", frame: CGRect(origin: CGPoint(x: 2000, y: 100), size: size)))
                desk.change { hide(&$0.windows[42]!) }
                let looks = desk.now.looks
                try await eventually { desk.now.looks > looks + 8 }
                if comesBack { desk.change { $0.windows[42] = shown } }
                XCTAssertEqual(told.last, [.init(slot: 1, display: 101)], name)

                added.show([]) { told.note($0) }
                await finish(keeper)
                XCTAssertEqual(desk[notes]?.frame, place, name)
                XCTAssertEqual(desk[50]?.frame.size, size, name)
                XCTAssertEqual(desk.now.placesWhenLeaving[101]?[50]?.origin, CGPoint(x: 2000, y: 100), "\(name)，另外开的由它去")
            }
        }
    }

    /// 网页里的视频全屏了，是另外一个窗口。这时候不要了，送回去的还是浏览器的窗口。
    func testAFullScreenVideoDoesNotTakeThePlaceOfItsWindow() async throws {
        for isOnAnotherSpace in [true, false] {
            let desk = FakeDesk(), told = Told()
            desk.open(notes, .init(app: "备忘录", frame: place))
            let keeper = makeKeeper(desk), added = AddedScreens(keeper: keeper, windows: desk.system)
            added.show([screen(1, notes)]) { told.note($0) }
            try await eventually { told.last == [.init(slot: 1, display: 101)] }
            desk.open(60, .init(app: "备忘录", frame: CGRect(x: 1920, y: 0, width: 900, height: 630), isFullScreen: true))
            desk.change { if isOnAnotherSpace { $0.windows[42]?.isOnAnotherSpace = true } else { $0.windows[42]?.isOnScreen = false } }
            let looks = desk.now.looks
            try await eventually { desk.now.looks > looks + 8 }
            XCTAssertEqual(told.last, [.init(slot: 1, display: 101)])
            added.show([]) { told.note($0) }
            await finish(keeper)
            XCTAssertEqual(desk[notes]?.frame, place)
            XCTAssertEqual(desk[60]?.isFullScreen, true, "视频不是借来的，不碰")
        }
    }

    // MARK: 键盘

    private let terminal: CGWindowID = 43, mail: CGWindowID = 44

    /// 主屏上开着两个，终端在前面。
    private func openOthers() {
        desk.open(mail, .init(process: 502, app: "邮件", frame: CGRect(x: 100, y: 130, width: 640, height: 480)))
        desk.open(terminal, .init(process: 501, app: "终端", frame: CGRect(x: 0, y: 30, width: 640, height: 480)))
    }

    /// 人换到哪块屏，键盘就归那块屏上最前面的窗口。
    func testTheKeyboardGoesToTheScreenAskedFor() async throws {
        openOthers()
        let (added, _) = make()
        show([screen(1, notes), AddedScreen(slot: 2, shape: shape)], on: added)
        try await eventually { self.told.last == [.init(slot: 1, display: 101), .init(slot: 2, display: 102)] }
        XCTAssertNil(desk.now.front, "搬过来不抢键盘")
        added.focusFrontWindow(on: 101)
        try await eventually { self.desk.now.front == self.notes }
        added.focusFrontWindow(on: 1)
        try await eventually { self.desk.now.front == self.terminal }
        desk.open(50, .init(app: "备忘录", frame: CGRect(x: 2000, y: 100, width: 500, height: 400)))
        added.focusFrontWindow(on: 101)
        try await eventually { self.desk.now.front == 50 }

        for display in [102, 999, 0] as [CGDirectDisplayID] { added.focusFrontWindow(on: display) }
        try await looks()
        XCTAssertEqual(desk.now.fronts, [notes, terminal, 50], "空着的屏、没有的屏，没有窗口可以交")
    }

    /// 换窗口的那一下点击也会送过来，点中的是后面那个窗口：等它到了前面再交，不能把原来最前面的又翻上来。
    func testTheKeyboardWaitsForTheClickThatCameAlong() async throws {
        openOthers()
        let (added, _) = make(click: .milliseconds(300))
        added.focusFrontWindow(on: 1)
        desk.change { $0.order = [self.mail, self.terminal, self.notes] }
        try await eventually { self.desk.now.front != nil }
        XCTAssertEqual(desk.now.fronts, [mail])
    }

    /// 锁着屏时交不了，欠着，解了锁补上。以最近说的那一次为准。
    func testTheKeyboardIsHandedOverOnceUnlocked() async throws {
        openOthers()
        let (added, _) = make()
        show([screen(1, notes)], on: added)
        try await eventually { self.told.last == [.init(slot: 1, display: 101)] }
        for (asked, front) in [([1, 101], notes), ([101, 1], terminal)] as [([CGDirectDisplayID], CGWindowID)] {
            desk.change { ($0.fronts, $0.isLocked) = ([], true) }
            for display in asked { added.focusFrontWindow(on: display) }
            try await looks()
            XCTAssertEqual(desk.now.fronts, [], "锁着屏时不动")
            desk.change { $0.isLocked = false }
            try await eventually { self.desk.now.front == front }
            try await looks()
            XCTAssertEqual(desk.now.fronts, [front], "只补一次，以后由人自己点")
        }
    }

    /// 断得久了，屏要重新建，锁着的话窗口还要等解了锁才搬。编号可能和上次的一样，主控端一连上就说了，这时都还没好。
    func testTheKeyboardWaitsForTheWindowToArrive() async throws {
        openOthers()
        desk.change { $0.isLocked = true }
        let (added, _) = make()
        show([screen(1, notes)], on: added)
        added.focusFrontWindow(on: 101)
        try await eventually { self.told.last == [.init(slot: 1, display: 101)] }
        try await looks()
        XCTAssertNil(desk.now.front)
        desk.change { $0.isLocked = false }
        try await eventually { self.desk.now.front == self.notes }
        XCTAssertEqual(desk[notes]?.frame, CGRect(x: 1920, y: 30, width: 900, height: 600))
        XCTAssertEqual(desk.now.fronts, [notes])
    }

    func testTheKeyboardWaitsForTheScreenToBeBuilt() async throws {
        openOthers()
        let (added, _) = make()
        show([screen(1, notes)], on: added)
        added.focusFrontWindow(on: 101)
        try await eventually { self.desk.now.front == self.notes }
        try await looks()
        XCTAssertEqual(desk.now.fronts, [notes])
    }

    /// 又开了一个新窗口，开在同一块屏上，由它去。
    func testNewWindowIsLeftAlone() async throws {
        let (added, keeper) = make()
        show([screen(1, notes)], on: added)
        try await eventually { self.told.last == [.init(slot: 1, display: 101)] }
        let new = CGRect(x: 2000, y: 100, width: 500, height: 400)
        desk.open(50, .init(app: "备忘录", frame: new))
        let looks = desk.now.looks
        try await eventually { self.desk.now.looks > looks + 5 }
        XCTAssertEqual(desk[50]?.frame, new)
        show([], on: added)
        await finish(keeper)
        XCTAssertEqual(desk[notes]?.frame, place)
    }

    /// 睡一觉醒来，系统可能把它挪到了别的屏上。不管现在在哪，都回原处。
    func testWindowComesHomeFromWhereverItIs() async throws {
        let (added, keeper) = make()
        show([screen(1, notes)], on: added)
        try await eventually { self.told.last == [.init(slot: 1, display: 101)] }
        desk.change { $0.windows[42]?.frame = CGRect(x: 0, y: 30, width: 900, height: 600) }
        show([], on: added)
        await finish(keeper)
        XCTAssertEqual(desk[notes]?.frame, place)
        assertNothingLeft()
    }

    /// 在这块屏上点了全屏：先退出来，动画做完再送。屏不用等它。
    func testFullScreenWindowComesOutAndGoesHome() async throws {
        let (added, keeper) = make()
        show([screen(1, notes)], on: added)
        try await eventually { self.told.last == [.init(slot: 1, display: 101)] }
        desk.change { $0.windows[42]?.isFullScreen = true }
        show([], on: added)
        await finish(keeper)
        assertNothingLeft()
        try await eventually { self.desk[self.notes]?.frame == self.place }
        XCTAssertEqual(desk[notes]?.isFullScreen, false)
    }

    // MARK: 断线和锁屏

    /// 断得久了屏撤掉重建过，窗口也再搬过去一次。
    func testWindowReturnsToANewScreenAfterALongOutage() async throws {
        let (added, keeper) = make()
        show([screen(1, notes)], on: added)
        try await eventually { self.told.last == [.init(slot: 1, display: 101)] }
        // 很快就连回来的，名单没变，什么都不动。
        show([screen(1, notes)], on: added)
        XCTAssertEqual(told.last, [.init(slot: 1, display: 101)])
        show([], on: added)
        show([screen(1, notes)], on: added)
        try await eventually { self.told.last == [.init(slot: 1, display: 102)] }
        XCTAssertEqual(desk[notes]?.frame, CGRect(x: 1920, y: 30, width: 900, height: 600))
        show([], on: added)
        await finish(keeper)
        XCTAssertEqual(desk[notes]?.frame, place, "记的还是最初的地方")
        assertNothingLeft()
    }

    /// 重新连上时那边还锁着：屏先建好，解了锁再搬。
    func testLockedMacMovesTheWindowOnceItIsUnlocked() async throws {
        desk.change { $0.isLocked = true }
        let (added, keeper) = make()
        show([screen(1, notes)], on: added)
        try await eventually { self.told.last == [.init(slot: 1, display: 101)] }
        XCTAssertEqual(desk[notes]?.frame, place)
        XCTAssertEqual(desk.now.moves, 0)
        desk.change { $0.isLocked = false }
        try await eventually { self.desk[self.notes]?.frame == CGRect(x: 1920, y: 30, width: 900, height: 600) }
        show([], on: added)
        await finish(keeper)
        XCTAssertEqual(desk[notes]?.frame, place)
    }

    /// 解了锁才发现搬不动，或者那个窗口早就关了。
    func testLockedMacGivesUpOnceItIsUnlocked() async throws {
        let findings: [(problem: AddedScreenProblem, change: @Sendable (inout FakeDesk.State) -> Void)] = [(.windowClosed, { $0.windows[42] = nil }), (.windowCannotMove, { $0.windows[42]?.isFullScreen = true })]
        for (problem, change) in findings {
            let desk = FakeDesk(), told = Told()
            desk.open(notes, .init(app: "备忘录", frame: place))
            desk.change { $0.isLocked = true; change(&$0) }
            let keeper = makeKeeper(desk), added = AddedScreens(keeper: keeper, windows: desk.system)
            added.show([screen(1, notes)]) { told.note($0) }
            try await eventually { told.last == [.init(slot: 1, display: 101)] }
            desk.change { $0.isLocked = false }
            try await eventually { told.last == [.init(slot: 1, display: nil, problem: problem)] }
            try await eventually { desk.now.screens.count == 1 }
        }
    }

    /// 断开时先锁屏后撤屏，锁着的时候应用可能不理人。屏照样撤，窗口等解了锁再送回去。
    func testWindowIsPutBackAfterUnlocking() async throws {
        let (added, keeper) = make()
        show([screen(1, notes)], on: added)
        try await eventually { self.told.last == [.init(slot: 1, display: 101)] }
        desk.change { ($0.isLocked, $0.isSilentWhileLocked) = (true, true) }
        show([], on: added)
        await finish(keeper)
        assertNothingLeft()
        XCTAssertNotEqual(desk[notes]?.frame, place, "系统把它放到了主屏的左上角")
        desk.change { $0.isLocked = false }
        try await eventually { self.desk[self.notes]?.frame == place }
    }

    /// 还没来得及送回去，人又连上来要它：接着搬到新的屏上，迟到的那一次不能把它抢走。原处也还记得。
    func testWantedAgainBeforeItCouldBePutBack() async throws {
        let (added, keeper) = make()
        show([screen(1, notes)], on: added)
        try await eventually { self.told.last == [.init(slot: 1, display: 101)] }
        desk.change { ($0.isLocked, $0.isSilentWhileLocked) = (true, true) }
        show([], on: added)
        await finish(keeper)
        show([screen(1, notes)], on: added)
        try await eventually { self.told.last == [.init(slot: 1, display: 102)] }
        desk.change { $0.isLocked = false }
        let there = CGRect(x: 1920, y: 30, width: 900, height: 600)
        try await eventually { self.desk[self.notes]?.frame == there }
        let looks = desk.now.looks
        try await eventually { self.desk.now.looks > looks + 8 }
        XCTAssertEqual(desk[notes]?.frame, there)
        show([], on: added)
        await finish(keeper)
        XCTAssertEqual(desk[notes]?.frame, place)
    }

    /// 应用卡了一会儿又好了。
    func testAppThatHangsForAMomentGetsItsWindowBack() async throws {
        let (added, keeper) = make()
        show([screen(1, notes)], on: added)
        try await eventually { self.told.last == [.init(slot: 1, display: 101)] }
        desk.change { ($0.hung, $0.recoversWhenAScreenLeaves) = ([500], true) }
        show([], on: added)
        await finish(keeper)
        assertNothingLeft()
        try await eventually { self.desk[self.notes]?.frame == place }
    }

    /// 要退出了：等窗口都回去了、屏都撤了才走。
    func testQuittingWaitsForTheWindow() async throws {
        let (added, keeper) = make()
        show([screen(1, notes)], on: added)
        try await eventually { self.told.last == [.init(slot: 1, display: 101)] }
        show([], on: added)
        await keeper.remove()
        XCTAssertEqual(desk[notes]?.frame, place)
        assertNothingLeft()
    }

    /// 正搬着，人就不要了。
    func testUnwantedWhileOnItsWay() async throws {
        desk.change { $0.windows[42]?.settles = false }
        let (added, keeper) = make(bring: .seconds(30))
        show([screen(1, notes)], on: added)
        try await eventually { self.desk.now.moves > 4 }
        XCTAssertEqual(told.last, [])
        desk.change { $0.windows[42]?.settles = true }
        show([], on: added)
        await finish(keeper)
        XCTAssertEqual(desk[notes]?.frame, place)
        XCTAssertEqual(desk.now.placesWhenLeaving[101]?[notes], place)
        assertNothingLeft()
    }

    /// 小进程崩了，屏先没了：系统把窗口扔到了主屏上，还是要放回原处。
    func testWindowComesHomeWhenItsScreenIsLost() async throws {
        let (added, _) = make()
        show([screen(1, notes)], on: added)
        try await eventually { self.told.last == [.init(slot: 1, display: 101)] }
        desk.end(101)
        XCTAssertEqual(told.last, [.init(slot: 1, display: nil)], "不是窗口的错")
        try await eventually { self.desk[self.notes]?.frame == place }
        assertNothingLeft()
    }

    // MARK: 被控端没来得及收尾

    private lazy var record = temporaryDirectory().appending(path: "app-windows.json")
    private var hasRecord: Bool { FileManager.default.fileExists(atPath: record.path) }

    /// 搬过去以后被控端崩了：小进程跟着没了，系统把窗口扔到主屏的左上角。
    private func borrowThenCrash(_ meanwhile: @Sendable (inout FakeDesk.State) -> Void = { _ in }) async throws {
        var added: AddedScreens? = make(record: record).added
        show([screen(1, notes)], on: added!)
        try await eventually { self.told.last == [.init(slot: 1, display: 101)] }
        XCTAssertTrue(hasRecord)
        let saved = try String(contentsOf: record, encoding: .utf8)
        XCTAssertFalse(saved.contains("备忘录") || saved.contains("购物清单"), "开着什么不写进文件")
        desk.change(meanwhile)
        try await looks()
        weak let crashed = added
        added = nil
        try await eventually { crashed == nil && self.desk.now.screens.count == 1 }
        XCTAssertNotEqual(desk[notes]?.frame, place)
    }

    func testTheWindowGoesHomeAfterACrash() async throws {
        try await borrowThenCrash()
        let (added, _) = make(record: record)
        try await eventually { self.desk[self.notes]?.frame == self.place && !self.hasRecord }
        withExtendedLifetime(added) {}
    }

    /// 主控端自己又连回来了，还要同一个窗口：不能把系统扔它的地方当成原处。锁着的话，要等解了锁才送得回去。
    func testTheRightPlaceIsRememberedThroughACrash() async throws {
        for isLocked in [false, true] {
            desk.change { $0 = .init() }
            desk.open(notes, .init(app: "备忘录", title: "购物清单", frame: place))
            try await borrowThenCrash()
            desk.change { ($0.isLocked, $0.isSilentWhileLocked) = (isLocked, isLocked) }
            let (added, keeper) = make(record: record), there = CGRect(x: 1920, y: 30, width: 900, height: 600)
            show([screen(1, notes)], on: added)
            try await eventually { self.told.last == [.init(slot: 1, display: 102)] }
            desk.change { $0.isLocked = false }
            try await eventually { self.desk[self.notes]?.frame == there }
            show([], on: added)
            await finish(keeper)
            XCTAssertEqual(desk[notes]?.frame, place, "锁着：\(isLocked)")
            XCTAssertFalse(hasRecord)
        }
    }

    func testTheWindowGoesHomeOnceUnlockedAfterACrash() async throws {
        try await borrowThenCrash()
        desk.change { ($0.isLocked, $0.isSilentWhileLocked) = (true, true) }
        let (added, _) = make(record: record)
        try await looks()
        XCTAssertNotEqual(desk[notes]?.frame, place)
        XCTAssertTrue(hasRecord, "还没送回去，不能忘")
        desk.change { $0.isLocked = false }
        try await eventually { self.desk[self.notes]?.frame == self.place && !self.hasRecord }
        withExtendedLifetime(added) {}
    }

    /// 应用重新打开过，编号就是别的窗口了。
    func testNothingIsMovedAfterACrashWhenTheWindowIsGone() async throws {
        let changes: [(name: String, change: @Sendable (inout FakeDesk.State) -> Void)] = [
            ("关掉了", { $0.windows[42] = nil }), ("应用退出了", { $0.quit = [500] }), ("进程号给了别的应用", { $0.startTimes[500] = 2 }),
        ]
        for (name, change) in changes {
            desk.change { $0 = .init() }
            desk.open(notes, .init(app: "备忘录", title: "购物清单", frame: place))
            try await borrowThenCrash()
            desk.change(change)
            let moves = desk.now.moves, (added, _) = make(record: record)
            try await eventually { !self.hasRecord }
            XCTAssertEqual(desk.now.moves, moves, name)
            withExtendedLifetime(added) {}
        }
    }

    /// 崩之前换过标签页，送回去的是后来那一个。
    func testTheRecordFollowsTheTab() async throws {
        let there = CGRect(x: 1920, y: 30, width: 900, height: 600)
        try await borrowThenCrash {
            $0.windows[42]?.isOnScreen = false
            ($0.windows[50], $0.order) = (.init(app: "备忘录", frame: there), [50, 42])
        }
        let (added, _) = make(record: record)
        try await eventually { self.desk[50]?.frame == self.place && !self.hasRecord }
        withExtendedLifetime(added) {}
    }

    /// 送到了就划掉。一直送不回去的也划掉，不然下次启动时又去挪它一次。
    func testTheRecordIsClearedWithTheWindow() async throws {
        let (added, keeper) = make(record: record)
        show([screen(1, notes)], on: added)
        try await eventually { self.told.last == [.init(slot: 1, display: 101)] }
        XCTAssertTrue(hasRecord)
        show([], on: added)
        await finish(keeper)
        XCTAssertFalse(hasRecord)

        show([screen(1, notes)], on: added)
        try await eventually { self.told.last == [.init(slot: 1, display: 102)] }
        desk.change { $0.hung = [500] }
        show([], on: added)
        try await eventually { !self.hasRecord }
        XCTAssertNotEqual(desk[notes]?.frame, place)
    }

    /// 记不下来就不搬，屏也撤掉：崩了以后没有人知道它原来在哪。
    func testAWindowThatCannotBeRecordedIsNotMoved() async throws {
        let notAFolder = temporaryDirectory().appending(path: "file")
        try PrivateFile.write(Data(), to: notAFolder)
        let (added, keeper) = make(record: notAFolder.appending(path: "app-windows.json"))
        show([screen(1, notes)], on: added)
        try await eventually { self.told.last == [.init(slot: 1, display: nil)] }
        await finish(keeper)
        XCTAssertEqual(desk.now.moves, 0)
        XCTAssertEqual(desk[notes]?.frame, place)
        assertNothingLeft()
    }

    func testABrokenRecordIsIgnored() throws {
        try PrivateFile.write(Data("不是记录".utf8), to: record)
        let loans = AppWindowLoans(url: record), loan = AppWindowLoan(window: 42, process: 500, startedAt: 1, screen: .init(id: 1, frame: CGRect(x: 0, y: 0, width: 1920, height: 1080)), frame: place)
        XCTAssertEqual(loans.all, [])
        try loans.save(loan)
        var other = loan
        (other.id, other.window) = (UUID(), 43)
        try loans.save(other)
        var switched = loan
        switched.window = 50
        try loans.save(switched)
        XCTAssertEqual(Set(AppWindowLoans(url: record).all.map(\.window)), [43, 50], "同一笔只留最新的")
        loans.remove(loan)
        XCTAssertEqual(AppWindowLoans(url: record).all, [other])
    }

    /// 进程号会再拿来用，靠启动的时刻认人。
    func testAProcessIsKnownByItsStartTime() throws {
        let mine = try XCTUnwrap(AppWindowSystem.startTime(of: getpid()))
        XCTAssertEqual(AppWindowSystem.startTime(of: getpid()), mine)
        XCTAssertLessThan(mine, UInt64(Date.now.timeIntervalSince1970 * 1_000_000))
        XCTAssertLessThan(try XCTUnwrap(AppWindowSystem.startTime(of: 1)), mine, "别的用户的进程也问得到")
        XCTAssertNil(AppWindowSystem.startTime(of: 999_999_999))
    }

    /// 没有公开的接口，哪天没有了也不能崩。
    func testAMissingSystemFunctionIsNotCalled() {
        typealias Ask = @Sendable @convention(c) () -> Int32
        XCTAssertEqual(Desktops.function("getpid", as: Ask.self)?(), getpid())
        XCTAssertNil(Desktops.function("PeaceDeskHasNoSuchFunction", as: Ask.self))
    }

    /// 系统给的数都装在 `NSNumber` 里。
    func testWhichDesktopAWindowIsOn() {
        func screen(_ name: String, showing current: Int) -> [String: Any] {
            ["Display Identifier": name, "Current Space": ["id64": current as NSNumber, "ManagedSpaceID": current as NSNumber, "type": 0 as NSNumber] as NSDictionary, "Spaces": [] as NSArray]
        }
        let two = [screen("Main", showing: 3), screen("5B1C", showing: 7)]
        XCTAssertFalse(Desktops.isElsewhere([3], screens: two))
        XCTAssertFalse(Desktops.isElsewhere([7], screens: two))
        XCTAssertTrue(Desktops.isElsewhere([4], screens: two))
        XCTAssertFalse(Desktops.isElsewhere([4, 7], screens: two), "放在所有桌面上的")
        XCTAssertFalse(Desktops.isElsewhere([], screens: two), "应用自己收着的，哪个桌面上都没有")
        XCTAssertFalse(Desktops.isElsewhere([4], screens: []), "说不准的算不是")
        XCTAssertFalse(Desktops.isElsewhere([4], screens: [["Current Space": "换了写法"]]))
    }

    // MARK: 原处变了

    /// 原来那块屏在桌面上挪了位置，跟着它走。
    func testTheOriginalScreenMayHaveMoved() async throws {
        desk.change { $0.screens.append(.init(id: 2, frame: CGRect(x: -1440, y: 0, width: 1440, height: 900))) }
        desk.change { $0.windows[42]?.frame = CGRect(x: -1300, y: 100, width: 900, height: 600) }
        let (added, keeper) = make()
        show([screen(1, notes)], on: added)
        try await eventually { self.told.last == [.init(slot: 1, display: 101)] }
        desk.change { $0.screens[1].frame.origin.y = 200 }
        show([], on: added)
        await finish(keeper)
        XCTAssertEqual(desk[notes]?.frame, CGRect(x: -1300, y: 300, width: 900, height: 600))
    }

    /// 原来那块屏拔掉了：放进主屏里，不能露在外面。
    func testTheOriginalScreenMayBeGone() async throws {
        desk.change { $0.screens.append(.init(id: 2, frame: CGRect(x: 1920, y: 0, width: 3840, height: 2160))) }
        desk.change { $0.windows[42]?.frame = CGRect(x: 4000, y: 1500, width: 900, height: 600) }
        let (added, keeper) = make()
        show([screen(1, notes)], on: added)
        try await eventually { self.told.last == [.init(slot: 1, display: 101)] }
        desk.change { $0.screens.removeAll { $0.id == 2 } }
        show([], on: added)
        await finish(keeper)
        XCTAssertEqual(desk[notes]?.frame, CGRect(x: 1020, y: 480, width: 900, height: 600))
    }

    // MARK: 工具

    private func screen(_ slot: Int, _ window: CGWindowID) -> AddedScreen { AddedScreen(slot: slot, shape: shape, window: window, app: "备忘录") }

    private func makeKeeper(_ desk: FakeDesk) -> VirtualDisplayKeeper {
        VirtualDisplayKeeper(
            dynamicRanges: [.standard], desktop: desk.desktop, timing: .init(online: .seconds(10), settle: .milliseconds(40), retry: .milliseconds(3), poll: .milliseconds(1), steadyLooks: 3, recheck: .milliseconds(5)),
            launch: { try desk.launchHelper($0) }, wake: {}, onLost: {})
    }

    /// - Parameter record: 借着的窗口原来在哪，记在这个文件里。
    private func make(bring: Duration = .milliseconds(300), click: DispatchTimeInterval = .milliseconds(1), record: URL? = nil) -> (added: AddedScreens, keeper: VirtualDisplayKeeper) {
        let keeper = makeKeeper(desk)
        var system = desk.system
        (system.timing.bring, system.timing.click, system.loans) = (bring, click, AppWindowLoans(url: record))
        return (AddedScreens(keeper: keeper, windows: system), keeper)
    }

    /// 等它又看过几次。
    private func looks(_ times: Int = 8, line: UInt = #line) async throws {
        let before = desk.now.looks
        try await eventually(line: line) { self.desk.now.looks > before + times }
    }

    private func show(_ screens: [AddedScreen], on added: AddedScreens) { added.show(screens) { [told] in told.note($0) } }

    /// 等排着队的都办完。
    private func finish(_ keeper: VirtualDisplayKeeper) async { _ = await keeper.inTurn {}.result }

    private func assertNothingLeft(line: UInt = #line) {
        XCTAssertEqual(desk.now.living, [], line: line)
        XCTAssertEqual(desk.now.screens.filter { $0.id > 100 }, [], line: line)
    }

    private func eventually(line: UInt = #line, _ isTrue: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while !isTrue() {
            guard .now < deadline else { return XCTFail("等不到，现在是 \(String(describing: told.last))，\(desk.now.windows)", line: line) }
            try await Task.sleep(for: .milliseconds(1))
        }
    }
}

/// 假的桌面：一台 1920×1080 的显示器，编号 1，加上几个窗口。虚拟屏从 101 开始编号，每个小进程一块，接在最右边。
///
/// 系统的脾气也照着来：窗口不能钻到菜单栏下面，不能比它所在的屏大；屏一没，上面的窗口被扔到主屏左上角。
private final class FakeDesk: Sendable {
    struct Window: Sendable {
        var process: pid_t = 500
        var app = "备忘录"
        var title = ""
        var frame: CGRect
        var isOnScreen = true, isMinimized = false, isFullScreen = false, canResize = true
        /// 在别的桌面上：看不见，却还开着。
        var isOnAnotherSpace = false
        var largest = CGSize(width: 9_999, height: 9_999)
        /// 应用只肯让它待在这里面。
        var home: CGRect?
        /// 为假时，搬到虚拟屏上以后每看一次都在动，停不稳。
        var settles = true
    }

    struct State: Sendable {
        var screens = [AppWindowSystem.Screen(id: 1, frame: CGRect(x: 0, y: 0, width: 1920, height: 1080))]
        var windows: [CGWindowID: Window] = [:]
        /// 从前往后。
        var order: [CGWindowID] = []
        var front: CGWindowID?
        /// 键盘先后归过哪几个窗口。
        var fronts: [CGWindowID] = []
        /// 没有反应的、退出了的、隐藏了的应用。
        var hung: Set<pid_t> = [], quit: Set<pid_t> = [], hidden: Set<pid_t> = []
        /// 应用是什么时候启动的，没写的都是 1。
        var startTimes: [pid_t: UInt64] = [:]
        var recoversWhenAScreenLeaves = false
        var isLocked = false, isSilentWhileLocked = false
        var givesNumbers = true
        var cannotLaunch = false
        var launches = 0
        var living: Set<CGDirectDisplayID> = []
        var requests: [CGDirectDisplayID: VirtualDisplayRequest] = [:]
        /// 各块屏撤走的那一刻，窗口都在哪。
        var placesWhenLeaving: [CGDirectDisplayID: [CGWindowID: CGRect]] = [:]
        var moves = 0
        /// 隔一会儿看一眼，看过几次了。
        var looks = 0

        func answers(_ id: CGWindowID) -> Window? { windows[id].flatMap { hung.contains($0.process) || quit.contains($0.process) || isLocked && isSilentWhileLocked ? nil : $0 } }
    }

    private static let menuBar = 30.0
    private let state = Mutex(State())
    private let queue = DispatchQueue(label: "fake.desk")

    var now: State { state.withLock(\.self) }
    subscript(_ id: CGWindowID) -> Window? { now.windows[id] }
    func change(_ change: (inout State) -> Void) { state.withLock { change(&$0) } }
    func open(_ id: CGWindowID, _ window: Window) { change { ($0.windows[id], $0.order) = (window, [id] + $0.order) } }

    // MARK: 窗口

    struct Handle: MovableWindow {
        let desk: FakeDesk, number: CGWindowID
        var id: CGWindowID? { desk.now.givesNumbers && window != nil ? number : nil }
        var title: String? { window?.title }
        var frame: CGRect? {
            desk.change { if let window = $0.windows[number], !window.settles, window.frame.minX >= 1920 { $0.windows[number]?.frame.origin.x += 1 } }
            return window?.frame
        }
        var isFullScreen: Bool { window?.isFullScreen ?? false }
        var canResize: Bool { window?.canResize ?? false }
        var isPutAway: Bool? {
            let now = desk.now
            guard let window = now.windows[number] else { return false }
            return now.answers(number) == nil ? nil : window.isMinimized || window.isFullScreen || now.hidden.contains(window.process)
        }
        func move(to origin: CGPoint) { desk.place(number) { frame, _ in frame.origin = origin } }
        func resize(to size: CGSize) {
            desk.place(number) { frame, window in
                if window.canResize { frame.size = CGSize(width: min(size.width, window.largest.width), height: min(size.height, window.largest.height)) }
            }
        }
        func reveal() {
            desk.change { state in
                guard let window = state.answers(number) else { return }
                state.hidden.remove(window.process)
                state.windows[number]?.isMinimized = false
                state.windows[number]?.isOnScreen = true
            }
        }
        func focus() {
            desk.change { state in
                guard state.answers(number) != nil else { return }
                state.front = number
                state.fronts.append(number)
                state.order = [number] + state.order.filter { $0 != number }
            }
        }
        func leaveFullScreen() { desk.queue.asyncAfter(deadline: .now() + .milliseconds(5)) { [desk, number] in desk.change { if $0.answers(number) != nil { $0.windows[number]?.isFullScreen = false } } } }
        private var window: Window? { desk.now.answers(number) }
    }

    private func place(_ id: CGWindowID, _ change: (inout CGRect, Window) -> Void) {
        self.change { state in
            guard let window = state.answers(id), !window.isFullScreen else { return }
            var frame = window.frame
            change(&frame, window)
            state.moves += 1
            state.windows[id]?.frame = Self.constrained(frame, within: window.home.map { [.init(id: 0, frame: $0)] } ?? state.screens)
        }
    }

    /// 归窗口左上角所在的那块屏管，哪块都不在就归主屏。
    private static func constrained(_ frame: CGRect, within screens: [AppWindowSystem.Screen]) -> CGRect {
        let screen = (screens.first { $0.frame.contains(frame.origin) } ?? screens[0]).frame
        var frame = frame
        frame.size = CGSize(width: min(frame.width, screen.width), height: min(frame.height, screen.height - menuBar))
        frame.origin = CGPoint(x: min(max(frame.minX, screen.minX), screen.maxX - 100), y: min(max(frame.minY, screen.minY + menuBar), screen.maxY - 100))
        return frame
    }

    var system: AppWindowSystem {
        @Sendable func seen(_ id: CGWindowID, _ window: Window) -> AppWindowSystem.Seen {
            .init(id: id, process: window.process, app: window.app, title: window.title, frame: window.frame, isOnScreen: window.isOnScreen && !window.isOnAnotherSpace)
        }
        return AppWindowSystem(
            windows: { let now = self.now; return now.order.compactMap { id in now.windows[id].map { seen(id, $0) } }.filter(\.isOnScreen) },
            window: { id in
                self.change { $0.looks += 1 }
                return self[id].map { seen(id, $0) }
            },
            find: { seen in
                // 后台的标签页、应用自己收着的、别的桌面上的，应用报的名单里都没有。
                let now = self.now
                guard let window = now.answers(seen.id), window.isOnScreen && !window.isOnAnotherSpace || window.isMinimized || now.hidden.contains(window.process) else { return nil }
                return Handle(desk: self, number: seen.id)
            },
            isOnAnotherDesktop: { self[$0]?.isOnAnotherSpace ?? false },
            startTime: { process in
                let now = self.now
                return now.quit.contains(process) ? nil : now.startTimes[process] ?? 1
            },
            screens: { self.now.screens },
            area: { id in
                self.now.screens.first { $0.id == id }.map { CGRect(x: $0.frame.minX, y: $0.frame.minY + Self.menuBar, width: $0.frame.width, height: $0.frame.height - Self.menuBar) }
            },
            isScreenLocked: {
                self.change { $0.looks += 1 }
                return self.now.isLocked
            },
            timing: .init(retry: .milliseconds(3), find: .milliseconds(60), bring: .milliseconds(300), putBack: .milliseconds(60), look: .milliseconds(10), click: .milliseconds(1)))
    }

    // MARK: 屏幕和小进程

    var desktop: VirtualDisplayDesktop {
        VirtualDisplayDesktop(
            screens: { self.now.screens.map { .init(id: $0.id, x: Int32($0.frame.minX), y: Int32($0.frame.minY), isMain: $0.frame.origin == .zero, isMirroring: false, isAdded: $0.id > 100) } },
            reading: { id in
                self.now.requests[id].map { .init(width: $0.width, height: $0.height, pixelWidth: $0.pixelWidth, pixelHeight: $0.pixelHeight, refreshRate: Double($0.refreshRate.rawValue), isMirrored: false) }
            },
            selectMode: { _, _ in }, headroom: { _ in 1 }, arrange: { _ in true })
    }

    func launchHelper(_ onEvent: @escaping @Sendable (VirtualDisplayChildEvent) -> Void) throws -> VirtualDisplayChild {
        let id = try state.withLock { state in
            if state.cannotLaunch { throw VirtualDisplayError.helperFailed("找不到文件") }
            state.launches += 1
            let id = CGDirectDisplayID(100 + state.launches)
            state.living.insert(id)
            return id
        }
        exits.withLock { $0[id] = { onEvent(.exited) } }
        return VirtualDisplayChild(
            send: { command in
                self.queue.async {
                    guard self.now.living.contains(id) else { return }
                    guard case .create(let spec) = command else { return onEvent(.reply(.arranged(true))) }
                    self.change { state in
                        let right = state.screens.map(\.frame.maxX).max() ?? 0
                        state.requests[id] = spec.request
                        state.screens.append(.init(id: id, frame: CGRect(x: right, y: 0, width: Double(spec.request.width), height: Double(spec.request.height))))
                    }
                    onEvent(.reply(.created(id)))
                }
            }, kill: { self.end(id) })
    }
    private let exits = Mutex<[CGDirectDisplayID: @Sendable () -> Void]>([:])

    /// 小进程死了，过一会儿它的屏才消失。
    func end(_ id: CGDirectDisplayID) {
        let wasAlive = state.withLock { state in
            guard state.living.remove(id) != nil else { return false }
            state.placesWhenLeaving[id] = state.windows.mapValues(\.frame)
            if state.recoversWhenAScreenLeaves { state.hung = [] }
            return true
        }
        guard wasAlive else { return }
        exits.withLock { $0[id] }?()
        queue.asyncAfter(deadline: .now() + .milliseconds(3)) {
            self.change { state in
                guard let index = state.screens.firstIndex(where: { $0.id == id }) else { return }
                let gone = state.screens.remove(at: index).frame
                for (id, window) in state.windows where gone.contains(window.frame.center) { state.windows[id]?.frame = Self.constrained(CGRect(origin: .zero, size: window.frame.size), within: state.screens) }
            }
        }
    }
}

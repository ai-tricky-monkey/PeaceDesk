import AppKit
import PeaceDeskCore
import PeaceDeskHostKit
import SwiftUI
import XCTest
@testable import PeaceDeskControlKit

/// 「另建一块，大小跟着窗口变」：窗口怎么变，向那台 Mac 要几次、每次要多大。
@MainActor final class DesktopSizeFollowerTests: XCTestCase {
    override func setUp() async throws { Offscreen.prepare() }

    /// 倍率和是不是最小化，由测试说了算。从不显示。
    private final class StandInWindow: NSWindow {
        var scale = 2.0, isDocked = false
        override var backingScaleFactor: CGFloat { scale }
        override var isMiniaturized: Bool { isDocked }
    }

    @MainActor private final class Rig {
        let window: StandInWindow, picture = NSView(), model: RemoteSessionModel
        private(set) var layout: RemoteWindowLayout!, follower: DesktopSizeFollower!
        var isButtonDown = false
        /// 看过几次手抬起来没有。
        private var looks = 0
        private let did = Recorder<SessionAction>()

        static let ordinary = NSRect(x: 200, y: 200, width: 1_120, height: 704), screen = NSRect(x: 0, y: 0, width: 3_000, height: 2_000)

        /// - Parameter last: 上次留下的，默认正好是窗口现在的大小。
        init(last: VirtualDisplayShape? = .window(1_120, 704), wasFullScreen: Bool = false) {
            window = StandInWindow(contentRect: Self.ordinary, styleMask: [.titled, .resizable, .miniaturizable], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = picture
            model = RemoteSessionModel(id: .sample(1), hostName: "书房的 Mac mini", request: StreamRequest(virtualDisplay: last)) { [did] in did.record($0) }
            (model.phase, model.hasPicture) = (.connected, true)
            var places = RemoteWindowLayout.System()
            places.toggleFullScreen = { [unowned self] _ in toggleFullScreen() }
            places.miniaturize = { [unowned self] _ in window.isDocked = true }
            places.hideApplication = {}
            places.isFocused = { _ in true }
            places.usableAreas = { _ in [Self.screen] }
            places.wasFullScreen = { _ in wasFullScreen }
            (places.rememberFullScreen, places.miniPlace, places.rememberMiniPlace) = ({ _, _ in }, { _ in nil }, { _, _ in })
            let bar = FullScreenBar(content: FullScreenBarContent(model: model, window: RemoteWindowState()) { _ in }, stage: picture, system: .init())
            layout = RemoteWindowLayout(window: window, model: model, bar: bar, system: places) {}
            var system = DesktopSizeFollower.System()
            system.settling = .milliseconds(20)
            system.isButtonDown = { [unowned self] in
                looks += 1
                return isButtonDown
            }
            system.localScreen = { _ in LocalScreen(shape: VirtualDisplayShape(width: 1_512, height: 945, scale: 2)) }
            follower = DesktopSizeFollower(window: window, picture: picture, model: model, layout: layout, system: system)
        }

        /// 要过的大小，按先后。
        var asked: [VirtualDisplayShape] { did.actions.compactMap { if case .show(let request) = $0 { request.virtualDisplay } else { nil } } }

        /// 画面区在屏幕上的位置。
        var place: NSRect {
            get { window.contentRect(forFrameRect: window.frame) }
            set { window.setFrame(window.frameRect(forContentRect: newValue), display: false) }
        }

        func post(_ name: Notification.Name) { NotificationCenter.default.post(name: name, object: window) }

        /// 等它再看一眼：看的那一下，要不要发就定了。
        func look(file: StaticString = #filePath, line: UInt = #line) async {
            let before = looks
            await expect("看一眼", file: file, line: line) { looks > before }
        }

        func toggleFullScreen() {
            if model.isFullScreen {
                layout.willExitFullScreen()
                layout.didExitFullScreen()
            } else {
                layout.willEnterFullScreen()
                place = NSRect(x: 0, y: 0, width: 1_512, height: 945)
                layout.didEnterFullScreen()
            }
        }
    }

    // MARK: 什么时候要

    /// 拖着的时候那边不动，松手停稳才要。只要最后那一个大小，先收到 8 的倍数。
    func testDraggingAnEdgeAsksOnceAfterLettingGo() async {
        let rig = Rig()
        rig.isButtonDown = true
        rig.post(NSWindow.willStartLiveResizeNotification)
        for width in [1_130.0, 1_187, 1_243] {
            rig.place = NSRect(x: 200, y: 173, width: width, height: 731)
            await rig.look()
            await rig.look()
            XCTAssertEqual(rig.asked, [], "手还按着")
        }
        rig.isButtonDown = false
        rig.post(NSWindow.didEndLiveResizeNotification)
        await expect("松手以后") { !rig.asked.isEmpty }
        XCTAssertEqual(rig.asked, [.window(1_240, 728)])
        XCTAssertEqual(rig.place, NSRect(x: 200, y: 176, width: 1_240, height: 728), "收的是刚拖的那个角")
        await rig.look()
        XCTAssertEqual(rig.asked.count, 1, "收一收不能又要一次")
    }

    /// 拖文件面板的分隔线时，系统不说窗口在拖。
    func testDraggingTheDividerWaitsForTheHandToo() async {
        let rig = Rig()
        rig.isButtonDown = true
        rig.place.size.width = 901
        await rig.look()
        XCTAssertEqual(rig.asked, [])
        rig.isButtonDown = false
        await expect("松手以后") { !rig.asked.isEmpty }
        XCTAssertEqual(rig.asked, [.window(904, 704)])
    }

    /// 键盘、分屏、双击标题栏改的，是系统摆好的地方，不去动它。连着改只要最后一次。
    func testSizesNobodyDraggedAreAskedForAsTheyAre() async {
        let rig = Rig()
        for width in [1_130.0, 1_187, 1_243] { rig.place = NSRect(x: 200, y: 173, width: width, height: 731) }
        await expect("停稳以后") { !rig.asked.isEmpty }
        XCTAssertEqual(rig.asked, [.window(1_242, 730)])
        XCTAssertEqual(rig.place, NSRect(x: 200, y: 173, width: 1_243, height: 731))
        // 先拖过边，紧接着用键盘分了屏：最后那一下不是拖的。
        rig.isButtonDown = true
        rig.place.size.width = 1_001
        rig.isButtonDown = false
        rig.place.size.width = 1_499
        await expect("又停稳了") { rig.asked.count == 2 }
        XCTAssertEqual(rig.asked.last, .window(1_498, 730))
        XCTAssertEqual(rig.place.width, 1_499)
    }

    func testTheSameSizeIsNotAskedForAgain() async {
        let rig = Rig()
        rig.place = NSRect(x: 0, y: 0, width: 1_300, height: 900)
        rig.place = NSRect(x: 50, y: 60, width: 1_120, height: 704)
        await rig.look()
        XCTAssertEqual(rig.asked, [], "转了一圈又回来")
    }

    func testNothingIsAskedForInTheMiddleOfFullScreenAnimations() async {
        let rig = Rig()
        rig.layout.willEnterFullScreen()
        for width in [1_200.0, 1_400] {
            rig.place = NSRect(x: 0, y: 0, width: width, height: 800)
            await rig.look()
            XCTAssertEqual(rig.asked, [])
        }
        rig.place = NSRect(x: 0, y: 0, width: 1_512, height: 945)
        rig.layout.didEnterFullScreen()
        await expect("进去了") { !rig.asked.isEmpty }
        XCTAssertEqual(rig.asked, [.window(1_512, 944)])
        XCTAssertEqual(rig.place.size, NSSize(width: 1_512, height: 945), "全屏时不收")

        rig.layout.willExitFullScreen()
        rig.place = NSRect(x: 0, y: 0, width: 1_300, height: 800)
        await rig.look()
        XCTAssertEqual(rig.asked.count, 1)
        rig.layout.didExitFullScreen()
        await expect("出来了") { rig.asked.count == 2 }
        XCTAssertEqual(rig.asked.last, .window(1_120, 704))
    }

    /// 小窗只是缩着看一眼。照它建一块，那边的窗口全得挤到一起，回来还要再建一次。
    func testTheMiniWindowAndTheDockDoNotCount() async {
        let rig = Rig()
        rig.layout.toggleMini()
        await rig.look()
        XCTAssertTrue(rig.model.isMini && rig.place.width < 500)
        rig.isButtonDown = true
        rig.place.size.width = 391
        rig.isButtonDown = false
        await rig.look()
        XCTAssertEqual(rig.place.width, 391, "小窗也不收")
        rig.layout.toggleMini()
        await rig.look()
        XCTAssertEqual(rig.asked, [])

        rig.window.isDocked = true
        rig.place.size.width = 1_304
        await rig.look()
        XCTAssertEqual(rig.asked, [])
        rig.window.isDocked = false
        rig.post(NSWindow.didDeminiaturizeNotification)
        await expect("放出来再看一次") { rig.asked == [.window(1_304, 704)] }
    }

    /// 挪到倍率不同的屏上，窗口没变大小，要的也得换。拖着标题栏路过不算。
    func testAScreenOfAnotherScaleAsksAgain() async {
        let rig = Rig()
        rig.isButtonDown = true
        rig.window.scale = 1
        rig.post(NSWindow.didChangeBackingPropertiesNotification)
        await rig.look()
        XCTAssertEqual(rig.asked, [])
        rig.isButtonDown = false
        await expect("放下以后") { rig.asked == [.window(1_120, 704, scale: 1)] }
        XCTAssertEqual(rig.place, Rig.ordinary)
    }

    /// 上次是全屏的，画面一来就会进去；全屏时变小窗、最小化，也只是临时出来。先照窗口的大小要一次，那边就白建了。
    func testAWindowOnItsWayToFullScreenAsksForTheWholeScreen() async {
        let rig = Rig(wasFullScreen: true)
        rig.follower.matchDesktopToWindow()
        XCTAssertEqual(rig.asked, [.window(1_512, 944)])
        rig.toggleFullScreen()
        await rig.look()
        rig.layout.miniaturize()
        XCTAssertTrue(rig.window.isDocked && !rig.model.isFullScreen)
        await rig.look()
        rig.window.isDocked = false
        rig.post(NSWindow.didDeminiaturizeNotification)
        await rig.look()
        rig.layout.focusChanged()
        XCTAssertTrue(rig.model.isFullScreen)
        await rig.look()
        rig.layout.toggleMini()
        XCTAssertTrue(rig.model.isMini && !rig.model.isFullScreen)
        await rig.look()
        rig.layout.toggleMini()
        XCTAssertTrue(rig.model.isFullScreen)
        await rig.look()
        XCTAssertEqual(rig.asked.count, 1, "进去、出来、再进去，一直是这么大")
    }

    /// 全屏里开着文件面板，画面区比整块屏窄。藏起来要先出全屏，回来再进去：当中照整块屏要，那边就白换两次，窗口跟着挪两遍。
    func testHidingAndComingBackWithTheFilePanelOpenAsksForNothing() async {
        let rig = Rig()
        rig.model.files.isShown = true
        func makeRoomForThePanel() { rig.place.size.width = 1_212 }
        rig.toggleFullScreen()
        makeRoomForThePanel()
        await expect("面板占掉一条") { rig.asked == [.window(1_212, 944)] }
        rig.layout.hideApplication()
        XCTAssertTrue(!rig.model.isFullScreen && rig.layout.needsFullScreen)
        await rig.look()
        await pause(100)
        rig.layout.focusChanged()
        XCTAssertTrue(rig.model.isFullScreen)
        makeRoomForThePanel()
        await rig.look()
        await pause(100)
        XCTAssertEqual(rig.asked.count, 1, "藏起来、再回来，一直是这么大")
    }

    /// 没选这一项的，窗口怎么变都不关那台 Mac 的事。
    func testNothingHappensUnlessItIsChosen() async {
        for last in [nil, VirtualDisplayShape(width: 1_512, height: 945, scale: 2)] {
            let rig = Rig(last: last)
            rig.isButtonDown = true
            rig.post(NSWindow.willStartLiveResizeNotification)
            rig.place.size.width = 1_001
            rig.isButtonDown = false
            rig.post(NSWindow.didEndLiveResizeNotification)
            rig.follower.matchDesktopToWindow()
            await pause(100)
            XCTAssertEqual(rig.asked, [])
            XCTAssertEqual(rig.place.width, 1_001, "也不收")
        }
        // 拖到一半关掉的。
        let rig = Rig()
        rig.isButtonDown = true
        rig.place.size.width = 1_001
        rig.model.request.virtualDisplay = nil
        rig.isButtonDown = false
        await rig.look()
        await pause(50)
        XCTAssertEqual(rig.asked, [])
        XCTAssertEqual(rig.place.width, 1_001)
    }

    // MARK: 要多大

    /// 要的就是那台 Mac 给得出的：要这个给那个的话，画面对不上，又会重新要一次。
    func testTheSizeAskedForIsExactlyWhatThatMacGives() throws {
        func check(_ width: Double, _ height: Double, _ scale: Double) throws -> Bool {
            let asked = VirtualDisplayShape(followingWindow: CGSize(width: width, height: height), scale: scale)
            let given = try VirtualDisplayRequest.fitting(width: width, height: height, scale: scale, refreshRate: 60, isHDR: false)
            let again = try VirtualDisplayRequest.fitting(width: Double(asked.width), height: Double(asked.height), scale: Double(asked.scale), refreshRate: 60, isHDR: false)
            XCTAssertEqual([asked.width, asked.height, asked.scale], [given.width, given.height, given.scale], "\(width)×\(height)@\(scale)")
            XCTAssertEqual(again, given, "\(width)×\(height)@\(scale)")
            return testRun?.hasSucceeded == true
        }
        for scale in [1.0, 1.25, 1.5, 2, 3] {
            for width in [1, 640, 1_119.5, 3_838, 3_840, 3_841, 4_096, 4_097] + Array(stride(from: 320.0, through: 8_200, by: 97)) {
                for height in stride(from: 1.0, through: 8_200, by: 211) { guard try check(width, height, scale) else { return } }
            }
        }
        XCTAssertEqual(VirtualDisplayShape(followingWindow: CGSize(width: 1_728, height: 1_117), scale: 2), .window(1_728, 1_116))
        XCTAssertEqual(VirtualDisplayShape(followingWindow: .zero, scale: 1), .window(640, 480, scale: 1), "还没排好版")
    }

    // MARK: 收到 8 的倍数

    private func assertAligned(_ frame: NSRect, from start: NSRect? = nil, in area: NSRect = Rig.screen, _ expected: NSRect, _ why: String = "", line: UInt = #line) {
        XCTAssertEqual(DesktopSizeFollower.aligned(frame, picture: frame.size, draggedFrom: start, within: area), expected, why, line: line)
    }

    func testTheEdgeThatWasDraggedIsTheOneThatMoves() {
        let start = NSRect(x: 200, y: 200, width: 800, height: 600)
        assertAligned(NSRect(x: 200, y: 200, width: 803, height: 600), from: start, NSRect(x: 200, y: 200, width: 800, height: 600), "右边")
        assertAligned(NSRect(x: 197, y: 200, width: 803, height: 600), from: start, NSRect(x: 200, y: 200, width: 800, height: 600), "左边")
        assertAligned(NSRect(x: 200, y: 200, width: 800, height: 605), from: start, NSRect(x: 200, y: 200, width: 800, height: 608), "上边")
        assertAligned(NSRect(x: 200, y: 195, width: 800, height: 605), from: start, NSRect(x: 200, y: 192, width: 800, height: 608), "下边")
        assertAligned(NSRect(x: 195, y: 200, width: 805, height: 603), from: start, NSRect(x: 192, y: 200, width: 808, height: 600), "左上角")
        assertAligned(NSRect(x: 200, y: 200, width: 805, height: 605), NSRect(x: 200, y: 197, width: 808, height: 608), "没拖窗口边，拖的是分隔线：左上角不动")
        assertAligned(start, from: start, start)
    }

    /// 收的是画面的大小，标题栏和文件面板占的不算在内。
    func testOnlyThePictureIsAligned() {
        let frame = NSRect(x: 200, y: 200, width: 1_100, height: 752)
        XCTAssertEqual(DesktopSizeFollower.aligned(frame, picture: NSSize(width: 779, height: 700), draggedFrom: nil, within: Rig.screen), NSRect(x: 200, y: 196, width: 1_097, height: 756))
    }

    func testTheWindowIsNeverPushedOffTheScreen() {
        let area = NSRect(x: 0, y: 70, width: 1_512, height: 875)
        assertAligned(NSRect(x: 707, y: 200, width: 805, height: 600), in: area, NSRect(x: 704, y: 200, width: 808, height: 600), "贴着右边")
        assertAligned(NSRect(x: 100, y: 70, width: 800, height: 605), in: area, NSRect(x: 100, y: 70, width: 800, height: 608), "贴着程序坞")
        assertAligned(NSRect(x: 100, y: 340, width: 800, height: 605), from: NSRect(x: 100, y: 340, width: 800, height: 500), in: area, NSRect(x: 100, y: 337, width: 800, height: 608), "贴着菜单栏")
        // 人自己推到外面去的，不拉回来。
        assertAligned(NSRect(x: 1_000, y: 200, width: 805, height: 600), in: area, NSRect(x: 1_000, y: 200, width: 808, height: 600))
        // 什么样的都试一遍：每条边最多挪 4 点，在屏幕里的不出去。
        for x in stride(from: 0.0, to: 700, by: 33) {
            for width in stride(from: 640.0, through: 1_512 - x, by: 27) {
                for height in stride(from: 420.0, through: 875, by: 31) {
                    for (y, start) in [(70, nil), (945 - height, nil), (70, NSRect(x: x + 9, y: 70, width: width - 9, height: height - 9))] as [(Double, NSRect?)] {
                        let frame = NSRect(x: x, y: y, width: width, height: height), place = DesktopSizeFollower.aligned(frame, picture: frame.size, draggedFrom: start, within: area)
                        let moves = [place.minX - frame.minX, place.maxX - frame.maxX, place.minY - frame.minY, place.maxY - frame.maxY]
                        guard area.contains(place), moves.allSatisfy({ abs($0) <= 4 }) else { return XCTFail("\(frame) 变成 \(place)") }
                    }
                }
            }
        }
    }

    /// 系统分屏摆的，差一点就和旁边的窗口对不齐了。有的留一条窄边，有的不留。
    func testTiledWindowsAreLeftAlone() {
        let area = NSRect(x: 0, y: 70, width: 1_511, height: 877)
        for tiled in [NSRect(x: 0, y: 70, width: 755, height: 877), NSRect(x: 755, y: 70, width: 756, height: 877), NSRect(x: 8, y: 78, width: 743, height: 861),
                      NSRect(x: 0, y: 509, width: 1_511, height: 438), NSRect(x: 8, y: 78, width: 1_495, height: 427), area] { assertAligned(tiled, in: area, tiled) }
        assertAligned(NSRect(x: 0, y: 150, width: 755, height: 797), in: area, NSRect(x: 0, y: 147, width: 752, height: 800), "没撑满")
    }

    // MARK: 接在远程窗口上

    /// 窗口里除了画面，还有标题栏、工具栏和文件面板。
    func testOnlyThePictureAreaCounts() async throws {
        let did = Recorder<SessionAction>(), picture = StandInPicture()
        let model = RemoteSessionModel(id: .sample(1), hostName: "书房的 Mac mini", request: StreamRequest(virtualDisplay: .window(2_000, 1_000))) { did.record($0) }
        (model.phase, model.hasPicture, model.features) = (.connected, true, [.files, .virtualDisplay])
        var system = RemoteWindowController.System()
        (system.desktopSize.settling, system.desktopSize.isButtonDown) = (.milliseconds(20), { false })
        (system.layout.wasFullScreen, system.layout.rememberFullScreen) = ({ _ in false }, { _, _ in })
        // 以前摆过的窗口。从没摆过的，一打开应用会替人挑个大小。
        rememberPlace(of: NSWindow(contentRect: placeOnMainScreen(width: 900, height: 600), styleMask: .titled, backing: .buffered, defer: true), as: "PeaceDeskRemote-\(model.id)")
        let controller = RemoteWindowController(model: model, screenView: picture, noticeLifetime: { _ in .seconds(4) }, system: system), window = try XCTUnwrap(controller.window)
        defer { controller.close() }
        var asked: [VirtualDisplayShape?] { did.actions.compactMap { if case .show(let request) = $0 { request.virtualDisplay } else { nil } } }
        var whole: VirtualDisplayShape { VirtualDisplayShape(followingWindow: picture.bounds.size, scale: window.backingScaleFactor) }
        window.setContentSize(NSSize(width: 1_120, height: 704))
        controller.showWindow(nil)
        XCTAssertEqual(asked, [.window(1_120, 704, scale: Int(window.backingScaleFactor))], "窗口一开就要好，不等 0.3 秒")

        controller.perform(.toggleFiles)
        await expect("打开文件面板") {
            window.layoutIfNeeded()
            return asked.count == 2
        }
        XCTAssertLessThan(picture.bounds.width, 1_120 - 270)
        XCTAssertEqual(asked.last, whole)
        controller.perform(.toggleFiles)
        await expect("收起来") {
            window.layoutIfNeeded()
            return asked.count == 3
        }
        XCTAssertEqual(asked.last, asked.first)
        XCTAssertEqual(controller.state.windowShape(), whole, "从菜单里打开时，要的也是这个")
    }

    // MARK: 截图

    /// 选大小的那个菜单，还有没换成时的那句提示。平时跳过，要看时设 `PEACEDESK_SHOTS=<文件夹>` 再跑。
    func testScreenshots() throws {
        try XCTSkipIf(Offscreen.shotsFolder == nil, "没设 PEACEDESK_SHOTS")
        let model = RemoteSessionModel(id: .sample(1), hostName: "书房的 Mac mini")
        (model.phase, model.hasPicture, model.features) = (.connected, true, [.sound, .clipboard, .files, .virtualDisplay])
        model.displays = [.sample(1, "内建显示器", isMain: true), .sample(2, "外接显示器")]
        model.showing = 1
        let controller = RemoteWindowController(model: model, screenView: StandInPicture()), window = Offscreen(try XCTUnwrap(controller.window))
        defer { controller.close() }
        window.window.setContentSize(NSSize(width: 1_000, height: 624))
        func save(_ name: String, in item: String = "屏幕") throws {
            window.settle()
            Offscreen.save(try XCTUnwrap(window.window.toolbar?.items.first { $0.itemIdentifier.rawValue == Bundle.main.localizedString(forKey: item, value: nil, table: nil) } as? NSMenuToolbarItem).menu, as: "desktop-size-menu-\(name)")
        }
        try save("off")
        model.request.virtualDisplay = .window(1_000, 624)
        try save("on")
        model.request.virtualDisplay = VirtualDisplayShape(width: 1_512, height: 945, scale: 2)
        try save("same-size")
        model.displays.removeLast()
        try save("one-screen", in: "显示")
        model.request.virtualDisplay = .window(1_000, 624)
        model.problems = [.virtualDisplayFailed]
        window.save("desktop-size-failed")
    }
}

extension VirtualDisplayShape {
    /// 跟着窗口变的。
    static func window(_ width: Int, _ height: Int, scale: Int = 2) -> VirtualDisplayShape { VirtualDisplayShape(width: width, height: height, scale: scale, followsWindow: true) }
}

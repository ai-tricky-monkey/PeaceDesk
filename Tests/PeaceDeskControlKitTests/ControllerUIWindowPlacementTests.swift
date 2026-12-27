import AppKit
import PeaceDeskCore
import PeaceDeskLink
import XCTest
@testable import PeaceDeskControlKit

/// 远程窗口多大、放在哪：头一次打开替人挑好，小窗单独放。
@MainActor final class ControllerUIWindowPlacementTests: XCTestCase {
    private let did = Recorder<SessionAction>()
    private let picture = StandInPicture()
    private lazy var model = {
        let model = RemoteSessionModel(id: .sample(1), hostName: "书房的 Mac mini") { [did] in did.record($0) }
        model.phase = .connected
        model.features = [.sound, .clipboard, .files]
        model.hasPicture = true
        return model
    }()
    private let note = Notification(name: NSWindow.didMoveNotification)

    /// 这台 Mac 上能放窗口的地方。
    private var areas = [NSRect(x: 100, y: 50, width: 1500, height: 900)]
    private var miniPlace: NSRect?

    override func setUp() async throws { Offscreen.prepare() }

    private func makeController() -> RemoteWindowController {
        var layout = RemoteWindowLayout.System()
        layout.usableAreas = { [unowned self] _ in areas }
        layout.isFocused = { _ in true }
        layout.toggleFullScreen = { [unowned self] window in
            guard let controller = window.windowController as? RemoteWindowController else { return XCTFail("窗口没有主人") }
            if model.isFullScreen {
                controller.windowWillExitFullScreen(note)
                controller.windowDidExitFullScreen(note)
            } else {
                controller.windowWillEnterFullScreen(note)
                window.setFrame(NSRect(x: 0, y: 0, width: 1600, height: 1000), display: false)
                controller.windowDidEnterFullScreen(note)
            }
        }
        layout.wasFullScreen = { _ in false }
        layout.rememberFullScreen = { _, _ in }
        layout.miniPlace = { [unowned self] _ in miniPlace }
        layout.rememberMiniPlace = { [unowned self] in miniPlace = $1 }
        let controller = RemoteWindowController(model: model, screenView: picture, noticeLifetime: { _ in .seconds(4) }, system: .init(layout: layout))
        // 新窗口开在真的屏幕上，接着外接屏时那里可能是上面说的地方以外。
        if controller.window?.frameAutosaveName == "" { controller.window?.setFrameOrigin(NSPoint(x: 150, y: 80)) }
        return controller
    }

    private func screen(_ width: Int, _ height: Int, id: UInt32 = 1) -> DisplayInfo {
        DisplayInfo(id: id, name: "显示器", width: width, height: height, refreshRate: 60, scale: 2, isMain: id == 1, isVirtual: false, supportsHDR: false)
    }

    private func pictureSize(_ window: NSWindow) -> NSSize { window.contentView!.frame.size }

    // MARK: 头一次打开

    /// 照那块屏的形状，放到能用的地方的八成，居中。
    func testTheFirstWindowTakesTheShapeOfThatScreen() throws {
        for (width, height) in [(3840, 2160), (3024, 1964), (3440, 1440)] {
            model.displays = []
            let controller = makeController(), window = try XCTUnwrap(controller.window), before = window.frame, area = areas[0]
            controller.showWindow(nil)
            XCTAssertEqual(window.frame, before, "还不知道那块屏多大")
            XCTAssertEqual(window.frameAutosaveName, "", "这不是人摆的，不能记下来")
            model.displays = [screen(width, height)]
            Offscreen(window).settle()
            let shape = pictureSize(window)
            XCTAssertEqual(shape.width / shape.height, CGFloat(width) / CGFloat(height), accuracy: 0.01)
            XCTAssertTrue(abs(window.frame.width - area.width * 0.8) < 2 || abs(window.frame.height - area.height * 0.8) < 2, "\(window.frame)")
            XCTAssertLessThanOrEqual(window.frame.width, area.width * 0.8 + 1)
            XCTAssertLessThanOrEqual(window.frame.height, area.height * 0.8 + 1)
            XCTAssertEqual(window.frame.midX, area.midX, accuracy: 1)
            XCTAssertEqual(window.frame.midY, area.midY, accuracy: 1)
            XCTAssertNotEqual(window.frameAutosaveName, "", "从现在起记着")
            controller.close()
        }
    }

    /// 竖着的屏、很小的屏幕，也不能小到放不下说明和按钮；大小离谱的不理会。
    func testTheFirstWindowIsNeverTooSmallOrTooTall() throws {
        for (display, area) in [(screen(1080, 1920), areas[0]), (screen(3840, 2160), NSRect(x: 0, y: 0, width: 700, height: 500))] {
            model.displays = [display]
            areas = [area]
            let controller = makeController(), window = try XCTUnwrap(controller.window)
            controller.showWindow(nil)
            XCTAssertGreaterThanOrEqual(pictureSize(window).width, 640)
            XCTAssertGreaterThanOrEqual(pictureSize(window).height, 420)
            XCTAssertLessThanOrEqual(window.frame.height, max(area.height * 0.8 + 1, 420 + window.frame.height - pictureSize(window).height))
            controller.close()
        }
        for (width, height) in [(0, 0), (-1, 100), (1, 100_000), (Int.max, 1)] {
            model.displays = [screen(width, height)]
            let controller = makeController(), before = controller.window!.frame
            controller.showWindow(nil)
            XCTAssertEqual(controller.window!.frame, before)
            controller.close()
        }
    }

    func testAWindowTheOwnerMovedIsLeftAlone() throws {
        let controller = makeController(), window = try XCTUnwrap(controller.window), place = NSRect(x: 200, y: 120, width: 900, height: 650)
        controller.showWindow(nil)
        window.setFrame(place, display: false)
        model.displays = [screen(3840, 2160)]
        Offscreen(window).settle()
        XCTAssertEqual(window.frame, place)
        XCTAssertNotEqual(window.frameAutosaveName, "", "人摆的要记住")
    }

    func testARememberedPlaceIsUsedAsItIs() throws {
        let last = makeController(), place = placeOnMainScreen(width: 800, height: 600)
        last.window!.setFrame(place, display: false)
        rememberPlace(of: last.window!, as: "PeaceDeskRemote-\(model.id)")
        last.close()
        model.displays = [screen(3840, 2160)]
        let controller = makeController(), window = try XCTUnwrap(controller.window)
        controller.showWindow(nil)
        Offscreen(window).settle()
        XCTAssertEqual(window.frame, place)
    }

    /// 全屏时拔掉了大窗口原来在的那块屏，出来时要放回看得见的地方。
    func testLeavingFullScreenAfterItsDisplayIsGoneLandsOnOneThatIsThere() throws {
        model.displays = [screen(3840, 2160)]
        let controller = makeController(), window = try XCTUnwrap(controller.window), before = window.frame
        controller.perform(.toggleFullScreen)
        XCTAssertTrue(model.isFullScreen)
        controller.perform(.toggleFullScreen)
        XCTAssertEqual(window.frame, before, "屏还在，就回原来的地方")

        controller.perform(.toggleFullScreen)
        areas = [NSRect(x: 5000, y: 0, width: 1500, height: 900)]
        controller.perform(.toggleFullScreen)
        XCTAssertFalse(model.isFullScreen)
        XCTAssertTrue(areas[0].contains(window.frame), "\(window.frame)")
    }

    // MARK: 小窗

    /// 同一个窗口换个样子：右下角、照画面的形状、没有工具栏、一直在最前面，切桌面、别的应用全屏都跟着。
    func testTheMiniWindowSitsInTheCornerAboveEverything() throws {
        model.displays = [screen(3840, 2160)]
        let controller = makeController(), window = try XCTUnwrap(controller.window), before = window.frame, area = areas[0]
        window.setFrameAutosaveName("PeaceDeskTest")
        controller.perform(.toggleMini)
        XCTAssertTrue(model.isMini)
        XCTAssertEqual(pictureSize(window), NSSize(width: 480, height: 270))
        XCTAssertEqual(window.frame.maxX, area.maxX - 16)
        XCTAssertEqual(window.frame.minY, area.minY + 16)
        XCTAssertEqual(window.toolbar?.isVisible, false)
        XCTAssertEqual(window.level, .floating)
        XCTAssertEqual(window.collectionBehavior, [.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary])
        XCTAssertEqual(window.contentAspectRatio.width / window.contentAspectRatio.height, 16 / 9, accuracy: 0.01)
        XCTAssertEqual(window.frameAutosaveName, "", "不能把大窗口的位置冲掉")
        XCTAssertEqual(did.take(), [], "还是同一个连接，不用告诉那台 Mac")

        controller.perform(.toggleMini)
        XCTAssertFalse(model.isMini)
        XCTAssertEqual(window.frame, before)
        XCTAssertEqual(window.toolbar?.isVisible, true)
        XCTAssertEqual(window.level, .normal)
        XCTAssertTrue(window.collectionBehavior.contains(.fullScreenPrimary))
        XCTAssertFalse(window.collectionBehavior.contains(.canJoinAllSpaces))
        XCTAssertEqual(window.contentMinSize, NSSize(width: 640, height: 420))
        XCTAssertEqual(window.contentAspectRatio, .zero, "大窗口想拉成什么样都行")
    }

    func testTheMiniWindowNeedsAPicture() {
        model.hasPicture = false
        let controller = makeController()
        controller.perform(.toggleMini)
        XCTAssertFalse(model.isMini)
    }

    /// 人拖到哪就记在哪，和大窗口的分开。那块屏拔掉了，就回到右下角。
    func testTheMiniWindowRemembersItsOwnPlace() throws {
        model.displays = [screen(3840, 2160)]
        let controller = makeController(), window = try XCTUnwrap(controller.window), place = NSRect(x: 300, y: 400, width: 640, height: 392)
        controller.perform(.toggleMini)
        XCTAssertNil(miniPlace, "没动过就不用记")
        window.setFrame(place, display: false)
        controller.windowDidMove(note)
        XCTAssertEqual(miniPlace, place)
        controller.perform(.toggleMini)
        window.setFrame(NSRect(x: 150, y: 80, width: 1000, height: 700), display: false)
        controller.windowDidMove(note)
        XCTAssertEqual(miniPlace, place, "大窗口挪动不算")
        controller.perform(.toggleMini)
        XCTAssertEqual(window.frame.origin, place.origin)
        XCTAssertEqual(pictureSize(window), NSSize(width: 640, height: 360))
        controller.perform(.toggleMini)
        areas = [NSRect(x: 5000, y: 0, width: 1500, height: 900)]
        controller.perform(.toggleMini)
        XCTAssertEqual(window.frame.maxX, areas[0].maxX - 16)
        // 大窗口原来那块屏也没了。
        controller.perform(.toggleMini)
        XCTAssertTrue(areas[0].contains(window.frame), "\(window.frame)")
    }

    /// 在小窗里换看一块竖着的屏，窗口要跟着变成竖的，不然两边全是黑的。
    func testTheMiniWindowFollowsTheShapeOfThePicture() throws {
        model.displays = [screen(3840, 2160), screen(1080, 1920, id: 2)]
        model.showing = 1
        let controller = makeController(), window = try XCTUnwrap(controller.window), offscreen = Offscreen(window)
        controller.perform(.toggleMini)
        let corner = window.frame.origin
        model.showing = 2
        offscreen.settle()
        XCTAssertEqual(pictureSize(window).width / pictureSize(window).height, 9 / 16, accuracy: 0.01)
        XCTAssertEqual(window.frame.origin, corner)
    }

    /// 全屏时先退出来再变小；回来时还是全屏。
    func testTheMiniWindowComesOutOfFullScreenAndGoesBack() throws {
        model.displays = [screen(3840, 2160)]
        let controller = makeController(), window = try XCTUnwrap(controller.window), before = window.frame
        controller.perform(.toggleFullScreen)
        controller.perform(.toggleMini)
        XCTAssertEqual([model.isFullScreen, model.isMini], [false, true])
        XCTAssertEqual(pictureSize(window).width, 480)
        XCTAssertEqual(window.toolbar?.isVisible, false)
        controller.perform(.toggleMini)
        XCTAssertEqual([model.isFullScreen, model.isMini], [true, false])
        controller.perform(.toggleFullScreen)
        XCTAssertEqual(window.frame, before, "最后还能回到最初的大小")
        // 在小窗里按全屏，就是要全屏。
        controller.perform(.toggleMini)
        controller.perform(.toggleFullScreen)
        XCTAssertEqual([model.isFullScreen, model.isMini], [true, false])
    }

    /// 名字相同的工具栏，新的会照着旧的来。
    func testANewWindowHasItsToolbarWhileAnotherHidesIt() throws {
        model.displays = [screen(3840, 2160)]
        let first = makeController()
        first.perform(.toggleMini)
        XCTAssertEqual(first.window?.toolbar?.isVisible, false)
        XCTAssertEqual(makeController().window?.toolbar?.isVisible, true)
        XCTAssertEqual(first.window?.toolbar?.isVisible, false)
    }

    /// 小窗只看不动：点击到不了画面，拖着它挪窗口，双击回到原来的大小。
    func testTheMiniWindowIsOnlyForWatching() throws {
        model.displays = [screen(3840, 2160)]
        let controller = makeController(), window = try XCTUnwrap(controller.window), before = window.frame
        controller.perform(.toggleMini)
        let content = try XCTUnwrap(window.contentView), cover = try XCTUnwrap(content.hitTest(NSPoint(x: 240, y: 135)) as? MiniCover)
        XCTAssertTrue(cover.acceptsFirstMouse(for: nil), "小窗多半在别的应用上面，第一下也要算")
        cover.mouseDown(with: NSEvent.mouseEvent(with: .leftMouseDown, location: NSPoint(x: 240, y: 135), modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                 eventNumber: 0, clickCount: 2, pressure: 1)!)
        XCTAssertFalse(model.isMini)
        XCTAssertEqual(window.frame, before)
        XCTAssertTrue(content.hitTest(NSPoint(x: 240, y: 135)) === picture)
        // 小窗的绿色按钮也是回到大窗口。
        controller.perform(.toggleMini)
        XCTAssertFalse(controller.windowShouldZoom(window, toFrame: areas[0]))
        XCTAssertFalse(model.isMini)
        XCTAssertTrue(controller.windowShouldZoom(window, toFrame: areas[0]))
    }

    /// 小窗里放不下文件面板，先收着。要文件就先回到大窗口。
    func testTheFilePanelWaitsWhileTheWindowIsMini() throws {
        model.displays = [screen(3840, 2160)]
        let controller = makeController(), window = try XCTUnwrap(controller.window), offscreen = Offscreen(window)
        let split = try XCTUnwrap(window.contentViewController?.children.first as? NSSplitViewController), panel = split.splitViewItems[1]
        controller.perform(.toggleFiles)
        offscreen.settle()
        XCTAssertFalse(panel.isCollapsed)
        controller.perform(.toggleMini)
        offscreen.settle()
        XCTAssertTrue(panel.isCollapsed)
        XCTAssertEqual(pictureSize(window).width, 480)
        controller.perform(.toggleMini)
        offscreen.settle()
        XCTAssertFalse(panel.isCollapsed, "回到大窗口，面板还在")
        controller.perform(.toggleFiles)
        controller.perform(.toggleMini)
        controller.perform(.toggleFiles)
        offscreen.settle()
        XCTAssertFalse(model.isMini)
        XCTAssertFalse(panel.isCollapsed)
    }

    /// 存几张图给人看。平时跳过，要看时设 `PEACEDESK_SHOTS=<文件夹>` 再跑。
    func testScreenshots() throws {
        try XCTSkipIf(Offscreen.shotsFolder == nil, "没设 PEACEDESK_SHOTS")
        let looks: [(name: String, dark: Bool, display: DisplayInfo, host: String)] = [
            ("mini", false, screen(3840, 2160), "书房的 Mac mini"), ("mini-dark", true, screen(3024, 1964), "书房的 Mac mini"),
            ("mini-tall-long-name", false, screen(1080, 1920), "工作室里那台名字特别特别长长到一行放不下的 Mac Studio（二楼靠窗）"),
        ]
        for look in looks {
            model = RemoteSessionModel(id: .sample(1), hostName: look.host)
            (model.phase, model.route, model.displays, model.hasPicture) = (.connected, ConnectionRoute(kind: .localNetwork, address: "192.0.2.10"), [look.display], true)
            model.statistics.roundTrip = 3.2
            let controller = makeController(), screen = Offscreen(controller.window!, dark: look.dark)
            controller.perform(.toggleMini)
            screen.save(look.name)
            controller.close()
        }
        for (name, unfinished, dark) in [("transfers", .resumable, false), ("transfers-dark", .resumable, true), ("transfers-starting-over", .startingOver, false),
                                         ("transfers-mixed", [.resumable, .startingOver], false), ("transfers-mixed-dark", [.resumable, .startingOver], true)] as [(String, UnfinishedFiles, Bool)] {
            let alert = RemoteWindowController.transferAlert(unfinished: unfinished)
            alert.layout()
            Offscreen(alert.window, dark: dark).save(name)
        }
    }

    // MARK: 换屏

    /// 和「屏幕」菜单里的次序一样。没有的那块按了没反应。
    func testNumbersPickAScreen() {
        model.displays = [screen(3840, 2160), screen(1080, 1920, id: 2)]
        let controller = makeController()
        controller.perform(.showDisplay(2))
        XCTAssertEqual(model.request.display, 2)
        XCTAssertEqual(did.take().count, 1, "只发一条")
        for number in [0, 3, 9] { controller.perform(.showDisplay(number)) }
        XCTAssertEqual(did.take(), [])
        // 正照这台 Mac 的大小建着一块屏时，它不算在里面；选了真的，那块就不要了。
        model.displays.append(DisplayInfo(id: 9, name: "虚拟屏", width: 1920, height: 1080, refreshRate: 60, scale: 2, isMain: false, isVirtual: true, supportsHDR: false))
        model.request.virtualDisplay = VirtualDisplayShape(width: 1920, height: 1080, scale: 2)
        _ = did.take()
        controller.perform(.showDisplay(3))
        XCTAssertEqual(did.take(), [])
        controller.perform(.showDisplay(1))
        XCTAssertNil(model.request.virtualDisplay)
        XCTAssertEqual(model.request.display, 1)
        model.phase = .reconnecting(since: .now)
        controller.perform(.showDisplay(2))
        XCTAssertEqual(model.request.display, 1, "断着的时候换不了")
    }
}

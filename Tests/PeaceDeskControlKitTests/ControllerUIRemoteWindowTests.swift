import AppKit
import PeaceDeskCore
import PeaceDeskLink
import PeaceDeskShare
import SwiftUI
import XCTest
@testable import PeaceDeskControlKit

/// 远程窗口：点击穿透、拖入文件、最小化和关闭。标题、工具栏和菜单在 `ControllerUIToolbarTests`。
@MainActor final class ControllerUIRemoteWindowTests: XCTestCase {
    private let did = Recorder<SessionAction>()
    private let didFiles = Recorder<FileAction>()
    private let picture = StandInPicture()
    private lazy var model = makeModel()
    private lazy var controller = RemoteWindowController(model: model, screenView: picture, noticeLifetime: { _ in .milliseconds(150) })
    private lazy var screen = Offscreen(controller.window!)

    private func makeModel() -> RemoteSessionModel {
        let model = RemoteSessionModel(id: .sample(1), hostName: "书房的 Mac mini") { [did] in did.record($0) }
        (model.phase, model.hasPicture) = (.connected, true)
        model.route = ConnectionRoute(kind: .localNetwork, address: "192.0.2.10")
        model.features = [.sound, .clipboard, .files, .virtualDisplay]
        model.displays = [.sample(1, "内建显示器", isMain: true), .sample(2, "外接显示器", supportsHDR: true)]
        model.showing = 1
        model.hasPicture = true
        model.files.perform = { [didFiles] in didFiles.record($0) }
        return model
    }

    private var window: NSWindow { screen.window }

    override func setUp() async throws { Offscreen.prepare() }

    // MARK: 工具栏

    private func item(_ name: String, file: StaticString = #filePath, line: UInt = #line) throws -> NSToolbarItem {
        try XCTUnwrap(window.toolbar?.items.first { $0.itemIdentifier.rawValue == name && !$0.isHidden }, "工具栏上没有「\(name)」", file: file, line: line)
    }

    private func click(_ name: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let item = try item(name, file: file, line: line)
        XCTAssertTrue(item.isEnabled, "「\(name)」点不了", file: file, line: line)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item), file: file, line: line)
        screen.settle()
    }

    // MARK: 点击和键盘归画面

    private func target(at point: NSPoint) -> NSView? { window.contentView?.hitTest(point) }

    func testClicksReachThePictureExceptOnButtons() throws {
        model.phase = .reconnecting(since: .now)
        screen.settle()
        let button = try XCTUnwrap(screen.buttons.first { $0.label == "现在重试" })
        XCTAssertTrue(target(at: NSPoint(x: button.frame.midX, y: button.frame.midY)) is RemoteOverlayView)
        // 说明本身、暗掉的地方和角落都要穿过去。
        XCTAssertTrue(target(at: NSPoint(x: button.frame.midX, y: button.frame.maxY + 30)) === picture)
        XCTAssertTrue(target(at: NSPoint(x: 5, y: 5)) === picture)
        // 按钮没了，原来的位置也要还给画面。
        model.phase = .connected
        model.showsStatistics = true
        screen.settle()
        XCTAssertTrue(target(at: NSPoint(x: button.frame.midX, y: button.frame.midY)) === picture)
    }

    /// 提示和整层一起拿掉后再露出来，提示上的按钮原来占的地方也要还给画面。
    func testClicksReachThePictureWhereATipUsedToBe() throws {
        model.problems = [.lockFailed]
        screen.settle()
        let button = try XCTUnwrap(screen.buttons.first { $0.label == "现在锁屏" }).frame
        XCTAssertTrue(target(at: NSPoint(x: button.midX, y: button.midY)) is RemoteOverlayView)
        model.problems = []
        screen.settle()
        model.showsStatistics = true
        screen.settle()
        XCTAssertTrue(target(at: NSPoint(x: button.midX, y: button.midY)) === picture)
    }

    func testKeyboardGoesToThePictureOnlyWhileThereIsOne() {
        XCTAssertTrue(window.firstResponder === picture)
        model.hasPicture = false
        screen.settle()
        XCTAssertFalse(window.firstResponder === picture, "连上了，画面还没来")
        model.hasPicture = true
        screen.settle()
        XCTAssertTrue(window.firstResponder === picture)
        model.phase = .reconnecting(since: .now)
        screen.settle()
        XCTAssertFalse(window.firstResponder === picture, "断开后回车要归「现在重试」")
        model.phase = .connected
        screen.settle()
        XCTAssertTrue(window.firstResponder === picture)
    }

    /// 画面会吞掉所有按键。断开后回车要真的走到「现在重试」，不能还留在画面里。
    func testReturnReachesTheButtonOnceThePictureIsGone() {
        func pressReturn() { window.sendEvent(.pressing("\r", code: 36, in: window)) }
        pressReturn()
        XCTAssertEqual(picture.typed, ["\r"])
        model.phase = .reconnecting(since: .now)
        screen.settle()
        XCTAssertTrue(screen.wait {
            pressReturn()
            return did.take() == [.reconnect]
        })
        XCTAssertEqual(picture.typed, ["\r"])
    }

    /// 正在文件面板里打字，画面回来了也不能把键盘抢走。
    func testKeyboardStaysInTheFilePanelWhenThePictureComesBack() throws {
        model.files.isShown = true
        screen.settle()
        let split = try XCTUnwrap(window.contentViewController?.children.first as? NSSplitViewController), field = NSTextField()
        split.splitViewItems[1].viewController.view.addSubview(field)
        XCTAssertTrue(window.makeFirstResponder(field))
        let typing = window.firstResponder
        for phase in [ConnectionPhase.reconnecting(since: .now), .connected] {
            model.phase = phase
            screen.settle()
            XCTAssertTrue(window.firstResponder === typing, "\(phase)")
        }
    }

    /// 键盘停在文件列表里时收起面板，不能丢在没人接的地方。
    func testKeyboardComesBackWhenTheFilePanelIsCollapsed() throws {
        let split = try XCTUnwrap(window.contentViewController?.children.first as? NSSplitViewController), overlay = try XCTUnwrap(picture.superview?.subviews.first { $0 is RemoteOverlayView })
        for (phase, owner) in [(ConnectionPhase.connected, picture), (.reconnecting(since: .now), overlay)] {
            model.phase = phase
            for collapse in [{ self.model.files.isShown = false }, { split.splitViewItems[1].isCollapsed = true }] {
                model.files.isShown = true
                screen.settle()
                window.makeFirstResponder(nil)
                collapse()
                screen.settle()
                XCTAssertTrue(window.firstResponder === owner, "\(phase)")
            }
        }
    }

    func testNoticeFadesByItself() {
        _ = screen
        model.notice = "剪贴板内容太大，没有同步"
        screen.settle()
        XCTAssertNotNil(model.notice)
        XCTAssertTrue(screen.wait { model.notice == nil })
    }

    /// 说的是要去哪里打开哪个开关，原来和短的一样 4 秒就没了，来不及读完。
    func testANoticeStaysAsLongAsItTakesToRead() throws {
        XCTAssertEqual(RemoteWindowController.timeToRead("解锁命令已拷贝"), .seconds(4))
        let instructions = try XCTUnwrap(ClipboardEvent.skippedByPeer(.accessDenied).notice)
        XCTAssertGreaterThan(RemoteWindowController.timeToRead(instructions), .seconds(8))
    }

    // MARK: 声音

    /// 改的是存下来的设置，下次连上还是这样，所以关了要说怎么开回来。
    func testTheSoundIsSwitchedWithTheKeyboard() {
        controller.perform(.toggleSound)
        XCTAssertFalse(model.request.playsSound)
        XCTAssertEqual(model.notice, "那台 Mac 的声音关了，再按 ⌃⌥⌘S 打开")
        controller.perform(.toggleSound)
        XCTAssertTrue(model.request.playsSound)
        XCTAssertEqual(model.notice, "那台 Mac 的声音开了")
        XCTAssertEqual(did.take().count, 2)
        model.features = []
        controller.perform(.toggleSound)
        XCTAssertEqual(model.notice, "那台 Mac 还不能传声音")
        // 没连着的时候，说不准它会不会。
        (model.phase, model.notice) = (.reconnecting(since: .now), nil)
        controller.perform(.toggleSound)
        XCTAssertNil(model.notice)
        XCTAssertTrue(model.request.playsSound)
        XCTAssertEqual(did.take(), [])
    }

    /// 连着按几下，前面说的已经不是真的了：不能还挂着，也不能排在后面再说一遍。
    func testOnlyWhatIsTrueAboutTheSoundIsSaid() {
        var tip: String? { controller.state.tips.current?.title }
        _ = screen
        for isOn in [false, true, false] {
            controller.perform(.toggleSound)
            screen.settle()
            XCTAssertEqual(tip, isOn ? "那台 Mac 的声音开了" : "那台 Mac 的声音关了，再按 ⌃⌥⌘S 打开")
        }
        // 从「更多」里打开也一样。
        model.request.playsSound = true
        screen.settle()
        XCTAssertNil(tip)
    }

    // MARK: 文件

    func testFilePanelOpensTheHomeFolderOnce() throws {
        // 会话处理时会读模型，读过的一变，窗口就会再看一遍要不要打开。
        model.files.perform = { [didFiles, model] action in
            didFiles.record(action)
            _ = (model.files.isLoading, model.files.problem)
        }
        try click("文件")
        XCTAssertTrue(model.files.isShown)
        XCTAssertEqual(didFiles.take(), [.open(path: nil)])
        // 打不开时不能一直自己重试。
        model.files.isLoading = true
        screen.settle()
        model.files.isLoading = false
        model.files.problem = "没有权限"
        screen.settle()
        XCTAssertEqual(didFiles.take(), [])
        model.files.path = "/Users/demo"
        try click("文件")
        try click("文件")
        XCTAssertEqual(didFiles.take(), [], "再打开时停在上次看的地方")
    }

    /// 面板从宽度 0 展开，那一刻文字挤成一竖条，高得能把窗口撑大。
    func testOpeningTheFilePanelKeepsTheWindowSize() throws {
        let size = window.frame.size
        for _ in 0..<2 {
            try click("文件")
            screen.wait(upTo: 0.1)
            XCTAssertEqual(window.frame.size, size)
        }
        window.setContentSize(window.contentMinSize)
        let smallest = window.frame.size
        try click("文件")
        screen.wait(upTo: 0.1)
        XCTAssertEqual(window.frame.size, smallest)
    }

    /// 把分隔线拖到头也会收起面板，工具栏上的状态要跟着变。
    func testCollapsingThePanelByHandIsNoticed() throws {
        try click("文件")
        let split = try XCTUnwrap(window.contentViewController?.children.first as? NSSplitViewController)
        XCTAssertFalse(split.splitViewItems[1].isCollapsed)
        split.splitViewItems[1].isCollapsed = true
        screen.settle()
        XCTAssertFalse(model.files.isShown)
    }

    private func drag(_ urls: [URL]) -> DragStub {
        let drag = DragStub(urls)
        addTeardownBlock { @MainActor in drag.draggingPasteboard.releaseGlobally() }
        return drag
    }

    /// 刚从画面里拖出来的又拖回来，不能当成要发过去。
    func testFilesDraggedOutOfThePictureAreNotSentBack() throws {
        let area = try XCTUnwrap(window.contentView), drag = drag([URL(fileURLWithPath: "/tmp/甲.txt")])
        drag.draggingSource = DragOut(folder: ClipboardFolder(root: URL(filePath: "/tmp/没有"), pasteboard: drag.draggingPasteboard.name), system: .standIn(), list: { _ in throw CancellationError() },
                                      fetch: { _, _, _ in throw CancellationError() }, taken: { _ in }, released: {}, show: { _ in }, notify: { _ in })
        XCTAssertEqual(area.draggingEntered(drag), [])
        XCTAssertEqual(area.draggingUpdated(drag), [])
        drag.draggingSource = nil
        XCTAssertEqual(area.draggingUpdated(drag), .copy)
        area.draggingEnded(drag)
    }

    func testDroppedFilesAreSent() throws {
        let area = try XCTUnwrap(window.contentView), files = [URL(fileURLWithPath: "/tmp/甲.txt"), URL(fileURLWithPath: "/tmp/乙")], drag = drag(files)
        XCTAssertTrue(area.registeredDraggedTypes.contains(.fileURL))
        XCTAssertEqual(area.draggingEntered(drag), .copy)
        XCTAssertEqual(area.draggingUpdated(drag), .copy)
        screen.settle()
        XCTAssertTrue(screen.says("松手就存到"))
        XCTAssertTrue(area.performDragOperation(drag))
        area.draggingEnded(drag)
        screen.settle()
        XCTAssertEqual(didFiles.take().first, .send(files))
        XCTAssertFalse(screen.says("松手就存到"))
    }

    func testFilesAreRefusedWhenTheyCannotBeSent() throws {
        let area = try XCTUnwrap(window.contentView)
        XCTAssertEqual(area.draggingEntered(drag([])), [])
        XCTAssertEqual(area.draggingEntered(drag([URL(string: "https://example.net/a.txt")!])), [], "网址不是文件")
        let file = drag([URL(fileURLWithPath: "/tmp/甲.txt")])
        XCTAssertEqual(area.draggingEntered(file), .copy)
        // 拖到一半断线了。
        model.phase = .reconnecting(since: .now)
        screen.settle()
        XCTAssertEqual(area.draggingUpdated(file), [])
        XCTAssertFalse(area.performDragOperation(file))
        // 还没松手又连上了。
        model.phase = .connected
        XCTAssertEqual(area.draggingUpdated(file), .copy)
        screen.settle()
        XCTAssertTrue(screen.says("松手就存到"))
        area.draggingExited(file)
        model.features = []
        screen.settle()
        XCTAssertEqual(area.draggingEntered(file), [])
        XCTAssertFalse(screen.says("松手就存到"))
        XCTAssertEqual(didFiles.take(), [])
    }

    // MARK: 最小化、关闭

    func testMinimisingPausesThePicture() {
        controller.windowDidMiniaturize(Notification(name: NSWindow.didMiniaturizeNotification))
        XCTAssertFalse(model.request.isWatching)
        controller.windowDidDeminiaturize(Notification(name: NSWindow.didDeminiaturizeNotification))
        XCTAssertTrue(model.request.isWatching)
        XCTAssertEqual(did.take().count, 2)
    }

    /// 「我的 Mac」里点「回到窗口」走这里。
    func testShowingBringsTheWindowBackFromTheDock() {
        let docked = DockedWindow()
        controller.window = docked
        controller.showWindow(nil)
        XCTAssertEqual(docked.asked, ["从程序坞出来", "到最前面"])
    }

    /// 上次是在最小化时退出的，存下来的设置就是「不看画面」。新开的窗口不能照着它一直黑着。
    func testANewWindowAlwaysAsksForThePicture() {
        model.request.isWatching = false
        _ = controller
        XCTAssertTrue(model.request.isWatching)
    }

    /// 断开就是关窗口：告别由应用在 `onClose` 里做，这里不再另外说一遍，也不留一张「已断开」。
    func testDisconnectingClosesTheWindow() {
        var closed = 0
        controller.onClose = { closed += 1 }
        _ = screen
        controller.disconnect()
        XCTAssertEqual(closed, 1)
        XCTAssertEqual(did.take(), [])
    }

    /// 关窗口会把传到一半的文件停下，先问一句。
    func testClosingAsksWhileFilesAreStillMoving() {
        var asked: [(unfinished: UnfinishedFiles, answer: @MainActor (RemoteWindowController.TransferChoice) -> Void)] = [], closed = 0
        let system = RemoteWindowController.System(askAboutTransfers: { asked.append(($1, $2)) })
        let controller = RemoteWindowController(model: model, screenView: picture, noticeLifetime: { _ in .seconds(4) }, system: system), window = controller.window!
        controller.onClose = { closed += 1 }
        func transfer(_ state: FilePanelModel.Transfer.State) -> FilePanelModel.Transfer { .init(name: "a.zip", direction: .toHost, state: state) }
        model.files.transfers = [transfer(.running(bytesPerSecond: 1)), transfer(.waitingToResume), transfer(.finished), transfer(.failed(reason: "")), transfer(.cancelled)]
        window.performClose(nil)
        controller.disconnect()
        XCTAssertEqual(asked.map(\.unfinished), [.resumable, .resumable], "关窗口和断开都要问")
        asked[0].answer(.cancel)
        XCTAssertEqual(closed, 0)
        asked[1].answer(.disconnect)
        XCTAssertEqual(closed, 1, "已经说了断开，不再问一遍")
        model.files.transfers = [transfer(.finished)]
        XCTAssertTrue(controller.windowShouldClose(window))
        model.files.transfers = [transfer(.waitingToResume)]
        model.phase = .ended(.unreachable)
        XCTAssertTrue(controller.windowShouldClose(window), "会话已经结束，关不关窗口文件都停着")
        XCTAssertEqual(asked.count, 2)
    }

    /// 复制粘贴的文件不在文件面板里，关窗口一样会停，而且下次只能从头传。
    func testClosingAsksAboutCopiedFilesToo() {
        var asked: [UnfinishedFiles] = []
        let system = RemoteWindowController.System(askAboutTransfers: { _, unfinished, _ in asked.append(unfinished) })
        let controller = RemoteWindowController(model: model, screenView: picture, noticeLifetime: { _ in .seconds(4) }, system: system), window = controller.window!
        for files in [.sending(count: 1, progress: 0.6, pastes: false), .fetching(count: 3, progress: 0.2)] as [CopiedFilesStatus] {
            asked = []
            model.copiedFiles = files
            XCTAssertFalse(controller.windowShouldClose(window))
            XCTAssertEqual(asked, [.startingOver])
        }
        model.copiedFiles = .notFetched(FileCopy(id: UUID(), count: 1, bytes: nil))
        XCTAssertTrue(controller.windowShouldClose(window), "还没取，没有什么会停下")
        model.copiedFiles = .sending(count: 1, progress: 0.6, pastes: false)
        model.phase = .ended(.unreachable)
        XCTAssertTrue(controller.windowShouldClose(window))
    }

    /// 正问着的时候，窗口缩不小也退不出全屏，所以快捷键先等着，也不再叠一张。
    func testTheQuestionComesFirst() {
        final class AskingWindow: NSWindow { override var attachedSheet: NSWindow? { self } }
        var asked = 0
        let controller = RemoteWindowController(model: model, screenView: picture, noticeLifetime: { _ in .seconds(4) }, system: .init(askAboutTransfers: { _, _, _ in asked += 1 }))
        let item = NSMenuItem(), asking = AskingWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        asking.isReleasedWhenClosed = false
        item.representedObject = PeaceDeskShortcut.toggleFullScreen
        XCTAssertTrue(controller.validateMenuItem(item))
        controller.window = asking
        XCTAssertFalse(controller.validateMenuItem(item))
        model.files.transfers = [.init(name: "a.zip", direction: .toHost, state: .waitingToResume)]
        XCTAssertFalse(controller.windowShouldClose(asking))
        XCTAssertEqual(asked, 0)
    }

    /// 全屏时没有工具栏。还差什么也要说得出来，和工具栏上的「终端」一样。
    func testTheTerminalShortcutSaysWhatIsMissing() throws {
        var shown: [String] = []
        let system = RemoteWindowController.System(showPopover: { popover, _ in
            let window = NSWindow(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentViewController = popover.contentViewController
            shown = Offscreen(window).texts
        })
        let controller = RemoteWindowController(model: model, screenView: picture, noticeLifetime: { _ in .seconds(4) }, system: system)
        for (isRemoteLoginOn, isKeyAuthorized) in [(false, false), (false, true), (true, false)] {
            model.terminal = TerminalAccess(userName: "demo", hostKeys: [], isRemoteLoginOn: isRemoteLoginOn, isKeyAuthorized: isKeyAuthorized)
            shown = []
            controller.perform(.openTerminal)
            XCTAssertEqual(did.take(), [])
            XCTAssertEqual(shown.contains { $0.contains("远程登录") }, !isRemoteLoginOn, "\(shown)")
            XCTAssertFalse(shown.isEmpty)
        }
        model.terminal = TerminalAccess(userName: "demo", hostKeys: [], isRemoteLoginOn: true, isKeyAuthorized: true)
        shown = []
        controller.perform(.openTerminal)
        XCTAssertEqual(did.take(), [.openTerminal])
        XCTAssertEqual(shown, [])
    }

    func testClosingTellsTheAppOnce() {
        var closed = 0
        // 应用收尾时多半会再关一次，那一次不算。
        controller.onClose = { [weak controller] in
            closed += 1
            if closed < 5 { controller?.close() }
        }
        window.close()
        XCTAssertEqual(closed, 1)
        // 同一个窗口又打开、又关掉，要重新算。
        controller.windowWillClose(Notification(name: NSWindow.willCloseNotification))
        XCTAssertEqual(closed, 2)
    }

    /// 应用在 `onClose` 里再关一次窗口，然后就把控制器放掉，那时还在按钮的动作里面。
    func testClosingWhileTheAppLetsGo() {
        let fromTheCard: (NSWindow) -> Void = { Offscreen($0).press("关闭窗口") }, withTheRedButton: (NSWindow) -> Void = { $0.standardWindowButton(.closeButton)?.performClick(nil) }
        for close in [fromTheCard, withTheRedButton] {
            var held: RemoteWindowController?
            weak var gone: RemoteWindowController?
            model.phase = .ended(.unreachable)
            autoreleasepool {
                held = RemoteWindowController(model: model, screenView: picture)
                gone = held
                held?.onClose = {
                    let closing = held
                    held = nil
                    closing?.close()
                }
                close(held!.window!)
            }
            XCTAssertNil(held)
            let end = Date.now.addingTimeInterval(2)
            while gone != nil, Date.now < end { autoreleasepool { _ = RunLoop.main.run(mode: .default, before: Date.now.addingTimeInterval(0.01)) } }
            XCTAssertNil(gone)
        }
    }

    /// 窗口里有模型、菜单、弹出框和好几个回调，任何一个绕回来都会让会话一直占着。
    func testNothingIsLeftAfterClosing() {
        weak var weakController: RemoteWindowController?
        weak var weakModel: RemoteSessionModel?
        weak var weakWindow: NSWindow?
        autoreleasepool {
            let model = makeModel(), controller = RemoteWindowController(model: model, screenView: NSView()), screen = Offscreen(controller.window!)
            model.files.isShown = true
            model.showsStatistics = true
            screen.settle()
            (weakController, weakModel, weakWindow) = (controller, model, controller.window)
            controller.close()
            screen.settle()
        }
        let end = Date.now.addingTimeInterval(2)
        while weakController != nil || weakModel != nil || weakWindow != nil, Date.now < end { autoreleasepool { _ = RunLoop.main.run(mode: .default, before: Date.now.addingTimeInterval(0.01)) } }
        XCTAssertNil(weakController)
        XCTAssertNil(weakWindow)
        XCTAssertNil(weakModel)
    }

    // MARK: 大小

    func testWindowCanGoFullScreenAndThePictureFillsIt() {
        XCTAssertTrue(window.collectionBehavior.contains(.fullScreenPrimary))
        XCTAssertTrue(window.styleMask.isSuperset(of: [.resizable, .miniaturizable, .closable]))
        XCTAssertEqual(picture.bounds.size, NSSize(width: 1120, height: 700))
        XCTAssertEqual(picture.convert(picture.bounds, to: window.contentView), window.contentView?.bounds)
        window.setContentSize(NSSize(width: 900, height: 600))
        screen.settle()
        XCTAssertEqual(picture.convert(picture.bounds, to: window.contentView), window.contentView?.bounds)
    }

    /// 窗口最小、文件面板也开着，是画面最窄的时候。说明和按钮不能跑到外面去，也不能挤成一条。
    func testEverythingFitsInTheSmallestPicture() throws {
        func frame(_ name: String) throws -> NSRect { try XCTUnwrap(screen.elements.first { $0.label == name || $0.value == name }, name).frame }
        let buttons = ["其他办法…", "关闭窗口", "重新连接"]
        model.phase = .ended(.unreachable)
        screen.settle()
        model.files.isShown = true
        window.setContentSize(window.contentMinSize)
        screen.settle()
        let area = picture.convert(picture.bounds, to: nil)
        XCTAssertLessThan(area.width, 400)
        for name in buttons {
            XCTAssertTrue(area.contains(try frame(name)), name)
            XCTAssertGreaterThanOrEqual(try frame(name).width, (name as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 13)]).width - 1, "「\(name)」被截断了")
        }
        model.phase = .connected
        model.screen = .loginWindow
        model.showsStatistics = true
        screen.settle()
        let tip = try frame("停在登录窗口，这里输不进密码"), button = try frame("打开屏幕共享")
        XCTAssertTrue(area.contains(tip))
        XCTAssertTrue(area.contains(button))
        XCTAssertGreaterThan(tip.width, 120)
    }

    /// 刚关掉又重连时，旧窗口可能还没释放，新窗口也要停在上次的地方。
    func testEveryWindowOfTheSameMacOpensWhereItWasLeft() {
        let model = RemoteSessionModel(id: .sample(77), hostName: "书房的 Mac mini"), place = placeOnMainScreen(width: 800, height: 600)
        let first = RemoteWindowController(model: model, screenView: NSView())
        first.window!.setFrame(place, display: false)
        rememberPlace(of: first.window!, as: "PeaceDeskRemote-\(model.id)")
        first.close()
        let second = RemoteWindowController(model: model, screenView: NSView())
        XCTAssertEqual(second.window!.frame, place)
        XCTAssertNotEqual(second.window!.frameAutosaveName, "", "这一个的位置也要接着记")
        // 别的 Mac 有自己的位置。
        XCTAssertNotEqual(RemoteWindowController(model: makeModel(), screenView: NSView()).window!.frame, place)
    }
}

/// 代替别人写的画面视图。
final class StandInPicture: NSView {
    private(set) var typed: [String] = []
    override var acceptsFirstResponder: Bool { true }
    override func keyDown(with event: NSEvent) { typed.append(event.characters ?? "") }

    /// 画一个假桌面，截图时能看出提示盖在画面上是什么样。
    override func draw(_ dirtyRect: NSRect) {
        NSGradient(colors: [NSColor(red: 0.24, green: 0.42, blue: 0.62, alpha: 1), NSColor(red: 0.78, green: 0.62, blue: 0.52, alpha: 1)])?.draw(in: bounds, angle: 70)
        NSColor.white.withAlphaComponent(0.35).setFill()
        NSRect(x: 0, y: bounds.height - 24, width: bounds.width, height: 24).fill()
        for (index, x) in [0.08, 0.42].enumerated() {
            let page = NSRect(x: bounds.width * x, y: bounds.height * (0.2 + 0.08 * Double(index)), width: bounds.width * 0.46, height: bounds.height * 0.6)
            NSColor(white: index == 0 ? 0.97 : 0.14, alpha: 1).setFill()
            NSBezierPath(roundedRect: page, xRadius: 10, yRadius: 10).fill()
            NSColor(white: index == 0 ? 0.7 : 0.45, alpha: 1).setFill()
            for line in 0..<Int(page.height / 22) { NSRect(x: page.minX + 24, y: page.minY + 18 + Double(line) * 20, width: page.width * (0.35 + 0.1 * Double(line * 7 % 5)), height: 7).fill() }
        }
    }
}

/// 一次拖放。只用自己的剪贴板，不碰系统通用的那个。
@MainActor final class DragStub: NSObject, @MainActor NSDraggingInfo {
    let draggingPasteboard = NSPasteboard.withUniqueName()
    let draggingDestinationWindow: NSWindow? = nil
    let draggingSourceOperationMask: NSDragOperation = [.copy, .move]
    var draggingLocation = NSPoint.zero
    let draggedImageLocation = NSPoint.zero
    let draggedImage: NSImage? = nil
    var draggingSource: Any?
    let draggingSequenceNumber = 1
    var draggingFormation: NSDraggingFormation = .none
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 0
    let springLoadingHighlight: NSSpringLoadingHighlight = .none

    init(_ urls: [URL]) { draggingPasteboard.writeObjects(urls.map { $0 as NSURL }) }

    func slideDraggedImage(to screenPoint: NSPoint) {}
    func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass],
                                searchOptions: [NSPasteboard.ReadingOptionKey: Any], using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
    func resetSpringLoading() {}
}

extension DisplayInfo {
    static func sample(_ id: UInt32, _ name: String, isMain: Bool = false, isVirtual: Bool = false, supportsHDR: Bool = false) -> DisplayInfo {
        DisplayInfo(id: id, name: name, width: 3024, height: 1964, refreshRate: 60, scale: 2, isMain: isMain, isVirtual: isVirtual, supportsHDR: supportsHDR)
    }
}

import AppKit
@testable import PeaceDeskControlKit
import PeaceDeskCore
@testable import PeaceDeskLink
import PeaceDeskShare
import PeaceDeskTestKit
import XCTest

/// 那台 Mac 的几块屏各开一个窗口。被控端在 127.0.0.1 上，窗口从不显示，所以谁在前面由测试说了算。
@MainActor final class ExtraScreensTests: XCTestCase {
    @MainActor final class Rig {
        let desktop: RemoteDesktop, host: LoopbackHost, network: TestNetwork
        let main: RemoteWindowController
        /// 带到前面过的窗口，一次一个。
        private(set) var shown: [ExtraWindowController] = []
        private let front: Front

        /// 在前面的窗口。
        @MainActor final class Front { weak var window: NSWindow? }

        init(host: LoopbackHost, me: DeviceIdentity, local: StandInDevices, patience: RemoteSession.Patience) throws {
            let front = Front()
            var devices = local.devices
            devices.screen.isFocused = { $0 === front.window }
            (self.host, self.front) = (host, front)
            network = try TestNetwork(to: host, as: me)
            desktop = try RemoteDesktop(host: SavedHost(peer: host.peer), path: network.path, patience: patience, devices: devices, onAction: { _ in }, onPhase: { _ in })
            main = RemoteWindowController(model: desktop.model, screenView: desktop.screen)
            desktop.extraScreens.patience = .init(untilFrontSettles: .milliseconds(50), untilGone: .milliseconds(400))
            desktop.extraScreens.show = { [weak self] in
                guard let self else { return }
                if let window = $0 as? ExtraWindowController { shown.append(window) }
                bringToFront($0.window!)
            }
            bringToFront(main.window!)
        }

        /// 从没显示过的窗口拿不到焦点，照系统的次序说一遍。
        func bringToFront(_ window: NSWindow) {
            let old = front.window
            front.window = window
            if let old, old !== window { NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: old) }
            NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        }

        var isMainInFront: Bool { front.window === main.window }
        var model: RemoteSessionModel { desktop.model }
        var machine: FakeHostMachine { host.machine }
        var isReconnecting: Bool { if case .reconnecting = model.phase { true } else { false } }
        /// 那台 Mac 正在采哪几块屏。
        var captured: [UInt32] { machine.now.captures.keys.sorted() }
        /// 那台 Mac 上每块屏一秒几张。
        var rates: [UInt32: Int] { machine.now.captures.mapValues(\.framesPerSecond) }

        /// 开一个窗口，等到有画面。
        func open(_ display: UInt32, file: StaticString = #filePath, line: UInt = #line) async throws -> ExtraWindowController {
            model.perform(.openScreen(display))
            let window = try XCTUnwrap(shown.last, file: file, line: line)
            await expect("屏幕 \(display) 有画面", file: file, line: line) { window.screen.display == display && window.screen.picture == .live }
            return window
        }
    }

    private static let impatient = RemoteSession.Patience(untilReconnecting: 400_000, untilRealtimeBlocked: 1_200_000, untilUnreachable: .milliseconds(700),
                                                          betweenAttempts: .milliseconds(100), checkInterval: .milliseconds(20))
    private var stops: [() async -> Void] = []

    override func setUp() async throws { Offscreen.prepare() }

    override func tearDown() async throws {
        for stop in stops.reversed() { await stop() }
        stops = []
    }

    /// 有几块屏的被控机，主窗口在看第一块。
    func start(displays: Int = 3, alsoTrusting others: [DeviceIdentity] = [], arrange: (FakeHostMachine) -> Void = { _ in }) async throws -> Rig {
        let me = try DeviceIdentity.temporary(), machine = FakeHostMachine(), local = StandInDevices()
        machine.setDisplays((1...UInt32(displays)).map { FakeHostMachine.display($0, name: "屏幕 \($0)", isMain: $0 == 1) })
        arrange(machine)
        let host = try await LoopbackHost.start(trusting: [me] + others, machine: machine), rig = try Rig(host: host, me: me, local: local, patience: Self.impatient)
        stops.append {
            await rig.desktop.close()
            rig.main.close()
            rig.network.stop()
            await host.stop()
            local.remove()
        }
        rig.desktop.session.start()
        await expect("连上") { rig.model.phase == .connected && rig.model.displays.count == displays && rig.model.showing == 1 && rig.model.hasPicture }
        return rig
    }

    // MARK: 开和关

    func testAScreenOpensInItsOwnWindowAndClosesAgain() async throws {
        let rig = try await start(), extra = try await rig.open(2)
        XCTAssertEqual(extra.window?.title, "屏幕 2 — \(rig.model.hostName)")
        XCTAssertEqual(rig.model.openScreens, [2])
        XCTAssertEqual(rig.captured, [1, 2])
        rig.model.perform(.openScreen(2))
        XCTAssertEqual(rig.shown.count, 2, "已经开着的带到前面来")
        XCTAssertTrue(rig.shown.first === rig.shown.last)

        extra.close()
        XCTAssertEqual(rig.model.openScreens, [])
        await expect("只剩主窗口那块") { rig.captured == [1] }
        XCTAssertEqual(rig.model.phase, .connected)
        XCTAssertNil(rig.model.notice, "人自己关的，不用告诉他")
        _ = try await rig.open(2)
    }

    func testOnlyScreensThatCanBeOpenedAreOffered() async throws {
        let rig = try await start(displays: 5)
        XCTAssertEqual(rig.model.screensToOpen.map(\.id), [2, 3, 4, 5], "主窗口正在看的不算")
        rig.model.perform(.openScreen(1))
        rig.model.perform(.openScreen(77))
        XCTAssertTrue(rig.shown.isEmpty)
        for display: UInt32 in [2, 3, 4] { rig.model.perform(.openScreen(display)) }
        XCTAssertEqual(rig.shown.count, 3)
        XCTAssertTrue(rig.model.screensToOpen.isEmpty, "最多三个")
        rig.model.perform(.openScreen(5))
        XCTAssertEqual(rig.shown.count, 3)

        rig.shown[0].close()
        XCTAssertEqual(rig.model.screensToOpen.map(\.id), [2, 5])
        // 旧版的被控端没报这样能力。
        rig.model.abilities = []
        rig.model.perform(.openScreen(2))
        XCTAssertEqual(rig.shown.count, 3)
        rig.model.abilities = [.extraScreens]
        rig.model.displays = [rig.model.displays[0]]
        XCTAssertTrue(rig.model.screensToOpen.isEmpty, "只有一块屏")
    }

    func testEverythingClosesWithTheMainWindow() async throws {
        let rig = try await start(), windows = [try await rig.open(2), try await rig.open(3)]
        await rig.desktop.close()
        XCTAssertEqual(rig.model.openScreens, [])
        XCTAssertTrue(windows.allSatisfy { !$0.window!.isVisible && $0.screen.picture != .live })
        await expect("都不采了") { rig.captured.isEmpty }
        rig.model.phase = .connected
        rig.model.perform(.openScreen(2))
        XCTAssertEqual(rig.shown.count, 2, "主窗口关了，不能再打开")
    }

    func testDisconnectingClosesTheOthers() async throws {
        let rig = try await start()
        _ = try await rig.open(2)
        Task { await rig.desktop.session.disconnect() }
        await expect("跟着关掉") { rig.model.openScreens.isEmpty && rig.captured.isEmpty }
        XCTAssertNil(rig.model.notice)
    }

    // MARK: 谁在前面

    func testTheWindowInFrontIsSmoother() async throws {
        let rig = try await start(), session = rig.desktop.session
        XCTAssertNil(session.share)
        let extra = try await rig.open(2)
        XCTAssertEqual([session.share, extra.screen.request.share], [0.3, 0.7])
        // 编码跟不上时还会再低。
        await expect("新开的在前面") { rig.rates[2] ?? 0 > 30 && rig.rates[1] ?? 99 <= 30 }
        XCTAssertEqual(rig.model.request.framesPerSecond, 60, "人的设置不动：它会存下来，还会让那台 Mac 重建虚拟屏")

        rig.bringToFront(rig.main.window!)
        await expect("主窗口到了前面") { session.share == 0.7 && rig.rates[1] ?? 0 > 30 && rig.rates[2] ?? 99 <= 30 }
        // 不是那台 Mac 的窗口到了前面，不用变。
        rig.bringToFront(NSWindow())
        await pause(150)
        XCTAssertEqual(session.share, 0.7)

        extra.close()
        XCTAssertNil(session.share, "只剩一个就不用分")
    }

    func testAMinimizedWindowIsNotWatched() async throws {
        let rig = try await start(), extra = try await rig.open(2), window = extra.window!
        let minimized = Notification(name: NSWindow.didMiniaturizeNotification), back = Notification(name: NSWindow.didDeminiaturizeNotification)
        // 换一个装作缩在程序坞里的，不真的缩。
        extra.window = DockedWindow()
        extra.windowDidMiniaturize(minimized)
        await expect("不采了") { rig.captured == [1] }
        XCTAssertNil(rig.desktop.session.share, "只有主窗口在看")
        extra.window = window
        extra.windowDidDeminiaturize(back)
        await expect("接着看") { rig.captured == [1, 2] && extra.screen.picture == .live }

        rig.model.request.isWatching = false
        await expect("主窗口最小化，多开的照常") { rig.captured == [2] && extra.screen.request.share == nil }
        rig.model.request.isWatching = true
        await expect("主窗口回来") { rig.captured == [1, 2] }
    }

    /// 主窗口缩进了程序坞，人还在另外开的窗口里打字：传文件照样要让路，不然按下的键要排在文件后面。
    func testFilesYieldToEveryWindowThatIsWatched() async throws {
        let rig = try await start(), throttle = rig.desktop.files.client.throttle, extra = try await rig.open(2), window = extra.window!
        rig.model.request.isWatching = false
        XCTAssertNotNil(throttle.bytesPerSecond, "另外开的还在看")
        // 换一个装作缩在程序坞里的，不真的缩。
        extra.window = DockedWindow()
        extra.windowDidMiniaturize(Notification(name: NSWindow.didMiniaturizeNotification))
        XCTAssertNil(throttle.bytesPerSecond, "都缩起来了，不用让")
        extra.window = window
        extra.windowDidDeminiaturize(Notification(name: NSWindow.didDeminiaturizeNotification))
        XCTAssertNotNil(throttle.bytesPerSecond, "又放出来了")
        extra.close()
        XCTAssertNil(throttle.bytesPerSecond, "关掉了")
    }

    func testChangingAnySettingReachesEveryWindow() async throws {
        let rig = try await start(), extra = try await rig.open(2)
        rig.model.request.quality = .economical
        await expect("画质") { extra.screen.request.quality == .economical }
        XCTAssertEqual(extra.screen.request.display, 2)
        rig.model.request.virtualDisplay = VirtualDisplayShape(width: 1512, height: 945, scale: 2)
        await expect("主窗口换了屏") { rig.model.showing == FakeHostMachine.virtualDisplayID }
        XCTAssertNil(extra.screen.request.virtualDisplay, "虚拟屏归主窗口管")
        XCTAssertEqual(rig.model.openScreens, [2])
    }

    // MARK: 键盘和鼠标

    /// 从一个窗口点到另一个窗口：原来按着的都抬起，后面打的一个不少，次序不乱。
    func testSwitchingWindowsNeitherLosesNorHoldsKeys() async throws {
        let rig = try await start(), keyboard = FakeKeyboard(), main = rig.desktop.screen
        func strokes() -> [String] {
            rig.machine.now.events.compactMap {
                switch $0 {
                case .key(let code, let isDown, _, _): "\(code)\(isDown ? "↓" : "↑")"
                default: nil
                }
            }
        }
        rig.model.perform(.startControlling)
        main.keyDown(with: NSEvent(cgEvent: keyboard.press(4))!)
        let extra = try await rig.open(2), view = extra.screen.screen
        XCTAssertFalse(main.isControlling)
        XCTAssertTrue(view.isControlling, "画面一出来键盘就过去")
        XCTAssertTrue(extra.isControlling)
        XCTAssertFalse(rig.model.isControlling)
        view.keyDown(with: NSEvent(cgEvent: keyboard.press(5))!)
        view.keyUp(with: NSEvent(cgEvent: keyboard.release(5))!)
        view.keyDown(with: NSEvent(cgEvent: keyboard.press(6))!)
        rig.bringToFront(rig.main.window!)
        XCTAssertFalse(view.isControlling)
        rig.model.perform(.startControlling)
        main.keyDown(with: NSEvent(cgEvent: keyboard.press(7))!)
        await expect("都到了，次序也对") { strokes() == ["4↓", "4↑", "5↓", "5↑", "6↓", "6↑", "7↓"] }
    }

    func testClicksAndMovesSayWhichScreenTheyAreOn() async throws {
        let rig = try await start(), extra = try await rig.open(2), view = extra.screen.screen, window = extra.window!
        func mouse(_ type: NSEvent.EventType, _ x: Double, _ y: Double) -> NSEvent {
            let place = view.convert(NSPoint(x: view.bounds.width * x, y: view.bounds.height * y), to: nil)
            return NSEvent.mouseEvent(with: type, location: place, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        view.mouseMoved(with: mouse(.mouseMoved, 0.5, 0.5))
        view.mouseDown(with: mouse(.leftMouseDown, 0.5, 0.5))
        view.mouseUp(with: mouse(.leftMouseUp, 0.5, 0.5))
        await expect("移动") { rig.machine.now.moves.contains { $0.display == 2 && abs($0.x - 0.5) < 0.01 && abs($0.y - 0.5) < 0.01 } }
        await expect("点击") {
            rig.machine.now.events.contains { if case .button(0, isDown: true, _, let at, _) = $0 { at.display == 2 } else { false } }
        }
    }

    func testTheCursorAndTheShortcutChoiceAreSharedByEveryWindow() async throws {
        let rig = try await start(), main = rig.desktop.screen
        await expect("光标") { main.cursor == .hidden }
        let extra = try await rig.open(2), view = extra.screen.screen
        XCTAssertEqual(view.cursor, .hidden, "开的时候就是现在的样子")
        XCTAssertEqual(rig.model.inputHint, .shortcutsStayLocal, "提示说在主窗口里")
        rig.machine.setCursor(.drawnInPicture)
        await expect("一起换") { main.cursor == .drawnInPicture && view.cursor == .drawnInPicture }
        main.capturesSystemShortcuts = false
        XCTAssertFalse(view.capturesSystemShortcuts)
        XCTAssertNil(rig.model.inputHint)
    }

    // MARK: 断线

    func testAnOutageDimsEveryWindowAndEachComesBack() async throws {
        let rig = try await start(), extras = [try await rig.open(2), try await rig.open(3)]
        XCTAssertTrue(extras[1].isControlling)
        rig.network.isDown = true
        await expect("都停在最后一张") { rig.isReconnecting && extras.allSatisfy { $0.screen.picture == .stale && $0.window?.subtitle == "正在重连" } }
        XCTAssertFalse(extras[1].isControlling, "没连着，键盘留在这边")
        XCTAssertEqual(rig.model.openScreens, [2, 3])

        rig.network.isDown = false
        await expect("都回来了") { rig.model.phase == .connected && extras.allSatisfy { $0.screen.picture == .live } }
        XCTAssertTrue(extras[1].isControlling, "接着控制")
        XCTAssertFalse(extras[0].isControlling)
        XCTAssertNil(rig.model.notice)
    }

    /// 放大着看的时候换了一块屏，或者断了线：眼前的已经不是原来那一处，回到整块都看得见。
    func testMagnifiedPicturesGoBackWhenWhatIsShownChanges() async throws {
        let rig = try await start(), extra = try await rig.open(2)
        let main = try XCTUnwrap(rig.desktop.screen.magnifier), other = try XCTUnwrap(extra.screen.screen.magnifier)
        func magnifyBoth() async {
            await expect("都放大了") {
                for magnifier in [main, other] where !magnifier.isMagnified { magnifier.pinch(Pinch(1, at: NSPoint(x: 40, y: 40))) }
                return main.isMagnified && other.isMagnified
            }
        }
        await magnifyBoth()
        rig.model.request.quality = .economical
        rig.model.request.isWatching = false
        rig.model.request.isWatching = true
        await expect("画质换了") { extra.screen.request.quality == .economical }
        XCTAssertTrue(main.isMagnified && other.isMagnified, "看的还是那块屏")

        rig.model.request.display = 3
        await expect("主窗口换了屏") { rig.model.showing == 3 && !main.isMagnified }
        XCTAssertTrue(other.isMagnified, "另一个窗口没换")

        await magnifyBoth()
        rig.network.isDown = true
        await expect("断线") { rig.isReconnecting && !main.isMagnified && !other.isMagnified }
        rig.network.isDown = false
        await expect("都回来了") { rig.model.phase == .connected && extra.screen.picture == .live }
        XCTAssertFalse(main.isMagnified || other.isMagnified)
    }

    /// 只是这一路断了，别的窗口不受影响，它自己再开。
    func testAWindowThatLosesItsOwnConnectionRecoversAlone() async throws {
        let rig = try await start(), extra = try await rig.open(2)
        // 同一块屏再开一路，那台 Mac 会把原来的关掉。
        let other = try await rig.network.path.open(.screen(StreamRequest(display: 2))), before = rig.network.attempts
        defer { other.close() }
        await expect("自己又开了一条") { rig.network.attempts > before && extra.screen.picture == .live && rig.captured == [1, 2] }
        XCTAssertEqual(rig.model.phase, .connected)
        XCTAssertEqual(rig.model.openScreens, [2])
    }

    /// 「文件」「小窗」归主窗口管。新窗口在前面时，菜单里的勾也要是主窗口现在的样子。
    func testTheMenuShowsWhatTheMainWindowIsDoing() async throws {
        let rig = try await start(), extra = try await rig.open(2)
        let item = NSMenuItem(title: "文件", action: #selector(RemoteWindowController.performShortcut(_:)), keyEquivalent: "")
        item.representedObject = PeaceDeskShortcut.toggleFiles
        for isShown in [true, false] {
            rig.model.files.isShown = isShown
            _ = extra.validateMenuItem(item)
            XCTAssertEqual(item.state, isShown ? .on : .off)
        }
    }

    /// 在另外开的窗口里按的，东西却出在主窗口里。主窗口被盖着、缩在程序坞里时，以前就像没按一样；换过来看的正好是眼前这块屏的话，眼前的窗口还会关掉。
    func testTheMainWindowComesForwardToShowWhatWasAskedFor() async throws {
        let rig = try await start(), extra = try await rig.open(2), carryOut = rig.desktop.screen.onShortcut
        func bringsMainForward(_ shortcut: PeaceDeskShortcut) -> Bool {
            rig.bringToFront(extra.window!)
            extra.perform(shortcut)
            return rig.isMainInFront
        }
        XCTAssertTrue(bringsMainForward(.showDisplay(1)), "主窗口本来就在看它")
        XCTAssertFalse(bringsMainForward(.showDisplay(9)), "没有这么多块")
        XCTAssertTrue(bringsMainForward(.toggleFiles) && rig.model.files.isShown)
        XCTAssertFalse(bringsMainForward(.toggleFiles) || rig.model.files.isShown, "收起来没什么可看的")
        rig.model.isMini = true
        XCTAssertFalse(bringsMainForward(.showDisplay(1)), "小窗已经浮在最上面，键盘留在眼前这个窗口里")
        rig.model.isMini = false

        // 只记下来：终端和要弹出来的那一块都不能真的打开。
        var asked: [PeaceDeskShortcut] = []
        rig.desktop.screen.onShortcut = { asked.append($0) }
        for isReady in [false, true] {
            rig.model.terminal = TerminalAccess(userName: "demo", hostKeys: [], isRemoteLoginOn: isReady, isKeyAuthorized: isReady)
            XCTAssertEqual(bringsMainForward(.openTerminal), !isReady, "还差什么在主窗口里说，能开的有自己的窗口")
        }
        XCTAssertFalse(bringsMainForward(.showNextMac) || bringsMainForward(.hideApplication))
        XCTAssertEqual(asked, [.openTerminal, .openTerminal, .showNextMac, .hideApplication])

        rig.desktop.screen.onShortcut = carryOut
        XCTAssertTrue(bringsMainForward(.showDisplay(2)))
        await expect("眼前这个关了，主窗口接着看") { rig.model.showing == 2 && rig.model.openScreens.isEmpty }
        XCTAssertTrue(rig.isMainInFront && rig.desktop.screen.isControlling)
    }

    /// 主窗口正等人回答时，在多开的窗口里按也绕不过去；它缩在程序坞里时变成小窗，要放出来才看得见。
    func testShortcutsFromAnExtraWindowMindTheStateOfTheMainWindow() async throws {
        final class BusyWindow: NSWindow {
            var isAsking = false, isDocked = false
            override var attachedSheet: NSWindow? { isAsking ? self : nil }
            override var isMiniaturized: Bool { isDocked }
        }
        let rig = try await start(), extra = try await rig.open(2)
        let window = BusyWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(rig.desktop.screen)
        window.windowController = rig.main
        var asked: [PeaceDeskShortcut] = [], shown = 0
        rig.desktop.screen.onShortcut = { asked.append($0) }
        rig.desktop.extraScreens.show = { if $0 === rig.main { shown += 1 } }

        window.isAsking = true
        extra.perform(.toggleMini)
        extra.perform(.hideApplication)
        XCTAssertTrue(asked.isEmpty && shown == 2, "先看到那句问话：\(asked) \(shown)")

        window.isAsking = false
        extra.perform(.toggleMini)
        XCTAssertTrue(asked == [.toggleMini] && shown == 2, "小窗自己浮在最上面：\(asked) \(shown)")
        window.isDocked = true
        extra.perform(.toggleMini)
        XCTAssertTrue(asked == [.toggleMini, .toggleMini] && shown == 3, "缩在程序坞里，变小了也看不见：\(asked) \(shown)")
    }

    // MARK: 那块屏没了，或者看不了

    func testUnpluggingAScreenClosesItsWindowAndSaysSo() async throws {
        let rig = try await start(), all = rig.machine.now.displays
        _ = try await rig.open(2)
        rig.machine.setDisplays(all.filter { $0.id != 2 })
        await expect("名单变了") { rig.model.displays.count == 2 }
        XCTAssertEqual(rig.model.openScreens, [2], "换分辨率时也会不见一下")
        rig.machine.setDisplays(all)
        await expect("回来了") { rig.model.displays.count == 3 }
        await pause(600)
        XCTAssertEqual(rig.model.openScreens, [2])

        rig.model.displays = []
        await pause(600)
        XCTAssertEqual(rig.model.openScreens, [2], "一块都不剩多半是显示器睡了")

        rig.machine.setDisplays(all.filter { $0.id != 2 })
        await expect("关掉，说一声") { rig.model.openScreens.isEmpty && rig.model.notice == "「屏幕 2」不在那台 Mac 上了，它的窗口已经关掉" }
    }

    /// 为什么没了写在主窗口里。它被盖着、缩在程序坞里时，以前人只看见正用着的窗口没了。
    func testTheMainWindowComesForwardWhenTheWindowInUseGoesAway() async throws {
        let rig = try await start(), all = rig.machine.now.displays
        _ = try await rig.open(3)
        _ = try await rig.open(2)
        rig.machine.setDisplays(all.filter { $0.id != 3 })
        await expect("不在用的那个关了") { rig.model.openScreens == [2] }
        XCTAssertFalse(rig.isMainInFront, "人还在另一个窗口里打字")
        rig.machine.setDisplays([all[0]])
        await expect("正用着的关了") { rig.model.openScreens.isEmpty }
        XCTAssertTrue(rig.isMainInFront)

        rig.machine.setDisplays(all)
        await expect("插回来") { rig.model.displays.count == 3 }
        _ = try await rig.open(2)
        rig.machine.setDisplays([all[1]])
        await expect("主窗口看的那块拔掉了，换过来看眼前这块") { rig.model.showing == 2 && rig.model.openScreens.isEmpty }
        XCTAssertTrue(rig.isMainInFront)

        rig.machine.setDisplays(all)
        await expect("又插回来") { rig.model.displays.count == 3 && rig.model.showing == 1 }
        _ = try await rig.open(2)
        await rig.host.server.stopAccepting()
        await expect("有人在那台 Mac 前点了断开") { rig.model.openScreens.isEmpty }
        XCTAssertTrue(rig.isMainInFront)
    }

    func testTheMainWindowTakesOverAScreenThatIsOpenElsewhere() async throws {
        let rig = try await start()
        _ = try await rig.open(2)
        _ = try await rig.open(3)
        rig.model.request.display = 2
        await expect("它的窗口关掉") { rig.model.showing == 2 && rig.model.openScreens == [3] }
        XCTAssertNil(rig.model.notice)
    }

    /// 防火墙只放过了主会话那个端口。
    func testAPictureThatNeverComesGivesUpAndSaysWhatToDo() async throws {
        let rig = try await start()
        rig.network.blockRealtime()
        rig.model.perform(.openScreen(2))
        await expect("不再等", within: 12) { rig.model.openScreens.isEmpty && rig.model.notice == "「屏幕 2」的画面过不来，它的窗口已经关掉。可以在「屏幕」里换过去看" }
        XCTAssertEqual(rig.model.phase, .connected)
        await expect("那边也不采了") { rig.captured == [1] }
    }

    func testDecliningToConfirmClosesTheWindowAtOnce() async throws {
        let rig = try await start()
        rig.network.dialError = .identity("没有按指纹")
        rig.model.perform(.openScreen(2))
        await expect("不再问第二次") { rig.model.openScreens.isEmpty && rig.model.notice == "没能打开「屏幕 2」的窗口：没有按指纹" }
        XCTAssertEqual(rig.model.phase, .connected)
    }

    /// 指纹框弹着，人过了一会儿才按。以前窗口先自己关了，还说是画面过不来。
    func testTheWindowWaitsForTheFingerprint() async throws {
        let rig = try await start()
        rig.network.holdsDials = true
        rig.model.perform(.openScreen(2))
        await pause(3_500)
        XCTAssertEqual(rig.model.openScreens, [2])
        rig.network.holdsDials = false
        await expect("按完就有画面") { rig.shown.last?.screen.picture == .live }
    }

    func testAWindowThatWasOpenIsNotSaidToHaveFailedToOpen() async throws {
        let rig = try await start()
        _ = try await rig.open(2)
        let other = try await rig.network.path.connect(.screen(StreamRequest(display: 2)))
        defer { other.close() }
        rig.network.dialError = .identity("没有按指纹")
        // 同一块屏再开一路，那台 Mac 会把原来的关掉。
        try await other.send(json: ChannelOpening(purpose: .screen(StreamRequest(display: 2))))
        await expect("关掉，说清楚") { rig.model.openScreens.isEmpty && rig.model.notice == "「屏幕 2」的窗口已经关掉：没有按指纹" }
    }

    // MARK: 另建一块屏幕

    private static let laptop = VirtualDisplayShape(width: 1512, height: 944, scale: 2)
    /// 替身里加出来的第一块的编号，以后每加一块加一。
    private static let firstAdded = FakeHostMachine.virtualDisplayID + 1

    /// 加一块，等到窗口开了、有画面。
    private func add(on rig: Rig, file: StaticString = #filePath, line: UInt = #line) async throws -> ExtraWindowController {
        let before = rig.shown.count
        rig.model.perform(.addScreen(Self.laptop))
        await expect("加好了，也有画面", file: file, line: line) { rig.shown.count == before + 1 && rig.shown.last?.screen.picture == .live }
        return try XCTUnwrap(rig.shown.last, file: file, line: line)
    }

    func testAnAddedScreenLivesAsLongAsItsWindow() async throws {
        let rig = try await start(displays: 1), extra = try await add(on: rig)
        XCTAssertEqual(extra.window?.title, "PeaceDesk 2 — \(rig.model.hostName)")
        XCTAssertEqual(rig.machine.now.addedScreens, [AddedScreen(slot: 1, shape: Self.laptop)])
        XCTAssertTrue(extra.isControlling)
        XCTAssertEqual(rig.model.showing, 1, "主窗口照旧")
        XCTAssertNil(rig.machine.now.virtualDisplay)
        XCTAssertNil(rig.model.request.addedScreens, "会存下来的设置里没有它")

        extra.close()
        await expect("撤掉") { rig.machine.now.addedScreens.isEmpty && rig.model.displays.count == 1 }
        XCTAssertNil(rig.model.notice, "人自己关的，不用告诉他")
        let again = try await add(on: rig)
        XCTAssertEqual(again.screen.display, Self.firstAdded + 1)
    }

    func testAtMostTwoAreAddedAndThreeWindowsOpened() async throws {
        let rig = try await start(), first = Self.firstAdded
        for _ in 0..<3 { rig.model.perform(.addScreen(Self.laptop)) }
        XCTAssertEqual(rig.model.wantedScreens.map(\.slot), [1, 2])
        XCTAssertFalse(rig.model.canAddScreen)
        await expect("两块都开了") { rig.model.openScreens == [first, first + 1] }
        _ = try await rig.open(2)
        XCTAssertTrue(rig.model.screensToOpen.isEmpty, "三个窗口都用上了")

        rig.shown.first { $0.screen.display == first }?.close()
        XCTAssertEqual(rig.model.wantedScreens.map(\.slot), [2])
        XCTAssertTrue(rig.model.canAddScreen)
        _ = try await rig.open(3)
        XCTAssertFalse(rig.model.canAddScreen, "加了也没有窗口可以看")
        rig.model.perform(.addScreen(Self.laptop))
        XCTAssertEqual(rig.model.wantedScreens.map(\.slot), [2])
    }

    func testFailingToAddOneSaysSoAndCanBeTriedAgain() async throws {
        let rig = try await start(displays: 1) { $0.arrange { $0.canAddScreens = false } }
        rig.model.perform(.addScreen(Self.laptop))
        await expect("说一声") { rig.model.notice == "那台 Mac 没能另建一块屏幕，可以再试一次" }
        XCTAssertTrue(rig.shown.isEmpty)
        XCTAssertEqual(rig.model.wantedScreens, [])
        rig.machine.arrange { $0.canAddScreens = true }
        _ = try await add(on: rig)
    }

    func testLosingAnAddedScreenClosesItsWindowAndSaysSo() async throws {
        let rig = try await start(displays: 1)
        _ = try await add(on: rig)
        rig.machine.loseAddedScreen(1)
        await expect("关掉，说一声") { rig.model.openScreens.isEmpty && rig.model.notice == "「PeaceDesk 2」不在那台 Mac 上了，它的窗口已经关掉" }
        await expect("也不再要它") { rig.machine.now.addedScreens.isEmpty }
        XCTAssertTrue(rig.model.canAddScreen)
    }

    func testTheMainWindowCanTakeOverAnAddedScreen() async throws {
        let rig = try await start(displays: 1), added = Self.firstAdded
        _ = try await add(on: rig)
        rig.model.request.display = added
        await expect("到主窗口里看") { rig.model.showing == added && rig.model.openScreens.isEmpty }
        XCTAssertEqual(rig.machine.now.addedScreens.count, 1, "屏还要用")
        rig.model.request.display = 1
        await expect("换回来") { rig.model.showing == 1 }
        await pause(100)
        XCTAssertEqual(rig.shown.count, 1, "不自己弹出来抢到前面")
        let extra = try await rig.open(added)
        extra.close()
        await expect("关掉窗口就撤掉") { rig.machine.now.addedScreens.isEmpty }
    }

    func testAShortOutageKeepsAddedScreens() async throws {
        let rig = try await start(displays: 1), extra = try await add(on: rig)
        rig.network.isDown = true
        await expect("正在重连") { rig.isReconnecting && extra.screen.picture == .stale }
        rig.network.isDown = false
        await expect("回来了") { rig.model.phase == .connected && extra.screen.picture == .live }
        // 只断控制通道时，会换一个新的会话。
        rig.network.cutControlChannels()
        let attempts = rig.network.attempts
        await expect("又连了一次") { rig.network.attempts > attempts && rig.model.phase == .connected && rig.model.addedScreens.count == 1 && extra.screen.picture == .live }
        XCTAssertEqual(rig.machine.now.addedScreensMade, 1, "一直是那一块")
        XCTAssertEqual(rig.shown.count, 1)
    }

    /// 断得久了，那台 Mac 锁了屏，把加的屏也撤了。连回来再建一块，还在原来的窗口里。
    func testALongOutageRebuildsAddedScreensInTheSameWindow() async throws {
        let rig = try await start(displays: 1), extra = try await add(on: rig), old = Self.firstAdded, new = old + 1
        rig.network.isDown = true
        await expect("锁了屏再撤", within: 10) { rig.machine.now.addedScreens.isEmpty }
        XCTAssertGreaterThan(rig.machine.now.locks, 0)
        XCTAssertTrue(rig.isReconnecting)
        XCTAssertEqual(rig.model.openScreens, [old], "窗口留着，停在最后一张")

        // 重新建，比「一块屏不见了多久就关窗口」还慢。
        rig.machine.arrange { $0.addingScreenTakes = .milliseconds(700) }
        rig.network.isDown = false
        await expect("接着用这个窗口", within: 8) { rig.model.openScreens == [new] && extra.screen.display == new && extra.screen.picture == .live }
        XCTAssertEqual(rig.shown.count, 1, "没有再开一个，也没有抢到前面来")
        XCTAssertTrue(extra.isControlling, "接着控制")
        XCTAssertNil(rig.model.notice)
        XCTAssertEqual(rig.captured, [1, new])
        extra.close()
        await expect("照样撤得掉") { rig.machine.now.addedScreens.isEmpty }
    }

    /// 刚点了「另建一块，在新窗口打开」就断了线。
    func testAddingGoesOnThroughAnOutage() async throws {
        let rig = try await start(displays: 1) { $0.arrange { $0.addingScreenTakes = .milliseconds(800) } }
        rig.model.perform(.addScreen(Self.laptop))
        await expect("那边在建了") { rig.machine.now.addedScreens.count == 1 }
        rig.network.isDown = true
        await expect("正在重连") { rig.isReconnecting }
        rig.network.isDown = false
        await expect("建好了，窗口也开了", within: 8) { rig.shown.count == 1 && rig.shown[0].screen.picture == .live }
        XCTAssertEqual(rig.machine.now.addedScreensMade, 1)
    }

    /// 先撤的话，上面的窗口会跑到那台 Mac 自己的显示器上，给旁边的人看见。
    func testAddedScreensGoOnlyAfterTheOtherMacIsLocked() async throws {
        let rig = try await start(displays: 1)
        _ = try await add(on: rig)
        rig.machine.arrange { $0.lockingTakes = .milliseconds(400) }
        Task { await rig.desktop.session.disconnect() }
        await expect("窗口马上关掉") { rig.model.openScreens.isEmpty }
        let now = rig.machine.now
        XCTAssertEqual([now.addedScreens.count, now.locks], [1, 0])
        await expect("再撤") { rig.machine.now.addedScreens.isEmpty }
        XCTAssertEqual(rig.machine.now.locks, 1)
        XCTAssertEqual(rig.model.wantedScreens, [], "重新连接是新的开始")
    }

    func testClosingTheMainWindowTakesThemAwayToo() async throws {
        let rig = try await start(displays: 1) { $0.arrange { ($0.addingScreenTakes, $0.lockingTakes) = (.milliseconds(300), .milliseconds(200)) } }
        rig.model.perform(.addScreen(Self.laptop))
        await expect("那边在建了") { rig.machine.now.addedScreens.count == 1 }
        await rig.desktop.close()
        XCTAssertEqual(rig.machine.now.addedScreens.count, 1, "还没锁屏")
        await expect("锁了屏再撤") { rig.machine.now.locks == 1 && rig.machine.now.addedScreens.isEmpty }
        await pause(400)
        XCTAssertTrue(rig.shown.isEmpty)
        XCTAssertTrue(rig.machine.now.addedDisplays.isEmpty, "不会剩一块没人管的")
    }

    /// 换了一台来控制，旧版的也一样：它没说要，就撤掉。
    func testAddedScreensAreNotLeftToAnotherController() async throws {
        let other = try DeviceIdentity.temporary(), rig = try await start(displays: 1, alsoTrusting: [other])
        _ = try await add(on: rig)
        let network = try TestNetwork(to: rig.host, as: other), channel = try await network.path.open(.session)
        defer {
            channel.close()
            network.stop()
        }
        try await channel.send(json: ControllerMessage.show(StreamRequest()))
        await expect("撤掉") { rig.machine.now.addedScreens.isEmpty && rig.model.openScreens.isEmpty }
        XCTAssertEqual(rig.machine.now.locks, 0)
        XCTAssertEqual(rig.host.status.device, other.id)
    }

    func testAMacThatCannotAddScreensDoesNotOfferTo() async throws {
        let rig = try await start(displays: 1) { $0.arrange { $0.supportsVirtualDisplays = false } }
        XCTAssertTrue(rig.model.abilities.contains(.extraScreens))
        XCTAssertFalse(rig.model.offersToAddScreen)
        rig.model.perform(.addScreen(Self.laptop))
        XCTAssertEqual(rig.model.wantedScreens, [])
    }
}

/// 按住鼠标从一个窗口拖到另一个。只看画面这一层，不连网。
@MainActor final class ExtraScreensDraggingTests: XCTestCase {
    /// 两个窗口并排，每个里面 300 × 200 的画面，四周有黑边。
    @MainActor private final class Desk {
        let windows: [NSWindow], views: [RemoteScreenView]
        /// 从上到下看得见的窗口。
        var visible: [NSWindow]
        /// 每次移动：哪块屏，在哪。
        private(set) var moves: [String] = []
        private(set) var buttons: [String] = []

        init() {
            weak var desk: Desk?
            var system = RemoteScreenView.System.standIn
            system.visibleWindows = { desk?.visible ?? [] }
            windows = ([0, 500] as [CGFloat]).map { NSWindow(contentRect: CGRect(x: $0, y: 100, width: 400, height: 240), styleMask: [.titled], backing: .buffered, defer: true) }
            views = windows.map { _ in RemoteScreenView(picture: NSView(), pictureRect: { CGRect(x: 50, y: 20, width: 300, height: 200) }, system: system) }
            visible = windows
            desk = self
            for (index, view) in views.enumerated() {
                windows[index].isReleasedWhenClosed = false
                windows[index].contentView = view
                view.display = index == 0 ? 0 : 7
                view.siblings = { [unowned view] in desk?.views.filter { $0 !== view } ?? [] }
                view.onPointerMove = { [unowned view] x, y in desk?.moves.append("\(view.pointerDisplay): \(x) \(y)") }
                view.onInput = {
                    guard case .button(let button, let isDown, _, let at, _) = $0 else { return }
                    desk?.buttons.append("\(button)\(isDown ? "↓" : "↑") \(at.display): \(at.x) \(at.y)")
                }
                // 没在控制时，第一下只用来接管，不送过去。
                view.isControlling = true
            }
        }

        func take() -> [String] {
            defer { moves = [] }
            return moves
        }

        /// 屏幕坐标。一次拖动的事件全都送给按下的那个窗口。
        func mouse(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat, from index: Int = 0) {
            let place = windows[index].convertPoint(fromScreen: NSPoint(x: x, y: y))
            let event = NSEvent.mouseEvent(with: type, location: place, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
            switch type {
            case .leftMouseDown: views[index].mouseDown(with: event)
            case .leftMouseDragged: views[index].mouseDragged(with: event)
            case .leftMouseUp: views[index].mouseUp(with: event)
            default: views[index].mouseMoved(with: event)
            }
        }
    }

    private lazy var desk = Desk()

    override func setUp() async throws { Offscreen.prepare() }

    func testADragCrossesFromOneScreenToAnother() {
        desk.mouse(.leftMouseDown, 200, 220)
        desk.mouse(.leftMouseDragged, 320, 220)
        // 两个窗口之间没有画面，夹在刚才那块的边上。
        desk.mouse(.leftMouseDragged, 480, 220)
        desk.mouse(.leftMouseDragged, 610, 270)
        // 过去以后又碰到那边的边。
        desk.mouse(.leftMouseDragged, 960, 270)
        desk.mouse(.leftMouseDragged, 700, 220)
        desk.mouse(.leftMouseUp, 700, 220)
        XCTAssertEqual(desk.take(), ["0: 0.5 0.5", "0: 0.9 0.5", "0: 1.0 0.5", "7: 0.2 0.25", "7: 1.0 0.25", "7: 0.5 0.5", "7: 0.5 0.5"])
        XCTAssertEqual(desk.buttons, ["0↓ 0: 0.5 0.5", "0↑ 7: 0.5 0.5"], "在那块屏上松手")

        desk.mouse(.mouseMoved, 200, 220)
        XCTAssertEqual(desk.take(), ["0: 0.5 0.5"], "松手以后又是自己这块")
    }

    func testADragGoesBackToWhereItStarted() {
        desk.mouse(.leftMouseDown, 700, 220, from: 1)
        desk.mouse(.leftMouseDragged, 200, 220, from: 1)
        desk.mouse(.leftMouseDragged, 700, 220, from: 1)
        desk.mouse(.leftMouseUp, 700, 220, from: 1)
        XCTAssertEqual(desk.take(), ["7: 0.5 0.5", "0: 0.5 0.5", "7: 0.5 0.5", "7: 0.5 0.5"])
    }

    /// 叠在一起时算在看得见的那个上。
    func testTheWindowOnTopWins() {
        desk.windows[1].setFrameOrigin(desk.windows[0].frame.origin)
        desk.visible = [desk.windows[1], desk.windows[0]]
        desk.mouse(.leftMouseDown, 100, 220)
        desk.mouse(.leftMouseDragged, 200, 220)
        desk.visible.reverse()
        desk.mouse(.leftMouseDragged, 200, 220)
        XCTAssertEqual(desk.take().map { String($0.prefix(1)) }, ["0", "7", "0"])
    }

    /// 缩起来的、在别的桌面上的，窗口还在原来的位置，但看不见。
    func testAWindowThatCannotBeSeenIsNotCrossedInto() {
        desk.visible = [desk.windows[0]]
        desk.mouse(.leftMouseDown, 200, 220)
        desk.mouse(.leftMouseDragged, 700, 220)
        XCTAssertEqual(desk.take(), ["0: 0.5 0.5", "0: 1.0 0.5"])
        desk.visible = desk.windows
        desk.views[1].canControl = { false }
        desk.mouse(.leftMouseDragged, 700, 220)
        XCTAssertEqual(desk.take(), ["0: 1.0 0.5"], "那块没有现在的画面")
    }

    /// 松手的消息漏了，核对时补上，以后不能还算在那块屏上。
    func testALostMouseUpDoesNotLeaveThePointerOnTheOtherScreen() {
        desk.mouse(.leftMouseDown, 200, 220)
        desk.mouse(.leftMouseDragged, 700, 220)
        desk.views[0].check()
        XCTAssertEqual(desk.buttons.last, "0↑ 7: 0.5 0.5")
        _ = desk.take()
        desk.mouse(.mouseMoved, 200, 220)
        XCTAssertEqual(desk.take(), ["0: 0.5 0.5"])
    }
}

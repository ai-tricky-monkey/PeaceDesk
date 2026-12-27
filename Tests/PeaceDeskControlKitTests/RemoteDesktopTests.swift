import AppKit
@testable import PeaceDeskControlKit
import PeaceDeskCore
@testable import PeaceDeskHostKit
@testable import PeaceDeskLink
@testable import PeaceDeskShare
import PeaceDeskTestKit
import XCTest

/// 一个远程窗口的各部分接在一起能不能用。被控端在 127.0.0.1 上，窗口从不显示。
@MainActor final class RemoteDesktopTests: XCTestCase {
    private struct Rig {
        let desktop: RemoteDesktop, host: LoopbackHost, network: TestNetwork, local: StandInDevices, window: NSWindow
        @MainActor var model: RemoteSessionModel { desktop.model }
        @MainActor var isReconnecting: Bool { if case .reconnecting = model.phase { true } else { false } }
        @MainActor var isEnded: Bool { if case .ended = model.phase { true } else { false } }
    }

    private static let impatient = RemoteSession.Patience(untilReconnecting: 400_000, untilRealtimeBlocked: 1_200_000, untilUnreachable: .milliseconds(700),
                                                          betweenAttempts: .milliseconds(100), checkInterval: .milliseconds(20))
    private var stops: [() async -> Void] = []

    /// 从不显示的窗口也当成露在外面，否则画面上不了屏。
    override func setUp() async throws { Offscreen.prepare() }

    override func tearDown() async throws {
        for stop in stops.reversed() { await stop() }
        stops = []
    }

    /// - Parameter remember: 上次用它时留下的设置。
    private func start(machine: FakeHostMachine = FakeHostMachine(), _ prepare: (StandInDevices, LoopbackHost) throws -> Void = { _, _ in },
                       remembering remember: (inout SavedHost) -> Void = { _ in }) async throws -> Rig {
        let me = try DeviceIdentity.temporary(), host = try await LoopbackHost.start(trusting: [me], machine: machine), network = try TestNetwork(to: host, as: me), local = StandInDevices()
        try prepare(local, host)
        var saved = SavedHost(peer: host.peer)
        remember(&saved)
        let desktop = try RemoteDesktop(host: saved, path: network.path, patience: Self.impatient, devices: local.devices, onAction: { _ in }, onPhase: { _ in })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = desktop.screen
        stops.append {
            await desktop.close()
            window.close()
            network.stop()
            await host.stop()
            local.remove()
        }
        desktop.session.start()
        let rig = Rig(desktop: desktop, host: host, network: network, local: local, window: window)
        await expect("连上") { rig.model.phase == .connected }
        return rig
    }

    // MARK: 画面和键鼠

    func testThePictureFillsTheWindowAndInputReachesTheHost() async throws {
        let rig = try await start(), screen = rig.desktop.screen, machine = rig.host.machine
        await expect("画面等比铺开") { rig.desktop.picture.pictureRect == CGRect(x: 0, y: 50, width: 800, height: 500) }
        await expect("被控机的光标") { screen.cursor == .hidden }

        await expect("画面一出来就能打字") { rig.model.isControlling }
        XCTAssertEqual(rig.model.inputHint, .shortcutsStayLocal)
        screen.onInput(.key(code: 0, isDown: true, isRepeat: false, flags: []))
        await expect("按键") { machine.now.events.contains(.key(code: 0, isDown: true, isRepeat: false, flags: [])) }
        screen.onPointerMove(0.25, 0.75)
        await expect("移动") { machine.now.moves.contains { $0.x == 0.25 && $0.y == 0.75 } }

        rig.model.perform(.stopControlling)
        XCTAssertFalse(rig.model.isControlling)
        XCTAssertNil(rig.model.inputHint)
    }

    /// 画面收到了不算，真的上了屏才算有画面。从那一刻起键盘就在那边，不用先点一下。
    func testControlBeginsTheMomentThePictureIsOnScreen() async throws {
        let rig = try await start { local, _ in local.display.isHeld = true }
        await expect("画面收到了") { !rig.desktop.picture.pictureRect.isEmpty }
        rig.model.perform(.startControlling)
        await pause(100)
        XCTAssertFalse(rig.model.hasPicture || rig.model.isControlling, "什么都看不见，不能就开始打字")
        rig.local.display.isHeld = false
        await expect("上了屏") { rig.model.hasPicture && rig.model.isControlling }

        rig.network.isDown = true
        await expect("断线") { rig.isReconnecting && !rig.model.isControlling }
        XCTAssertTrue(rig.model.hasPicture, "旧画面还在屏幕上")
        rig.network.isDown = false
        await expect("接着控制") { rig.model.phase == .connected && rig.model.isControlling }

        // 从头再连一次，也要从头等。上次剩下的画面不算。
        await rig.host.server.disconnectController()
        await expect("结束") { rig.isEnded && !rig.model.hasPicture && !rig.model.isControlling }
        rig.local.display.isHeld = true
        rig.desktop.session.start()
        await expect("又收到画面") { rig.model.phase == .connected && !rig.desktop.picture.pictureRect.isEmpty }
        await pause(100)
        XCTAssertFalse(rig.model.hasPicture)
        rig.local.display.isHeld = false
        await expect("又开始控制") { rig.model.hasPicture && rig.model.isControlling }
    }

    /// 那边的画面不动时只会来一张。漏掉它的话，就一直等不到「有画面」，键盘永远过不去。
    func testAStillPictureIsEnough() async throws {
        let rig = try await start { _, host in host.machine.arrange { $0.isContentMoving = false } }
        for _ in 0..<3 {
            await expect("开始控制") { rig.model.hasPicture && rig.model.isControlling }
            await rig.host.server.disconnectController()
            await expect("结束") { rig.isEnded && !rig.model.hasPicture }
            rig.desktop.session.start()
        }
    }

    /// 小窗只看：⌘Tab 不能还被截走，点一下也不能又开始。
    func testTheMiniWindowOnlyWatches() async throws {
        let rig = try await start()
        await expect("开始控制") { rig.model.isControlling }
        rig.model.isMini = true
        await expect("停下") { !rig.model.isControlling }
        rig.model.perform(.startControlling)
        XCTAssertFalse(rig.model.isControlling)
        rig.model.isMini = false
        await expect("回来接着控制") { rig.model.isControlling }
    }

    /// 要等看得见那台 Mac 才问。答过的、选过的不再问。
    func testTheClipboardQuestionIsAskedOnceThePictureIsThere() async throws {
        let rig = try await start { local, _ in local.display.isHeld = true }
        await expect("画面收到了") { !rig.desktop.picture.pictureRect.isEmpty }
        XCTAssertFalse(rig.model.asksAboutClipboard)
        rig.local.display.isHeld = false
        await expect("问") { rig.model.asksAboutClipboard }
        rig.model.answerClipboardQuestion(shares: false)
        await rig.host.server.disconnectController()
        await expect("结束") { rig.isEnded && !rig.model.hasPicture }
        rig.desktop.session.start()
        await expect("又有画面") { rig.model.hasPicture }
        await pause(50)
        XCTAssertFalse(rig.model.asksAboutClipboard, "答过了")

        let chosen = try await start(remembering: { $0.clipboard = ClipboardChoice(sends: false, receives: false) })
        await expect("有画面") { chosen.model.hasPicture }
        await pause(50)
        XCTAssertFalse(chosen.model.asksAboutClipboard)
    }

    /// 头一次连上、没给过授权，什么都不点：只问剪贴板。⌘Tab 留在这边的事，等他碰上了、切回来再说。
    func testTheFirstConnectionOnlyAsksAboutTheClipboard() async throws {
        let clock = HandClock(), before = RemoteTips.rules, question = "两台 Mac 共用剪贴板吗？", stayed = "⌘Tab 这类按键留在了这台 Mac 上"
        RemoteTips.rules = .inMemory(keyboardHints: 0)
        RemoteTips.rules.wait = clock.wait
        addTeardownBlock { @MainActor in RemoteTips.rules = before }
        let rig = try await start(), screen = rig.desktop.screen, controller = RemoteWindowController(model: rig.model, screenView: screen)
        let window = try XCTUnwrap(controller.window), tips = controller.state.tips
        stops.append { controller.close() }
        var said: [String] = []
        /// 一秒一秒地拨，记着换过哪几条。
        func pass(_ seconds: Int) async {
            for second in 0...seconds {
                if second > 0 { clock.advance(by: .seconds(1)) }
                while !clock.waking.isEmpty { await Task.yield() }
                for _ in 0..<20 { await Task.yield() }
                if let title = tips.current?.title, title != said.last { said.append(title) }
            }
        }
        window.becomeKey()
        await expect("开始控制") { rig.model.isControlling && rig.model.inputHint == .shortcutsStayLocal && rig.model.asksAboutClipboard }
        await pass(10)
        XCTAssertEqual(tips.current?.title, question)
        await pass(60)
        XCTAssertNil(tips.current, "没人理，自己收起了")
        XCTAssertEqual(said, [question])

        screen.flagsChanged(with: NSEvent(cgEvent: FakeKeyboard().press(FakeKeyboard.command))!)
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        await expect("停下") { !rig.model.isControlling }
        await pass(3)
        XCTAssertNil(tips.current, "人还没回来")
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        await expect("接着控制") { rig.model.isControlling }
        await expect("碰上了才说") { tips.current?.title == stayed }
        await pass(60)
        XCTAssertNil(tips.current)

        await rig.host.server.disconnectController()
        await expect("结束") { rig.isEnded && !rig.model.hasPicture }
        rig.desktop.session.start()
        // 断开时那台 Mac 锁了屏：先说怎么进去，解开了才问。
        await expect("又连上") { tips.current?.title == "已锁屏，直接输密码" }
        rig.host.machine.setScreen(.unlocked)
        await expect("下次连上再问") { tips.current?.title == question }
        XCTAssertFalse(rig.model.sendsClipboard || rig.model.receivesClipboard, "没答过，就不共用")
    }

    /// 断线时正在控制的，接回来接着控制，不用再点一下；自己停下的不能又开始。
    func testControlResumesAfterAnOutageUnlessStoppedByHand() async throws {
        let rig = try await start()
        await expect("开始控制") { rig.model.isControlling }
        rig.network.isDown = true
        await expect("断线时停下") { rig.isReconnecting && !rig.model.isControlling }
        rig.network.isDown = false
        await expect("接着控制") { rig.model.phase == .connected && rig.model.isControlling }

        rig.model.perform(.stopControlling)
        rig.network.isDown = true
        await expect("又断了") { rig.isReconnecting }
        rig.network.isDown = false
        await expect("又连上") { rig.model.phase == .connected }
        await pause(100)
        XCTAssertFalse(rig.model.isControlling)
    }

    /// 断线后画面停在最后一帧，点它一下不能算开始控制：这时没有连接，键盘要留给「立即重连」，⌘Tab 也不能被截走。
    func testClickingTheFrozenPictureLeavesTheKeyboardToTheReconnectButton() async throws {
        Offscreen.prepare()
        let rig = try await start(), screen = rig.desktop.screen, picture = rig.desktop.picture
        let controller = RemoteWindowController(model: rig.model, screenView: screen), window = try XCTUnwrap(controller.window)
        stops.append { controller.close() }
        window.becomeKey()
        // 从没显示过的窗口不派发点击，照系统的顺序来：看点在谁身上，问它接不接键盘，再把点击交过去。
        func clickThePicture() throws {
            let place = screen.convert(NSPoint(x: picture.pictureRect.minX + 20, y: picture.pictureRect.midY), to: nil), target = try XCTUnwrap(window.contentView?.hitTest(place))
            func click(_ type: NSEvent.EventType) -> NSEvent {
                NSEvent.mouseEvent(with: type, location: place, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                   eventNumber: 0, clickCount: 1, pressure: 1)!
            }
            if target.acceptsFirstResponder { window.makeFirstResponder(target) }
            target.mouseDown(with: click(.leftMouseDown))
            target.mouseUp(with: click(.leftMouseUp))
        }
        await expect("有画面，键盘归它") { rig.model.hasPicture && window.firstResponder === screen }

        rig.network.isDown = true
        await expect("键盘交给说明") { rig.isReconnecting && window.firstResponder is RemoteOverlayView }
        try clickThePicture()
        XCTAssertFalse(rig.model.isControlling)
        XCTAssertTrue(window.firstResponder is RemoteOverlayView, "\(String(describing: window.firstResponder))")
        var asked: [SessionAction] = []
        rig.model.perform = { [perform = rig.model.perform] in
            asked.append($0)
            perform($0)
        }
        await expect("回车就是「立即重连」") {
            window.sendEvent(.pressing("\r", code: 36, in: window))
            return asked.contains(.reconnect)
        }

        rig.network.isDown = false
        await expect("键盘还给画面") { rig.model.phase == .connected && window.firstResponder === screen && rig.model.isControlling }
    }

    /// 网络刚回来时，断网期间那次拨号可能还要等好几秒才报错。人点「立即重连」就是不想等它。
    func testReconnectingByHandDoesNotWaitForADialThatIsStuck() async throws {
        let rig = try await start()
        rig.network.dialTimeout = .seconds(60)
        rig.network.isDown = true
        await expect("被控端结束会话") { rig.isReconnecting && rig.host.status.controller == nil }
        rig.network.isDown = false
        await pause(300)
        XCTAssertTrue(rig.isReconnecting, "那次拨号还卡着")
        rig.model.perform(.reconnect)
        await expect("马上连上") { rig.model.phase == .connected }
    }

    /// 断开的那一刻常常正好有一张在解码，它迟到了也不能再显示出来。
    func testThePictureIsClearedWhenTheSessionEnds() async throws {
        for _ in 0..<6 {
            let rig = try await start()
            await expect("有画面") { !rig.desktop.picture.pictureRect.isEmpty && rig.model.isControlling }
            await rig.host.server.disconnectController()
            await expect("清掉") { rig.isEnded && rig.desktop.picture.pictureRect.isEmpty && !rig.model.isControlling && rig.desktop.screen.cursor == nil }
        }
    }

    /// 那边关了屏就不再送画面，晃鼠标、滚动都不理。从它答应那一刻，说到新的画面来为止。
    func testTheScreenStaysOffUntilANewPictureArrives() async throws {
        let rig = try await start(), machine = rig.host.machine
        await expect("开始控制") { rig.model.isControlling }
        for _ in 0..<2 {
            rig.model.carryOut(.sleepDisplay)
            await expect("关了") { rig.model.isScreenOff }
            rig.desktop.screen.onPointerMove(0.5, 0.5)
            rig.desktop.screen.onInput(.scroll(ScrollDelta(x: 0, y: -3, isPrecise: false), at: PointerPosition(sequence: 0, x: 0.5, y: 0.5), flags: []))
            await pause(300)
            XCTAssertTrue(rig.model.isScreenOff && machine.now.isDisplayAsleep)
            rig.desktop.screen.onInput(.key(code: 0, isDown: true, isRepeat: false, flags: []))
            await expect("亮了，新画面也来了") { !rig.model.isScreenOff && !machine.now.isDisplayAsleep }
        }
        machine.arrange { $0.powerAnswers[.sleepDisplay] = .failed }
        rig.model.carryOut(.sleepDisplay)
        await expect("没关成") { rig.model.powerProgress == .failed }
        XCTAssertFalse(rig.model.isScreenOff)
    }

    // MARK: 跟着屏幕走

    /// 帧率和虚拟屏跟着窗口所在的屏幕走，一次改好再发：虚拟屏每变一次，那边都要重建一遍。
    func testTheRequestFollowsTheScreenTheWindowIsOn() async throws {
        let big = LocalScreen(shape: VirtualDisplayShape(width: 2560, height: 1440, scale: 1), maximumFramesPerSecond: 120)
        let small = LocalScreen(shape: VirtualDisplayShape(width: 1512, height: 945, scale: 2), maximumFramesPerSecond: 60)
        let rig = try await start({ local, _ in local.localScreen = big }, remembering: { $0.request.virtualDisplay = small.shape }), machine = rig.host.machine
        func moveWindow(to screen: LocalScreen) {
            rig.local.localScreen = screen
            // 拖着窗口经过几块屏时会连着来。
            for _ in 0..<3 { NotificationCenter.default.post(name: NSWindow.didChangeScreenNotification, object: rig.window) }
        }
        await expect("照现在这块屏建") { machine.now.virtualDisplay == VirtualDisplayWish(shape: big.shape, framesPerSecond: 120, wantsHDR: false) && rig.model.hasPicture }
        XCTAssertEqual(rig.model.request.localShape, big.shape)
        XCTAssertEqual(machine.now.virtualDisplaysMade, 1, "建好了又重建，画面会多黑一次")

        moveWindow(to: small)
        XCTAssertEqual(rig.model.request.virtualDisplay, big.shape, "还没停稳")
        await expect("换成这块屏的") { machine.now.virtualDisplay == VirtualDisplayWish(shape: small.shape, framesPerSecond: 60, wantsHDR: false) }
        XCTAssertEqual(machine.now.virtualDisplaysMade, 2)

        rig.model.isMini = true
        await pause(20)
        moveWindow(to: big)
        await pause(200)
        XCTAssertEqual(rig.model.request.virtualDisplay, small.shape, "小窗挪到别的屏上不算")
        rig.model.isMini = false
        await expect("回来再看一次") { machine.now.virtualDisplay?.shape == big.shape }
        await rig.desktop.close()
        moveWindow(to: small)
        await pause(200)
        XCTAssertEqual(rig.model.request.virtualDisplay, big.shape, "窗口关了就不再跟着")
    }

    func testTheFrameRateIsTheSlowerOfTheTwoScreens() {
        let fast = LocalScreen(maximumFramesPerSecond: 144), slow = LocalScreen(maximumFramesPerSecond: 60)
        func display(_ id: UInt32, _ rate: Double, isMain: Bool = false, isVirtual: Bool = false) -> DisplayInfo {
            DisplayInfo(id: id, name: "屏", width: 1920, height: 1080, refreshRate: rate, scale: 1, isMain: isMain, isVirtual: isVirtual, supportsHDR: false)
        }
        func rate(_ request: StreamRequest = StreamRequest(), on screen: LocalScreen, _ displays: [DisplayInfo], showing: UInt32? = nil) -> Int {
            let fitted = request.fitted(to: screen, displays: displays, showing: showing)
            XCTAssertEqual(fitted.fitted(to: screen, displays: displays, showing: showing), fitted, "再算一遍不能又变")
            return fitted.framesPerSecond
        }
        let both = [display(1, 60, isMain: true), display(2, 119.88)]
        XCTAssertEqual(rate(on: fast, both), 60)
        XCTAssertEqual(rate(on: fast, both, showing: 2), 120)
        XCTAssertEqual(rate(on: slow, both, showing: 2), 60)
        XCTAssertEqual(rate(StreamRequest(display: 2), on: fast, both, showing: 1), 120, "刚换看另一块屏，那边还没换好就先按它算")
        XCTAssertEqual(rate(StreamRequest(display: 7), on: fast, both, showing: 2), 120, "要看的那块拔掉了")
        XCTAssertEqual(rate(on: fast, [display(1, 30, isMain: true)]), 30)
        for broken in [0, -1, .nan, .infinity, 1e300] { XCTAssertEqual(rate(on: fast, [display(1, broken, isMain: true)]), broken == 1e300 ? 120 : 60, "\(broken)") }
        XCTAssertEqual(rate(on: LocalScreen(maximumFramesPerSecond: 0), [display(1, 120, isMain: true)]), 60)
        // 虚拟屏刷新多快，是照这里要的来建的。
        XCTAssertEqual(rate(StreamRequest(virtualDisplay: fast.shape), on: fast, [display(1, 60, isMain: true, isVirtual: true)]), 120)
        XCTAssertEqual(rate(StreamRequest(virtualDisplay: fast.shape), on: fast, []), 120, "等那边报来屏幕再改，就要重建一次")
        XCTAssertEqual(rate(on: fast, [display(1, 60, isMain: true, isVirtual: true)]), 120)
        // 还不知道那边是什么屏，先用上次算出来的。
        XCTAssertEqual(rate(StreamRequest(framesPerSecond: 120), on: fast, []), 120)
        XCTAssertEqual(rate(StreamRequest(framesPerSecond: 120), on: slow, []), 60)
        // 人自己选的。旧版没有「自动」，60 多半没人选过。
        for chosen in [30, 60, 120] { XCTAssertEqual(rate(StreamRequest(framesPerSecond: chosen, isFrameRateAutomatic: false), on: fast, both), chosen) }
        for (old, new) in [(30, 30), (60, 120), (120, 120)] { XCTAssertEqual(rate(StreamRequest(framesPerSecond: old, isFrameRateAutomatic: nil), on: fast, both, showing: 2), new) }
    }

    // MARK: 声音

    func testSoundFollowsTheSwitchAndTheSession() async throws {
        let rig = try await start(), speaker = rig.local.speaker
        await expect("打开声音设备") { speaker.openNow == 1 }
        rig.model.request.playsSound = false
        await expect("关掉") { speaker.openNow == 0 }
        rig.model.request.playsSound = true
        await expect("又打开") { speaker.openNow == 1 }
        rig.network.isDown = true
        await expect("断线") { rig.isReconnecting }
        XCTAssertEqual(speaker.openNow, 1, "断一小会儿不用重开声音设备")
        await rig.desktop.close()
        await expect("离开时放开") { speaker.openNow == 0 }
    }

    /// 关窗口的那一刻连接状态正好在变：迟到的通知不能把声音和剪贴板又打开。打开了就再也没人关，
    /// 剪贴板会一直同步到退出应用。
    func testALatePhaseChangeDoesNotRestartWhatClosingStopped() async throws {
        for _ in 0..<3 {
            let rig = try await start(), speaker = rig.local.speaker, machine = rig.host.machine
            rig.model.sendsClipboard = true
            await expect("都开着") { speaker.openNow == 1 && machine.now.clipboardChannels == 1 }
            rig.model.phase = .reconnecting(since: .now)
            await rig.desktop.close()
            await expect("都关掉") { speaker.openNow == 0 && machine.now.clipboardChannels == 0 }
            await pause(300)
            XCTAssertEqual(speaker.openNow, 0)
            XCTAssertEqual(machine.now.clipboardChannels, 0)
        }
    }

    func testABrokenSpeakerIsReportedAndCanBeRetried() async throws {
        let rig = try await start { local, _ in local.speaker.isBroken = true }
        await expect("告诉人") { rig.model.notice?.contains("声音设备打不开") == true }
        rig.local.speaker.isBroken = false
        (rig.model.request.playsSound) = false
        (rig.model.request.playsSound) = true
        await expect("再开一次就好") { rig.local.speaker.openNow == 1 }
    }

    // MARK: 剪贴板

    /// 画面一出来就自动控制了。要看「还没去用那台 Mac」时怎么样的，先停下，由测试自己开始。
    private func holdBackControl(_ rig: Rig) async {
        await expect("画面一出来就控制") { rig.model.isControlling }
        rig.model.perform(.stopControlling)
    }

    /// 那台 Mac 也有一块剪贴板的一套。
    private func startWithClipboard() async throws -> (Rig, theirs: TestClipboard) {
        let theirs = TestClipboard()
        stops.append { theirs.remove() }
        let rig = try await start { _, host in
            host.machine.arrange { $0.serveClipboard = { await ClipboardSync(channel: $0, pasteboard: theirs.name, directions: $1) { _ in }.run() } }
        }
        await holdBackControl(rig)
        return (rig, theirs)
    }

    func testTheClipboardOnlyGoesTheWaysThatAreSwitchedOn() async throws {
        let (rig, theirs) = try await startWithClipboard()
        let ours = rig.local.clipboard, machine = rig.host.machine
        ours.text = "打开之前复制的"
        XCTAssertEqual(machine.now.clipboardChannels, 0)

        rig.model.sendsClipboard = true
        await expect("只发") { machine.now.clipboardDirections == ClipboardDirections(sendsLocalChanges: false, appliesRemoteChanges: true) }
        await pause(400)
        XCTAssertNil(theirs.text, "还没去用那台 Mac")
        rig.model.perform(.startControlling)
        await expect("开始控制时带过去") { theirs.text == "打开之前复制的" }
        ours.text = "过去"
        await expect("到那边") { theirs.text == "过去" }
        theirs.text = "不该过来"
        await pause(700)
        XCTAssertEqual(ours.text, "过去")

        rig.model.receivesClipboard = true
        await expect("两个方向") { machine.now.clipboardDirections == ClipboardDirections(sendsLocalChanges: true, appliesRemoteChanges: true) && machine.now.clipboardChannels == 1 }
        await pause(400)
        theirs.text = "过来"
        await expect("到这边") { ours.text == "过来" }
        XCTAssertNil(rig.model.notice)
        // 那边的事只有那边知道，不说的话，人在这边粘贴出来的还是「过来」。
        theirs.text = "file:///Users/me/a.txt"
        await expect("说清楚为什么没过来") { rig.model.notice?.contains("那台 Mac 上复制的是文件") == true }

        (rig.model.sendsClipboard, rig.model.receivesClipboard) = (false, false)
        await expect("都关掉") { machine.now.clipboardChannels == 0 }
    }

    private static func isPasteKey(_ event: InputEvent) -> Bool { if case .key(9, _, _, _) = event { true } else { false } }

    private func pressPaste(on screen: RemoteScreenView) {
        let command = CGEventFlags(rawValue: CGEventFlags.maskCommand.rawValue | 0x8)
        for (code, isDown, flags) in [(0x37, true, command), (9, true, command), (9, false, command), (0x37, false, [])] as [(UInt16, Bool, CGEventFlags)] {
            let press = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: isDown)!
            press.flags = flags
            guard let event = NSEvent(cgEvent: press) else { return XCTFail() }
            if event.type == .flagsChanged { screen.flagsChanged(with: event) } else if isDown { _ = screen.performKeyEquivalent(with: event) } else { _ = screen.takesFromMonitor(event) }
        }
    }

    /// 在这边复制、切过去立刻按 ⌘V：那边粘贴的那一刻，剪贴板上必须已经是新的。
    func testPastingWaitsForTheClipboard() async throws {
        let (rig, theirs) = try await startWithClipboard(), machine = rig.host.machine
        let pastes = { machine.now.events.filter(Self.isPasteKey) }, pressPaste = { self.pressPaste(on: rig.desktop.screen) }
        rig.model.sendsClipboard = true
        await expect("开着") { machine.now.clipboardChannels == 1 }
        theirs.text = "那边的旧内容"
        rig.local.clipboard.text = "刚在这边复制的"
        rig.model.perform(.startControlling)
        pressPaste()
        // 机器正忙时，它可能在按下之前就已经送到，那就不用扣。
        XCTAssertTrue(pastes().isEmpty || theirs.text == "刚在这边复制的", "没送到就粘贴了")
        await expect("补发") { pastes().count == 2 }
        XCTAssertEqual(theirs.text, "刚在这边复制的")
        guard case .key(_, true, false, let flags)? = pastes().first else { return XCTFail("\(pastes())") }
        XCTAssertTrue(flags.contains(.command))
        await expect("⌘ 也松开了") { machine.now.events.last == .key(code: 0x37, isDown: false, isRepeat: false, flags: []) }

        // 没有新内容，照常发，一刻也不等。
        let before = machine.now.events.count
        pressPaste()
        await expect("照常发") { machine.now.events.count == before + 4 }

        // 送不过去：不能粘出旧的，要说一声，也不能自己又粘出来。
        machine.arrange { $0.serveClipboard = { channel, _ in while (try? await channel.receive()) != nil {} } }
        rig.model.sendsClipboard = false
        await expect("关掉") { machine.now.clipboardChannels == 0 }
        rig.model.sendsClipboard = true
        await expect("换成不答话的") { machine.now.clipboardChannels == 1 }
        rig.local.clipboard.text = "送不到的"
        let sent = pastes().count
        pressPaste()
        await expect("说一声", within: 8) { rig.model.notice == "剪贴板还没送到，再按一次 ⌘V" }
        XCTAssertEqual(pastes().count, sent)
        pressPaste()
        rig.model.perform(.stopControlling)
        XCTAssertEqual(pastes().count, sent)
    }

    /// 剪贴板那条线要再按一次指纹才接得上。以前每按一次 ⌘V 都白等三秒，再说「再按一次」，再按也一样。
    func testPastingDoesNotWaitForTheFingerprint() async throws {
        let rig = try await start(), machine = rig.host.machine, pastes = { machine.now.events.filter(Self.isPasteKey).count }
        await expect("开始控制") { rig.model.isControlling }
        rig.network.dialError = .ownerNeeded
        (rig.model.waitsForOwner, rig.model.sendsClipboard) = (true, true)
        rig.local.clipboard.text = "刚在这边复制的"
        pressPaste(on: rig.desktop.screen)
        XCTAssertEqual(rig.model.notice, "这次复制的内容送不过去，只能在这台 Mac 上粘贴")
        await pause(100)
        XCTAssertEqual(pastes(), 0)
        pressPaste(on: rig.desktop.screen)
        await expect("再按就照常粘贴那边的") { pastes() == 2 }
    }

    /// 断线以后换一条新的通道接着同步。会话结束就停下，选过的还记着。
    func testTheClipboardComesBackAfterAnOutage() async throws {
        let rig = try await start(), machine = rig.host.machine
        rig.model.sendsClipboard = true
        await expect("开着") { machine.now.clipboardChannels == 1 }
        rig.network.isDown = true
        await expect("断线") { rig.isReconnecting && machine.now.clipboardChannels == 0 }
        rig.network.isDown = false
        await expect("接着同步") { machine.now.clipboardChannels == 1 }
        await rig.host.server.disconnectController()
        await expect("停下") { machine.now.clipboardChannels == 0 }
        XCTAssertTrue(rig.model.sendsClipboard)
    }

    /// 窗口关了再开，这台 Mac 上的剪贴板没变过：送到过的那一份不再送，那边后来复制的还在。
    func testReopeningDoesNotSendTheSameCopyAgain() async throws {
        let (rig, theirs) = try await startWithClipboard()
        rig.model.sendsClipboard = true
        rig.local.clipboard.text = "早先的"
        rig.model.perform(.startControlling)
        await expect("送到") { theirs.text == "早先的" }
        await pause(200)
        await rig.desktop.close()
        theirs.text = "那边后来复制的"

        let again = try RemoteDesktop(host: SavedHost(peer: rig.host.peer), path: rig.network.path, patience: Self.impatient, devices: rig.local.devices, onAction: { _ in }, onPhase: { _ in })
        stops.append { await again.close() }
        rig.window.contentView = again.screen
        again.session.start()
        await expect("又连上") { again.model.phase == .connected }
        again.model.sendsClipboard = true
        await expect("开着") { rig.host.machine.now.clipboardChannels == 1 }
        await expect("有画面") { again.model.isControlling }
        await pause(700)
        XCTAssertEqual(theirs.text, "那边后来复制的")
        rig.local.clipboard.text = "刚复制的"
        await expect("新的照送") { theirs.text == "刚复制的" }
    }

    // MARK: 剪贴板带文件，从画面里拖文件

    /// 两边都能用剪贴板带文件的一套。那台 Mac 上的东西都在 `home` 里。
    private func startWithFiles(machine: FakeHostMachine = FakeHostMachine(), picked: PickedFiles = PickedFiles()) async throws -> (Rig, theirs: TestClipboard, home: URL) {
        let home = try makeHome().home, theirs = TestClipboard(), cache = ClipboardFolder(root: home.appending(path: "Caches/Clipboard"), pasteboard: theirs.name)
        stops.append { theirs.remove() }
        let server = FileServer(roots: [home], dropFolder: home.appending(path: "Downloads/PeaceDesk"), picked: picked, clipboard: cache)
        let rig = try await start(machine: machine) { _, host in
            host.machine.arrange {
                $0.serveClipboard = { await ClipboardSync(channel: $0, pasteboard: theirs.name, directions: $1, onLocalCopy: { picked.copied($0, besides: cache) }) { _ in }.run() }
                $0.serveFiles = { await server.serve($0) }
            }
        }
        await holdBackControl(rig)
        return (rig, theirs, home)
    }

    /// 在这边复制文件，到那边按 ⌘V：传到了才粘贴，不进「下载」。
    func testFilesCopiedHereArePastedThere() async throws {
        let (rig, theirs, home) = try await startWithFiles(), machine = rig.host.machine, file = try makeLocalFile(rig, bytes: 100_000)
        rig.model.sendsClipboard = true
        await expect("开着") { machine.now.clipboardChannels == 1 }
        theirs.text = "那边的旧内容"
        rig.local.clipboard.files = [file]
        await pause(400)
        XCTAssertEqual(theirs.text, "那边的旧内容", "还没去用那台 Mac")
        rig.model.perform(.startControlling)
        pressPaste(on: rig.desktop.screen)
        await expect("粘贴") { machine.now.events.filter(Self.isPasteKey).count == 2 }
        XCTAssertEqual(theirs.files.map(\.lastPathComponent), ["发过去.bin"])
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(theirs.files.first)), try Data(contentsOf: file))
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appending(path: "Downloads/PeaceDesk/发过去.bin").path))
        XCTAssertNil(rig.model.copiedFiles)
        XCTAssertNil(rig.model.notice)
    }

    /// 在那边复制的文件，人离开画面才取，取来就能在这边粘贴，也不会又送回去。
    func testFilesCopiedThereCanBePastedHereAfterLeaving() async throws {
        let (rig, theirs, home) = try await startWithFiles(), machine = rig.host.machine
        (rig.model.sendsClipboard, rig.model.receivesClipboard) = (true, true)
        await expect("开着") { machine.now.clipboardChannels == 1 && machine.now.clipboardDirections?.sendsLocalChanges == true }
        rig.model.perform(.startControlling)
        theirs.files = [home.appending(path: "文稿")]
        await pause(700)
        XCTAssertEqual(rig.local.clipboard.files, [], "多半只在那边用")
        XCTAssertNil(rig.model.copiedFiles)
        rig.model.perform(.stopControlling)
        let pasted = try await rig.local.clipboard.pasteElsewhere(), folder = try XCTUnwrap(pasted.first)
        XCTAssertEqual(folder.lastPathComponent, "文稿")
        XCTAssertEqual(try String(contentsOf: folder.appending(path: "笔记.txt"), encoding: .utf8), "内容")
        XCTAssertNil(rig.model.notice)

        let change = NSPasteboard.changeCount(of: theirs.name)
        rig.model.perform(.startControlling)
        await pause(700)
        XCTAssertEqual(NSPasteboard.changeCount(of: theirs.name), change, "那边本来就有")
    }

    /// 占着这么大，里面都是零。
    private func makeFile(_ name: String, in folder: URL, bytes: Int) throws -> URL {
        let file = folder.appending(path: name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: file.path, contents: nil)
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: UInt64(bytes))
        try handle.close()
        return file
    }

    /// 在那台 Mac 上复制，等这边记下。那时人正在用它。
    private func copyThere(_ file: URL, on theirs: TestClipboard, in rig: Rig) async {
        rig.model.receivesClipboard = true
        await expect("开着") { rig.host.machine.now.clipboardDirections?.sendsLocalChanges == true && rig.host.machine.now.clipboardChannels == 1 }
        rig.model.perform(.startControlling)
        await pause(400)
        theirs.files = [file]
        await pause(700)
    }

    /// 给画面让路时起步慢，几秒就快起来。照起步的速度估，局域网里几十 MB 的就不能马上粘贴，几百 MB 的说成「没有自动取」。
    func testFilesOfAnOrdinarySizeAreFetchedWhileWatching() async throws {
        for (bytes, isQuick) in [(40_000_000, true), (300_000_000, false)] {
            let (rig, theirs, home) = try await startWithFiles()
            rig.model.route = ConnectionRoute(kind: .localNetwork, address: "127.0.0.1")
            await copyThere(try makeFile("录屏.mov", in: home, bytes: bytes), on: theirs, in: rig)
            await expect("线路空着就放开", within: 25) { rig.desktop.files.client.throttle.bytesPerSecond == FileSpeedWhileWatching.Ramp.sameNetwork.start }
            let before = NSPasteboard.changeCount(of: rig.local.clipboard.name)
            rig.model.perform(.stopControlling)
            if isQuick {
                XCTAssertNotEqual(NSPasteboard.changeCount(of: rig.local.clipboard.name), before, "先占好位置，马上去粘贴也对")
                XCTAssertNil(rig.model.copiedFiles)
            } else {
                await expect("自己去取") { if case .fetching = rig.model.copiedFiles { true } else { false } }
            }
        }
    }

    /// 「没有自动取」是人走了以后才说的，回来才看得见。一回来就收走的话，那个按钮永远点不到。
    func testTheOfferToFetchIsStillThereOnReturn() async throws {
        let (rig, theirs, home) = try await startWithFiles()
        await copyThere(try makeFile("大.mov", in: home, bytes: 1 << 30 + 1), on: theirs, in: rig)
        rig.model.perform(.stopControlling)
        guard let offer = rig.model.copiedFiles, case .notFetched = offer else { return XCTFail("\(String(describing: rig.model.copiedFiles))") }
        rig.model.perform(.startControlling)
        XCTAssertTrue(rig.model.isControlling)
        XCTAssertEqual(rig.model.copiedFiles, offer)
        rig.model.perform(.fetchCopiedFiles)
        await expect("在文件面板里取") { rig.model.files.transfers.first?.name == "大.mov" }
        XCTAssertNil(rig.model.copiedFiles)
    }

    /// 关掉共用就是不想给了：正在送的停下，那边的剪贴板不动，扣着的 ⌘V 也不补发。
    func testTurningOffSharingStopsTheFilesBeingSent() async throws {
        let (rig, theirs, _) = try await startWithFiles(), machine = rig.host.machine, file = try makeFile("合同.pdf", in: rig.local.folder, bytes: 5_000_000)
        rig.model.sendsClipboard = true
        await expect("开着") { machine.now.clipboardChannels == 1 }
        rig.model.perform(.startControlling)
        await expect("控制着") { rig.model.isControlling }
        theirs.text = "那边的"
        rig.local.clipboard.files = [file]
        pressPaste(on: rig.desktop.screen)
        await expect("正在传") { rig.model.copiedFiles != nil && machine.now.fileChannels == 1 }
        rig.model.sendsClipboard = false
        XCTAssertNil(rig.model.copiedFiles)
        await expect("停下") { machine.now.fileChannels == 0 }
        await pause(300)
        XCTAssertEqual(theirs.text, "那边的")
        XCTAssertEqual(machine.now.events.filter(Self.isPasteKey).count, 0)
    }

    /// 等着文件的时候回到这台 Mac 上复制了一句话，文件就不传了。当时说了也看不到，人回来的时候要说。
    func testTheUserHearsOnReturnThatTheFilesWereDropped() async throws {
        let (rig, _, _) = try await startWithFiles(), machine = rig.host.machine, file = try makeFile("录屏.mov", in: rig.local.folder, bytes: 8_000_000)
        rig.model.sendsClipboard = true
        await expect("开着") { machine.now.clipboardChannels == 1 }
        rig.model.perform(.startControlling)
        await expect("控制着") { rig.model.isControlling }
        rig.local.clipboard.files = [file]
        pressPaste(on: rig.desktop.screen)
        await expect("正在传") { rig.model.copiedFiles != nil && machine.now.fileChannels == 1 }
        rig.model.perform(.stopControlling)
        rig.local.clipboard.text = "一句话"
        await expect("停下") { rig.model.copiedFiles == nil && machine.now.fileChannels == 0 }
        XCTAssertNil(rig.model.notice)
        rig.model.perform(.startControlling)
        XCTAssertEqual(rig.model.notice, "又复制了别的，刚才的文件没有传完")
        rig.model.notice = nil
        rig.model.perform(.stopControlling)
        rig.model.perform(.startControlling)
        XCTAssertNil(rig.model.notice, "说过了")
    }

    /// 断了一下又连上，人没走开：按过 ⌘V 的文件接着传，不能当成又复制了别的。
    func testFilesBeingPastedSurviveAnOutage() async throws {
        let (rig, theirs, _) = try await startWithFiles(), machine = rig.host.machine, file = try makeFile("录屏.mov", in: rig.local.folder, bytes: 8_000_000)
        rig.model.sendsClipboard = true
        await expect("开着") { machine.now.clipboardChannels == 1 }
        rig.model.perform(.startControlling)
        await expect("控制着") { rig.model.isControlling }
        rig.local.clipboard.files = [file]
        pressPaste(on: rig.desktop.screen)
        await expect("正在传") { rig.model.copiedFiles != nil && machine.now.fileChannels == 1 }
        rig.network.isDown = true
        await expect("断线") { rig.isReconnecting && !rig.model.isControlling }
        rig.network.isDown = false
        await expect("接着控制") { rig.model.isControlling }
        await pause(200)
        XCTAssertNotNil(rig.model.copiedFiles)
        await expect("传到", within: 15) { theirs.files.map(\.lastPathComponent) == ["录屏.mov"] }
        XCTAssertNotEqual(rig.model.notice, "又复制了别的，刚才的文件没有传完")
    }

    /// 不想收了，记着的也不再去取：不然人一离开画面，这台 Mac 剪贴板上的就被换掉了。
    func testTurningOffSharingForgetsTheFilesCopiedThere() async throws {
        let (rig, theirs, home) = try await startWithFiles()
        rig.local.clipboard.text = "这边的"
        await copyThere(home.appending(path: "文稿"), on: theirs, in: rig)
        rig.model.receivesClipboard = false
        rig.model.perform(.stopControlling)
        await pause(400)
        XCTAssertEqual(rig.local.clipboard.text, "这边的")
        XCTAssertEqual(rig.host.machine.now.fileChannels, 0)
    }

    /// 断着的时候人走开了，恢复以后不会再来一次「离开」。
    func testFilesCopiedBeforeAnOutageAreFetchedOnceItIsOver() async throws {
        for copiesHereMeanwhile in [false, true] {
            let (rig, theirs, home) = try await startWithFiles()
            rig.local.clipboard.text = "这边原来的"
            await copyThere(home.appending(path: "文稿"), on: theirs, in: rig)
            rig.network.isDown = true
            await expect("断线") { rig.isReconnecting }
            rig.model.perform(.stopControlling)
            if copiesHereMeanwhile { rig.local.clipboard.text = "断着的时候复制的" }
            await pause(200)
            XCTAssertNotNil(rig.local.clipboard.text)
            rig.network.isDown = false
            await expect("接着同步") { rig.host.machine.now.clipboardChannels == 1 }
            if copiesHereMeanwhile {
                await pause(500)
                XCTAssertEqual(rig.local.clipboard.text, "断着的时候复制的")
            } else {
                await expect("去取") { NSPasteboard.withExclusiveUse(of: rig.local.clipboard.name) { $0.types?.contains(.fileURL) == true } }
                let pasted = try await rig.local.clipboard.pasteElsewhere()
                XCTAssertEqual(pasted.map(\.lastPathComponent), ["文稿"])
            }
        }
    }

    /// 那台 Mac 还是旧版，收不了也给不了：照旧说用文件面板，不去传。
    func testAnOlderHostIsNotAskedForWhatItCannotDo() async throws {
        let (rig, theirs) = try await startWithClipboard(), machine = rig.host.machine, file = try makeLocalFile(rig, bytes: 10)
        rig.model.abilities = []
        (rig.model.sendsClipboard, rig.model.receivesClipboard) = (true, true)
        await expect("开着") { machine.now.clipboardChannels == 1 && machine.now.clipboardDirections == ClipboardDirections(sendsLocalChanges: true, appliesRemoteChanges: true) }
        rig.model.perform(.startControlling)
        rig.local.clipboard.files = [file]
        await expect("送不过去") { rig.model.notice == "复制的是文件，没有送过去。把它拖到画面上，或者用文件面板" }
        theirs.files = [file]
        await expect("取不过来") { rig.model.notice == "那台 Mac 上复制的是文件，没有取过来。要拿过来就用文件面板" }
        rig.model.perform(.stopControlling)
        await pause(300)
        XCTAssertEqual(machine.now.fileChannels, 0)
        XCTAssertNil(rig.model.copiedFiles)
        XCTAssertEqual(rig.local.clipboard.files, [file])
    }

    /// 在那台 Mac 上拖着文件，一直拖出了窗口：在这边接着拖，那边取消，键盘也还给这台 Mac。
    func testDraggingAFileOutOfThePicture() async throws {
        let machine = FakeHostMachine(), picked = PickedFiles(), dragged = TestClipboard()
        stops.append { dragged.remove() }
        machine.arrange { $0.watchDrags = { DragWatch(pasteboard: dragged.name, picked: picked, onDrag: $0) } }
        let (rig, _, home) = try await startWithFiles(machine: machine, picked: picked), screen = rig.desktop.screen
        await expect("画面") { rig.desktop.picture.pictureRect == CGRect(x: 0, y: 50, width: 800, height: 500) }
        func mouse(_ type: NSEvent.EventType) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: NSPoint(x: 400, y: 300), modifierFlags: [], timestamp: 0, windowNumber: rig.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        rig.model.perform(.startControlling)
        let before = machine.now.events.count
        screen.mouseDown(with: mouse(.leftMouseDown))
        await expect("按下") { machine.now.events.count == before + 1 }
        dragged.files = [home.appending(path: "文稿/笔记.txt")]
        rig.local.dragPlace = .outside
        await expect("接过来") {
            screen.mouseDragged(with: mouse(.leftMouseDragged))
            return rig.local.draggedOut.count == 1
        }
        let file = try XCTUnwrap(rig.local.draggedOut.first?.first as? NSURL) as URL
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "内容")
        await expect("那边取消") { machine.now.cancelledDrags.count == 1 }
        XCTAssertFalse(rig.model.isControlling)
        await pause(200)
        XCTAssertFalse(machine.now.events.contains { if case .button(0, isDown: false, _, _, _) = $0 { true } else { false } }, "那边没有放下去")
    }

    // MARK: 文件

    /// 那台 Mac 的访达里选中过什么。测试里不会真的去打开访达。
    private let shownThere = Recorder<[String]>()

    /// 被控机上的主目录：一个文件夹、一个文件，和一个隐藏的。
    private func makeHome() throws -> (home: URL, server: FileServer) {
        let home = FileManager.default.temporaryDirectory.appending(path: "peacedesk-home-\(UUID().uuidString)")
        stops.append { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(at: home.appending(path: "文稿"), withIntermediateDirectories: true)
        try Data("内容".utf8).write(to: home.appending(path: "文稿/笔记.txt"))
        try Data().write(to: home.appending(path: ".隐藏"))
        return (home, FileServer(roots: [home], dropFolder: home.appending(path: "Downloads/PeaceDesk"), reveal: { [shownThere] in shownThere.record($0.map(\.path)) }))
    }

    /// 有文件可传的一台。
    private func startWithFiles() async throws -> (rig: Rig, home: URL) {
        let (home, server) = try makeHome()
        return (try await start { _, host in host.machine.arrange { $0.serveFiles = { await server.serve($0) } } }, home)
    }

    private func makeLocalFile(_ rig: Rig, bytes: Int = 3 << 20) throws -> URL {
        let file = rig.local.folder.appending(path: "发过去.bin")
        try FileManager.default.createDirectory(at: rig.local.folder, withIntermediateDirectories: true)
        try Data((0..<bytes).map { _ in UInt8.random(in: 0...255) }).write(to: file)
        return file
    }

    func testBrowsingFetchingAndSending() async throws {
        let (home, server) = try makeHome()
        let rig = try await start { _, host in host.machine.arrange { $0.serveFiles = { await server.serve($0) } } }, files = rig.model.files
        files.perform(.open(path: nil))
        XCTAssertTrue(files.isLoading)
        await expect("主目录") { files.items.map(\.name) == ["文稿"] && !files.isLoading }
        XCTAssertNil(files.parent)
        files.perform(.open(path: files.items[0].id))
        await expect("文件夹") { files.items.map(\.name) == ["笔记.txt"] && files.items[0].bytes == 6 && files.parent != nil }

        files.perform(.fetch([files.items[0].id]))
        await expect("取回来") { files.transfers.first?.state == .finished }
        XCTAssertEqual(try String(contentsOf: rig.local.folder.appending(path: "笔记.txt"), encoding: .utf8), "内容")
        XCTAssertEqual(files.transfers.first?.name, "笔记.txt")
        files.perform(.reveal(files.transfers[0].id))
        XCTAssertEqual(rig.local.revealed.map { $0.map(\.lastPathComponent) }, [["笔记.txt"]])

        let file = try makeLocalFile(rig)
        files.perform(.send([file]))
        await expect("发过去") { files.transfers.first?.state == .finished && files.transfers.first?.direction == .toHost }
        XCTAssertEqual(try Data(contentsOf: home.appending(path: "Downloads/PeaceDesk/发过去.bin")), try Data(contentsOf: file))
        XCTAssertEqual(files.transfers.first.map { [$0.doneBytes, $0.totalBytes] }, [3 << 20, 3 << 20])
        XCTAssertEqual(files.transfers.first?.savedIn.map { Wording.folderName($0, home: files.roots.first) }, "下载 → PeaceDesk")
        XCTAssertFalse(files.isShown, "传成了不打扰人，进度看工具栏")

        files.perform(.open(path: "/etc"))
        await expect("不让看") { files.problem != nil && !files.isLoading }
        XCTAssertEqual(files.items.map(\.name), ["笔记.txt"], "打不开时留着原来的")
        files.perform(.clearFinished)
        XCTAssertTrue(files.transfers.isEmpty)
    }

    /// 路径上画出来的每一级都要真的点得开：被控端只让看它报来的那几个位置，再往上点一次就报一次错。
    func testEveryLevelShownOnThePathIsAllowedByTheHost() async throws {
        let (home, server) = try makeHome()
        let rig = try await start { _, host in host.machine.arrange { $0.serveFiles = { await server.serve($0) } } }, files = rig.model.files
        files.perform(.open(path: home.path + "/文稿"))
        await expect("文件夹") { files.items.map(\.name) == ["笔记.txt"] && !files.isLoading }
        let levels = FilePanel.levels(of: files.path, from: files.roots)
        XCTAssertEqual(levels.map(\.name), ["主目录", "文稿"])
        for level in levels {
            files.perform(.open(path: level.path))
            await expect("打开「\(level.name)」") { !files.isLoading }
            XCTAssertNil(files.problem, "「\(level.name)」")
        }
    }

    func testNothingTransferredIsAFailureNotASuccess() async throws {
        let (home, server) = try makeHome()
        let rig = try await start { _, host in host.machine.arrange { $0.serveFiles = { await server.serve($0) } } }, files = rig.model.files
        files.perform(.fetch([home.path + "/没有这个"]))
        await expect("失败") { if case .failed = files.transfers.first?.state { true } else { false } }
        XCTAssertEqual(files.transfers.first?.skipped.count, 1)
        XCTAssertTrue(files.isShown, "没传成要让人看到为什么")

        // 清掉传好了的，没传成的还在；漏了几样的也算没传好。
        files.perform(.fetch([home.path + "/文稿/笔记.txt"]))
        await expect("取回来") { files.transfers.first?.state == .finished }
        files.perform(.fetch([home.path + "/文稿/笔记.txt", home.path + "/没有这个"]))
        await expect("取回一个") { files.transfers.count == 3 && files.transfers.first?.state == .finished }
        files.perform(.clearFinished)
        XCTAssertEqual(files.transfers.map(\.skipped.count), [1, 1])
        files.perform(.clearEnded)
        XCTAssertTrue(files.transfers.isEmpty)
    }

    /// 存进面板正开着的文件夹，存完马上看得到；「在那台 Mac 上显示」真的让那边去选中它。
    func testFilesGoIntoTheOpenFolderAndCanBeShownThere() async throws {
        let (rig, home) = try await startWithFiles(), files = rig.model.files, file = try makeLocalFile(rig, bytes: 1_000)
        XCTAssertTrue(rig.model.abilities.isSuperset(of: [.storesIntoChosenFolder, .revealsFiles]))
        files.perform(.open(path: home.path + "/文稿"))
        await expect("文件夹") { files.items.map(\.name) == ["笔记.txt"] && !files.isLoading }
        files.perform(.send([file], into: files.path))
        await expect("存好了，列表里也有了") { files.transfers.first?.state == .finished && Set(files.items.map(\.name)) == ["发过去.bin", "笔记.txt"] }
        XCTAssertEqual(files.transfers[0].savedIn, files.path)
        files.perform(.reveal(files.transfers[0].id))
        await expect("在那边选中") { self.shownThere.actions == [[files.path + "/发过去.bin"]] }
        XCTAssertEqual(rig.local.revealed, [], "这边的访达里没有这个文件")

        // 已经被人挪走了，说清楚，不能点了没反应。
        try FileManager.default.removeItem(at: home.appending(path: "文稿/发过去.bin"))
        files.perform(.reveal(files.transfers[0].id))
        await expect("说清楚") { files.transfers[0].revealProblem?.contains("找不到") == true }
    }

    // MARK: 拖进画面

    /// 拖着文件停在画面上：那边认出是哪个文件夹，这边就说哪个，松手真的存进去。
    func testFilesDroppedOnThePictureGoIntoTheFolderUnderThePointer() async throws {
        let home = try makeHome().home, documents = home.appending(path: "文稿"), left = CGRect(x: 0, y: 0, width: 0.5, height: 1)
        // 画面左半边是「文稿」，右半边什么都不是。
        let server = FileServer(roots: [home], dropFolder: home.appending(path: "Downloads/PeaceDesk"), folderUnderPointer: { $0.x < 0.5 ? (documents, left) : nil }, reveal: { _ in })
        let rig = try await start { _, host in host.machine.arrange { $0.serveFiles = { await server.serve($0) } } }, files = rig.model.files, file = try makeLocalFile(rig, bytes: 1_000)
        func real(_ url: URL) throws -> String { try XCTUnwrap(url.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath) }
        XCTAssertTrue(rig.model.abilities.contains(.findsFolderUnderPointer))

        files.perform(.aim(at: DropPoint(x: 0.1, y: 0.1)))
        XCTAssertEqual(files.dropDestination, .asking)
        let folder = DropFolder(path: try real(documents), home: try real(home), area: left)
        await expect("说得出是哪个") { files.dropDestination == .folder(folder) }
        files.perform(.aim(at: DropPoint(x: 0.9, y: 0.1)))
        await expect("那里没有文件夹") { files.dropDestination == .receivingFolder }
        files.perform(.drop([file], at: DropPoint(x: 0.9, y: 0.1)))
        files.perform(.aim(at: nil))
        await expect("存好了") { files.transfers.first?.state == .finished }
        XCTAssertEqual(files.transfers[0].savedIn, try real(home) + "/Downloads/PeaceDesk")

        // 刚移过去就松手，答复还没到：存进松手处的，不是上一处的。
        files.perform(.aim(at: DropPoint(x: 0.8, y: 0.1)))
        await expect("那里没有文件夹") { files.dropDestination == .receivingFolder }
        files.perform(.aim(at: DropPoint(x: 0.2, y: 0.1)))
        files.perform(.drop([file], at: DropPoint(x: 0.2, y: 0.1)))
        files.perform(.aim(at: nil))
        XCTAssertEqual(files.dropDestination, .receivingFolder)
        await expect("又存好了") { files.transfers.count == 2 && files.transfers[0].state == .finished }
        XCTAssertEqual(files.transfers[0].savedIn, folder.path)
    }

    /// 那台 Mac 答不上来：说了存到「下载 → PeaceDesk」，松手就存在那里，不再改口。
    func testDroppingWhenTheHostCannotSayWhere() async throws {
        let (rig, home) = try await startWithFiles(), files = rig.model.files, file = try makeLocalFile(rig, bytes: 1_000)
        files.perform(.aim(at: DropPoint(x: 0.1, y: 0.1)))
        await expect("问不到") { files.dropDestination == .receivingFolder }
        files.perform(.aim(at: DropPoint(x: 0.2, y: 0.1)))
        await pause(100)
        XCTAssertEqual(files.dropDestination, .receivingFolder)
        files.perform(.drop([file], at: DropPoint(x: 0.2, y: 0.1)))
        await expect("存好了") { files.transfers.first?.state == .finished }
        XCTAssertTrue(FileManager.default.fileExists(atPath: home.path + "/Downloads/PeaceDesk/发过去.bin"))
    }

    // MARK: 拖到访达

    private func makeDesktop(_ rig: Rig) throws -> URL {
        let desktop = rig.local.folder.appending(path: "桌面")
        try FileManager.default.createDirectory(at: desktop, withIntermediateDirectories: true)
        return desktop
    }

    /// 系统来要一项。返回它最后得到的答复。
    private func deliver(_ path: String, to destination: URL, in files: FilePanelModel) -> Task<String, Never> {
        Task {
            do {
                try await files.deliver(path, destination)
                return "放好了"
            } catch { return error is CancellationError ? "取消" : (error as? FileProblem)?.kind.rawValue ?? "\(error)" }
        }
    }

    /// 一起拖的几项，系统一项一项地来要。合成一批传，放在它说的位置，每一项都有自己的答复。
    func testDraggedItemsArriveExactlyWhereFinderAsks() async throws {
        let (rig, home) = try await startWithFiles(), files = rig.model.files, desktop = try makeDesktop(rig)
        let wanted = [("文稿/笔记.txt", "笔记 2.txt"), ("文稿", "文稿"), ("没有这个", "没有这个")]
        let answers = wanted.map { deliver(home.path + "/" + $0.0, to: desktop.appending(path: $0.1), in: files) }
        var said: [String] = []
        for answer in answers { said.append(await answer.value) }
        XCTAssertEqual(said, ["放好了", "放好了", "notFound"])
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: desktop.path)), ["笔记 2.txt", "文稿"])
        XCTAssertEqual(try String(contentsOf: desktop.appending(path: "文稿/笔记.txt"), encoding: .utf8), "内容")
        await expect("面板里只有一行") { files.transfers.map(\.state) == [.finished] }
        XCTAssertEqual(files.transfers[0].name, "笔记.txt 等 3 项")
        XCTAssertEqual(files.transfers[0].skipped.count, 1)
        files.perform(.reveal(files.transfers[0].id))
        XCTAssertEqual(rig.local.revealed.map { Set($0.map(\.lastPathComponent)) }, [["笔记 2.txt", "文稿"]])
    }

    /// 拖到一半断了线：接上以后传完，访达那边一直等着就好。
    func testADraggedItemSurvivesAnOutage() async throws {
        let (home, server) = try makeHome(), rig = try await start(), files = rig.model.files, machine = rig.host.machine, desktop = try makeDesktop(rig)
        let answer = deliver(home.path + "/文稿", to: desktop.appending(path: "文稿"), in: files)
        await expect("开了通道") { machine.now.fileChannels == 1 }
        rig.network.isDown = true
        await expect("等着恢复", within: 2) { rig.isReconnecting && files.transfers.first?.state == .waitingToResume }
        machine.arrange { $0.serveFiles = { await server.serve($0) } }
        rig.network.isDown = false
        let said = await answer.value
        XCTAssertEqual(said, "放好了")
        XCTAssertEqual(try String(contentsOf: desktop.appending(path: "文稿/笔记.txt"), encoding: .utf8), "内容")
    }

    /// 取消、关窗口：访达那边都要有答复，不能一直等着，桌面上也不留半截。
    func testDraggedItemsAreAnsweredWhenCancelledOrTheWindowCloses() async throws {
        let rig = try await start(), files = rig.model.files, machine = rig.host.machine, desktop = try makeDesktop(rig)
        let cancelled = deliver("/a", to: desktop.appending(path: "a"), in: files)
        await expect("开了通道") { machine.now.fileChannels == 1 }
        files.perform(.cancel(files.transfers[0].id))
        var said = await cancelled.value
        XCTAssertEqual(said, "取消")

        let running = deliver("/b", to: desktop.appending(path: "b"), in: files)
        await expect("又开了一条") { machine.now.fileChannels == 1 && files.transfers.count == 2 }
        // 这一个还在等着凑成一批，没开始取。
        let waiting = deliver("/c", to: desktop.appending(path: "c"), in: files)
        await Task.yield()
        await rig.desktop.close()
        let late = deliver("/d", to: desktop.appending(path: "d"), in: files)
        for answer in [running, waiting, late] {
            said = await answer.value
            XCTAssertEqual(said, "取消")
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: desktop.path), [])
    }

    /// A6 的接线部分：断线后马上停下等着，连上后换一条通道接着传完。
    func testATransferSurvivesAnOutage() async throws {
        let (home, server) = try makeHome(), rig = try await start(), files = rig.model.files, machine = rig.host.machine
        // 先接一个不答话的，传输就停在一半。
        let file = try makeLocalFile(rig)
        files.perform(.send([file]))
        await expect("开了通道") { machine.now.fileChannels == 1 }
        rig.network.isDown = true
        await expect("等着恢复，不用等通道自己超时", within: 2) { rig.isReconnecting && files.transfers.first?.state == .waitingToResume }
        machine.arrange { $0.serveFiles = { await server.serve($0) } }
        rig.network.isDown = false
        await expect("传完", within: 8) { files.transfers.first?.state == .finished }
        XCTAssertEqual(try Data(contentsOf: home.appending(path: "Downloads/PeaceDesk/发过去.bin")), try Data(contentsOf: file))
    }

    /// 点「立即重连」不能比不点更糟：网络过了很久才回来，等着续传的也要接着等，不能当成连不上而失败。
    func testReconnectingByHandKeepsATransferWaiting() async throws {
        let (home, server) = try makeHome(), rig = try await start(), files = rig.model.files, machine = rig.host.machine, file = try makeLocalFile(rig)
        files.perform(.send([file]))
        await expect("开了通道") { machine.now.fileChannels == 1 }
        rig.network.isDown = true
        await expect("等着恢复", within: 2) { rig.isReconnecting && files.transfers.first?.state == .waitingToResume }
        rig.model.perform(.reconnect)
        await pause(1_200)
        XCTAssertTrue(rig.isReconnecting, "\(rig.model.phase)")
        XCTAssertEqual(files.transfers.first?.state, .waitingToResume)
        machine.arrange { $0.serveFiles = { await server.serve($0) } }
        rig.network.isDown = false
        await expect("传完", within: 8) { files.transfers.first?.state == .finished }
        XCTAssertEqual(try Data(contentsOf: home.appending(path: "Downloads/PeaceDesk/发过去.bin")), try Data(contentsOf: file))
    }

    func testCancellingAndEndingTheSessionStopTransfers() async throws {
        let rig = try await start(), files = rig.model.files, machine = rig.host.machine, file = try makeLocalFile(rig, bytes: 10)
        files.perform(.send([file]))
        await expect("开了通道") { machine.now.fileChannels == 1 }
        files.perform(.cancel(files.transfers[0].id))
        XCTAssertEqual(files.transfers.first?.state, .cancelled)
        await expect("通道关了") { machine.now.fileChannels == 0 }

        files.perform(.send([file]))
        await expect("又开了一条") { machine.now.fileChannels == 1 }
        await rig.host.server.disconnectController()
        await expect("说清楚为什么停了") { if case .failed(let reason) = files.transfers.first?.state { reason.contains("断开") } else { false } }
        XCTAssertEqual(files.transfers.last?.state, .cancelled)
    }

    /// 那边断开了，不会再自己连上：普通的下次接着传，拖到访达的要从头来，两样说清楚。
    func testEndingTheSessionSaysWhichOnesMustStartOver() async throws {
        let rig = try await start(), files = rig.model.files, machine = rig.host.machine, desktop = try makeDesktop(rig), file = try makeLocalFile(rig, bytes: 10)
        files.perform(.send([file]))
        let dragged = deliver("/b", to: desktop.appending(path: "b"), in: files)
        await expect("开了两条通道") { machine.now.fileChannels == 2 }
        await rig.host.server.disconnectController()
        _ = await dragged.value
        await expect("都停了") { files.transfers.count == 2 && files.transfers.allSatisfy(\.hasEnded) }
        for transfer in files.transfers {
            let next = transfer.startsOver ? "下次要从头再来。" : "下次再传同一个文件，会接着传。"
            XCTAssertEqual(transfer.state, .failed(reason: "已经和那台 Mac 断开。" + next))
        }
        XCTAssertEqual(files.transfers.map(\.startsOver), [true, false])
    }

    // MARK: 给画面让路

    /// 在看画面就限着。同一个网络看过一眼空着的线路就放开，私有网络一直慢慢来。窗口最小化了就不用让。
    func testFilesYieldOnlyWhileSomeoneIsWatching() async throws {
        let rig = try await start(), throttle = rig.desktop.files.client.throttle, careful = FileSpeedWhileWatching.Ramp.careful.start, open = FileSpeedWhileWatching.Ramp.sameNetwork.start
        await expect("连上就开始让") { throttle.bytesPerSecond != nil }
        rig.model.request.isWatching = false
        XCTAssertNil(throttle.bytesPerSecond)
        rig.model.request.isWatching = true
        XCTAssertEqual(throttle.bytesPerSecond, careful)
        await expect("线路空着就放开", within: 25) { throttle.bytesPerSecond == open }
        rig.model.request.framesPerSecond = 30
        XCTAssertEqual(throttle.bytesPerSecond, open, "改别的设置不能从头来")
        // 没断线，只是换了条路：重新连上时那台 Mac 换成从私有网络连得到。
        rig.model.route = ConnectionRoute(kind: .privateNetwork, address: "100.64.0.2")
        await expect("换了一种网络，从慢的重新来") { throttle.bytesPerSecond == careful }
        rig.network.isDown = true
        await expect("断线了不用让") { throttle.bytesPerSecond == nil }
    }

    /// 网络没事就越来越快，画面挤了就慢下来。
    func testTheSpeedFollowsThePicture() async throws {
        let files = RemoteFiles(model: FilePanelModel(), downloads: URL(filePath: "/tmp"), reveal: { _ in }) { throw CancellationError() }, throttle = files.client.throttle
        files.adjustSpeed(roundTrip: 20, loss: 0)
        XCTAssertNil(throttle.bytesPerSecond, "没在看就不限")
        files.makeRoomForPicture(true, isLocal: false)
        try await throttle.take(600_000)
        files.adjustSpeed(roundTrip: 20, loss: 0)
        XCTAssertEqual(throttle.bytesPerSecond, 1_250_000)
        try await throttle.take(1_000_000)
        files.adjustSpeed(roundTrip: 90, loss: 0)
        XCTAssertEqual(throttle.bytesPerSecond, 500_000, "这一秒传了 1 MB，减半")
        files.makeRoomForPicture(true, isLocal: false)
        XCTAssertEqual(throttle.bytesPerSecond, 500_000, "一直在看，不能从头来")
        files.makeRoomForPicture(true, isLocal: true)
        XCTAssertEqual(throttle.bytesPerSecond, 1_000_000, "换了一种网络，以前量到的不作数了")
    }

    /// 让路的时候说一声，人点了「优先传文件」，这一批就不再等。
    func testATransferSaysWhenItYieldsAndCanBePutFirst() async throws {
        let (rig, home) = try await startWithFiles(), files = rig.model.files, file = home.appending(path: "大.bin")
        // 同一个网络几秒就传完了，来不及说。私有网络从每秒 1 MB 起，一直让着的话要传十几秒。
        rig.model.route = ConnectionRoute(kind: .privateNetwork, address: "100.64.0.2")
        FileManager.default.createFile(atPath: file.path, contents: nil)
        try FileHandle(forWritingTo: file).truncate(atOffset: 120 << 20)
        files.perform(.fetch([file.path]))
        await expect("说一声", within: 25) { files.transfers.first?.yieldsToPicture == true }
        XCTAssertNotNil(files.transfers.first?.secondsLeft)
        files.perform(.prioritize(files.transfers[0].id))
        XCTAssertEqual(files.transfers.first?.yieldsToPicture, false)
        let start = ContinuousClock.now
        await expect("传完", within: 20) { files.transfers.first?.state == .finished }
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(8), "还在按原来的速度传")
    }

    // MARK: 统计

    func testLatencyIsSplitIntoItsParts() throws {
        let meter = PictureMeter(), frame = SyntheticScreen(width: 64, height: 64, pages: 1).scrolling(0, capturedAt: 0)
        func picture(_ capturedAt: UInt64?) -> ReceivedPicture {
            ReceivedPicture(frame: frame, id: FrameID(1), epoch: 0, capturedAt: capturedAt, firstPacketAt: 0, completedAt: 20_000, decodedAt: 23_000)
        }
        meter.presented(picture(10_000), at: 31_000)
        meter.presented(picture(12_000), at: 33_000)
        meter.presented(picture(nil), at: 40_000)
        let (shown, latency) = meter.take(encode: 5)
        XCTAssertEqual(shown, 3)
        XCTAssertEqual(latency, PictureLatency(encode: 5, network: 4, decode: 3, display: 9))
        XCTAssertNil(meter.take(encode: 5).latency, "取走以后重新数")
        // 对时的误差不能让延迟变成负的。
        meter.presented(picture(30_000), at: 22_000)
        XCTAssertEqual(meter.take(encode: 5).latency, PictureLatency(encode: 5, network: 0, decode: 3, display: 0))
    }
}

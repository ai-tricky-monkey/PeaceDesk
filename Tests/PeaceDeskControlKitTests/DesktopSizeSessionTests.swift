import AppKit
@testable import PeaceDeskControlKit
import PeaceDeskCore
@testable import PeaceDeskHostKit
@testable import PeaceDeskLink
import PeaceDeskMedia
import PeaceDeskShare
import PeaceDeskTestKit
import Synchronization
import XCTest

/// 「另建一块，大小跟着窗口变」从窗口走到那台 Mac 再回来：窗口多大，那边的屏就建多大，送回来的画面也就多大。被控端在 127.0.0.1 上，窗口从不显示。
@MainActor final class DesktopSizeSessionTests: XCTestCase {
    /// 上了屏的画面各有多大，像素。
    private final class PictureSizes: Sendable {
        private let sizes = Mutex<[CGSize]>([])
        var last: CGSize? { sizes.withLock(\.last) }
        func note(_ picture: ReceivedPicture) { sizes.withLock { $0.append(PictureRenderer.visibleArea(of: picture.frame.pixels).size) } }
    }

    private struct Rig {
        let desktop: RemoteDesktop, controller: RemoteWindowController, host: LoopbackHost, network: TestNetwork, local: StandInDevices, sizes: PictureSizes
        var machine: FakeHostMachine { host.machine }
        @MainActor var model: RemoteSessionModel { desktop.model }
        @MainActor var window: NSWindow { controller.window! }
        /// 那台 Mac 建过的每一块，按先后。
        var asked: [VirtualDisplayShape] { machine.now.virtualDisplaysAsked.map(\.shape) }
        /// 窗口现在这么大时该要的。这里的窗口都用偶数大小，画面区多大就是多大。
        @MainActor var wanted: VirtualDisplayShape {
            let area = desktop.screen.bounds.size
            return VirtualDisplayShape(width: Int(area.width), height: Int(area.height), scale: Int(window.backingScaleFactor))
        }
        /// 收到的画面和画面区一样大，一个像素对一个像素铺满。
        @MainActor var isExact: Bool {
            let picture = desktop.picture
            return sizes.last == CGSize(width: wanted.width * wanted.scale, height: wanted.height * wanted.scale) && picture.pictureRect == picture.bounds
        }
    }

    private static let impatient = RemoteSession.Patience(untilReconnecting: 400_000, untilRealtimeBlocked: 1_200_000, untilUnreachable: .milliseconds(700),
                                                          betweenAttempts: .milliseconds(100), checkInterval: .milliseconds(20))
    private var stops: [() async -> Void] = []

    override func setUp() async throws {
        Offscreen.prepare()
        let before = RemoteTips.rules
        // 关掉过的那一条不再说，这里只看换大小时说不说话。
        RemoteTips.rules = .inMemory()
        RemoteTips.rules.setTimes(RemoteTips.shortcutsKey, 1)
        addTeardownBlock { @MainActor in RemoteTips.rules = before }
    }

    override func tearDown() async throws {
        for stop in stops.reversed() { await stop() }
        stops = []
    }

    /// - Parameter size: 画面区多大。不给就是从没摆过的窗口，由应用自己挑。
    private func start(_ size: NSSize? = nil, _ prepare: @Sendable (inout FakeHostMachine.State) -> Void = { _ in }) async throws -> Rig {
        let machine = FakeHostMachine(), me = try DeviceIdentity.temporary()
        machine.arrange {
            // 换一次大小才来一张。
            ($0.drawsDisplaysAtFullSize, $0.isContentMoving) = (true, false)
            prepare(&$0)
        }
        let host = try await LoopbackHost.start(trusting: [me], machine: machine), network = try TestNetwork(to: host, as: me), local = StandInDevices(), sizes = PictureSizes()
        local.screenSettling = .milliseconds(500)
        var saved = SavedHost(peer: host.peer), devices = local.devices
        // 上次留下的是另一个大小。
        (saved.request.virtualDisplay, saved.clipboard) = (.window(900, 600), ClipboardChoice(sends: false, receives: false))
        devices.makePicture = { [make = devices.makePicture] onPresented in
            try make { picture, time in
                sizes.note(picture)
                onPresented(picture, time)
            }
        }
        let desktop = try RemoteDesktop(host: saved, path: network.path, patience: Self.impatient, devices: devices, onAction: { _ in }, onPhase: { _ in })
        var system = RemoteWindowController.System()
        (system.desktopSize.settling, system.desktopSize.isButtonDown) = (.milliseconds(20), { false })
        (system.layout.wasFullScreen, system.layout.rememberFullScreen) = ({ _ in false }, { _, _ in })
        system.layout.usableAreas = { _ in [NSRect(x: 0, y: 0, width: 1_200, height: 900)] }
        if size != nil { rememberPlace(of: NSWindow(contentRect: placeOnMainScreen(width: 900, height: 600), styleMask: .titled, backing: .buffered, defer: true), as: "PeaceDeskRemote-\(desktop.model.id)") }
        let controller = RemoteWindowController(model: desktop.model, screenView: desktop.screen, noticeLifetime: { _ in .seconds(4) }, system: system)
        stops.append {
            await desktop.close()
            controller.close()
            network.stop()
            await host.stop()
            local.remove()
        }
        if let size { controller.window?.setContentSize(size) }
        // 和应用里的次序一样：先把窗口拿出来，再去连。
        controller.showWindow(nil)
        desktop.session.start()
        return Rig(desktop: desktop, controller: controller, host: host, network: network, local: local, sizes: sizes)
    }

    /// 记着这一项的，一连上就直接是窗口现在的大小，不先照上次的建一块。
    func testTheFirstDesktopIsAlreadyTheSizeOfTheWindow() async throws {
        let rig = try await start(NSSize(width: 800, height: 560))
        await expect("一个像素对一个像素", within: 20) { rig.isExact && rig.model.isControlling }
        XCTAssertEqual(rig.asked, [rig.wanted], "只要了一次，那台 Mac 也看不到「跟着窗口」这一项")
        XCTAssertEqual(rig.model.showing, FakeHostMachine.virtualDisplayID)
        XCTAssertTrue(rig.model.request.followsWindow, "下次连上还是这样")
        await pause(200)
        XCTAssertEqual(rig.asked.count, 1, "那边报来新的屏幕，也不能又改一次")
    }

    /// 从没摆过的窗口（偏好设置丢了），平时要等那块屏的形状来了再摆。这时不等，不然那边又得照新的大小重建一次。
    func testAWindowThatWasNeverPlacedAsksOnceToo() async throws {
        let rig = try await start()
        await expect("一个像素对一个像素", within: 20) { rig.isExact }
        XCTAssertEqual(rig.window.frame.width, 960, "能用的地方的八成")
        await pause(200)
        XCTAssertEqual(rig.asked, [rig.wanted])
    }

    /// 换的时候旧画面一直顶着，什么都不说；换完以后手里的事接着做。
    func testResizingTheWindowResizesThatDesktopOnce() async throws {
        let rig = try await start(NSSize(width: 800, height: 560)) { $0.makingVirtualDisplayTakes = .milliseconds(200) }
        await expect("连上", within: 20) { rig.isExact && rig.model.isControlling }
        var wasControlling: [Bool] = []
        let watching = ModelFollower { wasControlling.append(rig.model.isControlling) }
        rig.window.setContentSize(NSSize(width: 960, height: 560))
        await expect("换成新的大小", within: 20) {
            XCTAssertTrue(rig.model.hasPicture && !rig.desktop.picture.pictureRect.isEmpty, "旧画面要顶着")
            XCTAssertNil(rig.controller.state.tips.current, "不弹提示")
            return rig.isExact
        }
        XCTAssertEqual(rig.asked.count, 2)
        XCTAssertEqual(rig.asked.last, rig.wanted)
        XCTAssertEqual(rig.machine.now.virtualDisplay?.shape, rig.wanted)
        XCTAssertEqual(wasControlling, [true], "控制没有断过")
        withExtendedLifetime(watching) {}

        // 差一点收不齐时不放大：留一圈细边，鼠标也照着这一圈算。
        rig.window.setContentSize(NSSize(width: 961, height: 561))
        let scale = rig.window.backingScaleFactor, edge = (scale / 2).rounded(.down) / scale
        await expect("还是原来的画面") { rig.desktop.picture.pictureRect == CGRect(x: edge, y: edge, width: 960, height: 560) }
        XCTAssertEqual(rig.desktop.screen.picturePosition(at: rig.desktop.picture.convert(NSPoint(x: edge + 480, y: edge + 140), to: nil)), DropPoint(x: 0.5, y: 0.25))
        await pause(200)
        XCTAssertEqual(rig.asked.count, 2, "要的还是 960×560，就不用换")
    }

    /// 换得慢的时候，标题栏里说一声，一直说到那么大的画面真的来了。
    func testASlowChangeIsSaidUntilThePictureOfTheNewSizeArrives() async throws {
        (RemoteTips.rules.untilResizeIsSaid, RemoteTips.rules.untilResizeIsGivenUp) = (.milliseconds(50), .seconds(60))
        let rig = try await start(NSSize(width: 800, height: 560))
        await expect("连上", within: 20) { rig.isExact && rig.model.isControlling }
        await expect("量到了画面多大，标题栏里没话说") { rig.model.pictureSize == rig.sizes.last && rig.window.subtitle.isEmpty }
        let before = rig.model.pictureSize
        rig.machine.arrange { $0.makingVirtualDisplayTakes = .seconds(1) }
        rig.window.setContentSize(NSSize(width: 960, height: 560))
        await expect("说一声") { rig.window.subtitle == "正在换桌面大小…" && rig.model.pictureSize == before }
        await expect("换成新的大小", within: 20) {
            if rig.model.pictureSize == before { XCTAssertEqual(rig.window.subtitle, "正在换桌面大小…", "还没换好就不说了") }
            return rig.isExact
        }
        await expect("换好了就不说") { rig.window.subtitle.isEmpty }
        XCTAssertNil(rig.controller.state.tips.current, "画面上不加东西")
    }

    /// 那边还在建上一块，窗口又变了几次：最后要停在最新的大小。
    func testChangesMadeWhileThatMacIsStillBuildingEndAtTheLatestSize() async throws {
        let rig = try await start(NSSize(width: 800, height: 560))
        await expect("连上", within: 20) { rig.isExact }
        rig.machine.arrange { $0.makingVirtualDisplayTakes = .milliseconds(800) }
        for (count, width) in [880.0, 920, 960].enumerated() {
            rig.window.setContentSize(NSSize(width: width, height: 560))
            await expect("要了 \(width)") { rig.model.request.virtualDisplay?.width == Int(width) }
            if count == 0 { await expect("开始建了") { rig.asked.count == 2 } }
        }
        await expect("停在最新的", within: 20) { rig.machine.now.virtualDisplay?.shape == rig.wanted && rig.isExact }
        XCTAssertEqual(rig.asked.map(\.width), [800, 880, 960], "中间那个不用建")
    }

    /// 那边先建新的再撤旧的。旧的一撤，系统会把主屏来回换几下，这当中不能闪一下真的屏：画面会跳，正开着那块屏的另一个窗口也会被当成重复的关掉。
    func testTheRealScreenDoesNotFlashWhileTheDesktopIsReplaced() async throws {
        let rig = try await start(NSSize(width: 800, height: 560))
        await expect("连上", within: 20) { rig.isExact }
        var shown: [UInt32?] = []
        let watching = ModelFollower { shown.append(rig.model.showing) }
        rig.machine.arrange { $0.makingVirtualDisplayTakes = .seconds(1) }
        rig.window.setContentSize(NSSize(width: 960, height: 560))
        await expect("开始建了") { rig.asked.count == 2 }
        // 新的已经上线，旧的没了，主屏暂时是真的那块。
        rig.machine.setDisplays(rig.machine.now.displays.filter { !$0.isVirtual } + [FakeHostMachine.display(899, name: "虚拟屏", width: 1_920, height: 1_040, isVirtual: true)])
        await expect("认准新的那块") { rig.model.showing == 899 }
        await expect("换好了", within: 20) { rig.isExact && rig.model.showing == FakeHostMachine.virtualDisplayID }
        XCTAssertFalse(shown.contains(1), "\(shown)")
        withExtendedLifetime(watching) {}
    }

    /// 断线，原来那条连接也作废了，接上的一定是新的会话。
    private func lose(_ rig: Rig) async {
        rig.network.isDown = true
        await expect("断了", within: 20) { if case .reconnecting = rig.model.phase { true } else { false } }
        rig.network.cutControlChannels()
    }

    /// 断着的时候改了大小。接上的是新的会话，它不记得上一次建的是哪块，换的当中一样不能闪一下真的屏。
    func testTheRealScreenDoesNotFlashAfterAnOutageEither() async throws {
        let rig = try await start(NSSize(width: 800, height: 560))
        await expect("连上", within: 20) { rig.isExact }
        var shown: [UInt32?] = []
        let watching = ModelFollower { shown.append(rig.model.showing) }
        await lose(rig)
        rig.window.setContentSize(NSSize(width: 960, height: 560))
        await expect("停稳了") { rig.model.request.virtualDisplay?.width == 960 }
        rig.machine.arrange { $0.makingVirtualDisplayTakes = .seconds(1) }
        rig.network.isDown = false
        await expect("开始建了", within: 20) { rig.asked.last?.width == 960 }
        rig.machine.setDisplays(rig.machine.now.displays.filter { !$0.isVirtual } + [FakeHostMachine.display(899, name: "虚拟屏", width: 1_920, height: 1_040, isVirtual: true)])
        await expect("认准新的那块") { rig.model.showing == 899 }
        await expect("换好了", within: 20) { rig.isExact && rig.model.showing == FakeHostMachine.virtualDisplayID }
        XCTAssertFalse(shown.contains(1), "\(shown)")
        withExtendedLifetime(watching) {}
    }

    /// 断开久了，那边的虚拟屏已经撤了，连回来重新建。正开着真的屏的另一个窗口要还在：关掉了不会自己回来。
    func testAnotherWindowOnTheRealScreenSurvivesALongOutage() async throws {
        let rig = try await start(NSSize(width: 800, height: 560))
        await expect("连上", within: 20) { rig.isExact }
        var opened: ExtraWindowController?
        rig.desktop.extraScreens.show = { opened = $0 as? ExtraWindowController }
        rig.model.perform(.openScreen(1))
        let extra = try XCTUnwrap(opened)
        await expect("真的屏在另一个窗口里", within: 20) { extra.screen.picture == .live }
        var open: [Set<UInt32>] = []
        let watching = ModelFollower { open.append(rig.model.openScreens) }
        await lose(rig)
        await expect("那边也不等了", within: 20) { rig.host.status.controller == nil && rig.machine.now.isVirtualDisplayRemovalPlanned }
        rig.machine.arrange { ($0.virtualDisplay, $0.makingVirtualDisplayTakes) = (nil, .milliseconds(300)) }
        rig.machine.setDisplays(rig.machine.now.displays.filter { !$0.isVirtual })
        rig.network.isDown = false
        await expect("重新建好了", within: 20) { rig.model.phase == .connected && rig.model.showing == FakeHostMachine.virtualDisplayID && rig.machine.now.virtualDisplay != nil }
        await expect("另一个窗口也接上了", within: 20) { extra.screen.picture == .live }
        XCTAssertEqual(Set(open), [[1]], "一直开着")
        withExtendedLifetime(watching) {}
    }

    /// 旧版的被控端在建好以前会先给看真的屏，那个窗口也不能关。
    func testAnotherWindowIsKeptWhileAnOlderHostShowsTheRealScreenFirst() async throws {
        let rig = try await start(NSSize(width: 800, height: 560))
        await expect("连上", within: 20) { rig.isExact }
        rig.desktop.extraScreens.show = { _ in }
        rig.model.perform(.openScreen(1))
        XCTAssertEqual(rig.model.openScreens, [1])
        rig.model.showing = 1
        await pause(50)
        XCTAssertEqual(rig.model.openScreens, [1])
        // 真的换过去看它了：没有虚拟屏可等。
        rig.model.problems = [.virtualDisplayFailed]
        rig.model.showing = nil
        rig.model.showing = 1
        await expect("不用两个窗口看同一块") { rig.model.openScreens == [] }
    }

    /// 没接显示器的 Mac：换不成的，原来那块接着用。丢开它，那边会再建一块谁也没要的，窗口全挪一遍。
    func testAMacWithoutADisplayKeepsItsDesktopWhenANewSizeFails() async throws {
        let rig = try await start(NSSize(width: 800, height: 560)) { ($0.displays, $0.refusesVirtualDisplay) = ([], { $0.shape.width == 880 }) }
        await expect("连上", within: 20) { rig.isExact }
        rig.window.setContentSize(NSSize(width: 880, height: 560))
        await expect("说没换成", within: 20) { rig.controller.state.tips.current?.title == "没能换成和窗口一样大" }
        await pause(500)
        XCTAssertEqual(rig.asked.map(\.width), [800, 880])
        XCTAssertEqual(rig.machine.now.virtualDisplay?.shape.width, 800)
        XCTAssertEqual(rig.model.showing, FakeHostMachine.virtualDisplayID)
    }

    /// 没建成就说一声。窗口再变个大小，还会再试。
    func testASizeThatMacCannotBuildIsSaidAndTheNextOneIsTried() async throws {
        let rig = try await start(NSSize(width: 800, height: 560)) { $0.refusesVirtualDisplay = { $0.shape.width == 880 } }
        await expect("连上", within: 20) { rig.isExact }
        rig.window.setContentSize(NSSize(width: 880, height: 560))
        await expect("说没换成", within: 20) { rig.controller.state.tips.current?.title == "没能换成和窗口一样大" }
        XCTAssertTrue(rig.model.hasPicture)
        XCTAssertEqual(rig.asked.count, 2)
        rig.window.setContentSize(NSSize(width: 960, height: 560))
        await expect("这次成了", within: 20) { rig.isExact && rig.model.problems.isEmpty && rig.controller.state.tips.current == nil }
        XCTAssertEqual(rig.asked.count, 3)
        rig.model.request.virtualDisplay = nil
        await expect("关掉就看它自己的屏幕", within: 20) { rig.machine.now.virtualDisplay == nil && rig.model.showing == 1 && rig.sizes.last == CGSize(width: 640, height: 400) }
        rig.window.setContentSize(NSSize(width: 800, height: 560))
        await pause(200)
        XCTAssertEqual(rig.asked.count, 3)
    }

    /// 窗口挪到刷新更快的屏上又变了大小：帧率和大小一起换。分两次的话，那边一前一后要重建两遍。
    func testTheFrameRateOfAnotherScreenIsAskedForTogetherWithTheSize() async throws {
        let rig = try await start(NSSize(width: 800, height: 560))
        await expect("连上", within: 20) { rig.isExact }
        rig.local.localScreen.maximumFramesPerSecond = 120
        NotificationCenter.default.post(name: NSWindow.didChangeScreenNotification, object: rig.window)
        rig.window.setContentSize(NSSize(width: 960, height: 560))
        await expect("换好了", within: 20) { rig.machine.now.virtualDisplay == VirtualDisplayWish(shape: rig.wanted, framesPerSecond: 120, wantsHDR: false) && rig.isExact }
        await pause(700)
        XCTAssertEqual(rig.machine.now.virtualDisplaysAsked.map(\.framesPerSecond), [60, 120])
    }

    /// 断线再接回来，那边的屏还是这么大，不用重建。断着的时候改了大小，接上以后换一次。
    func testComingBackAfterAnOutageKeepsTheDesktop() async throws {
        let rig = try await start(NSSize(width: 800, height: 560))
        await expect("连上", within: 20) { rig.isExact }
        func outage(_ change: @MainActor () async -> Void) async {
            rig.network.isDown = true
            await expect("断了", within: 20) { if case .reconnecting = rig.model.phase { true } else { false } }
            await change()
            rig.network.isDown = false
            await expect("接回来了", within: 20) { rig.model.phase == .connected && rig.model.isControlling }
        }
        await outage {}
        await pause(200)
        XCTAssertTrue(rig.isExact)
        // 接上的是新的会话时会照样再要一次。大小没变，那边认得出是同一块，不重建。
        XCTAssertEqual(Set(rig.asked.map(\.width)), [800])
        await outage {
            rig.window.setContentSize(NSSize(width: 960, height: 560))
            await expect("停稳了") { rig.model.request.virtualDisplay?.width == 960 }
        }
        await expect("换成断着时改的大小", within: 20) { rig.isExact }
        XCTAssertEqual(Set(rig.asked.map(\.width)), [800, 960])
    }
}

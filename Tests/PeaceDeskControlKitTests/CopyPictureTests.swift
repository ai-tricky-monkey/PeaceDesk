import AppKit
import PeaceDeskCore
import PeaceDeskLink
import PeaceDeskTestKit
import ImageIO
import XCTest
@testable import PeaceDeskControlKit
@testable import PeaceDeskShare

/// ⌃⌥⌘C 把那台 Mac 此刻的画面拷进这台 Mac 的剪贴板。被控端在 127.0.0.1 上，剪贴板是自己起名的一块，窗口从不显示。
@MainActor final class CopyPictureTests: XCTestCase {
    @MainActor private struct Rig {
        let desktop: RemoteDesktop, main: RemoteWindowController, host: LoopbackHost, network: TestNetwork, local: StandInDevices
        var model: RemoteSessionModel { desktop.model }
        var isReconnecting: Bool { if case .reconnecting = model.phase { true } else { false } }

        func onClipboard<T: Sendable>(_ read: @Sendable (NSPasteboard) -> T) -> T {
            ClipboardSync.queue(for: local.clipboard.name).sync { NSPasteboard.withExclusiveUse(of: local.clipboard.name, read) }
        }

        /// 剪贴板上的图片有多大，没有图片是 nil。
        var copied: CGSize? {
            let image = onClipboard { $0.data(forType: .png) }.flatMap { CGImageSourceCreateWithData($0 as CFData, nil) }.flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
            return image.map { CGSize(width: $0.width, height: $0.height) }
        }

        /// 按下 ⌃⌥⌘C，说没有画面可拷，剪贴板也没动过。
        func expectNothingToCopy(_ why: String, line: UInt = #line) {
            let before = NSPasteboard.changeCount(of: local.clipboard.name)
            model.notice = nil
            main.perform(.copyPicture)
            XCTAssertEqual(model.notice, "现在没有画面可拷", why, line: line)
            XCTAssertEqual(NSPasteboard.changeCount(of: local.clipboard.name), before, why, line: line)
        }

        func canChooseInMenu() -> Bool {
            let item = NSMenuItem()
            item.representedObject = PeaceDeskShortcut.copyPicture
            return main.validateMenuItem(item)
        }
    }

    private static let impatient = RemoteSession.Patience(untilReconnecting: 400_000, untilRealtimeBlocked: 3_000_000, untilUnreachable: .milliseconds(700),
                                                          betweenAttempts: .milliseconds(100), checkInterval: .milliseconds(20))
    private var stops: [() async -> Void] = []

    override func setUp() async throws { Offscreen.prepare() }

    override func tearDown() async throws {
        for stop in stops.reversed() { await stop() }
        stops = []
    }

    private func start(displays: Int = 1, _ prepare: (StandInDevices) -> Void = { _ in }) async throws -> Rig {
        let me = try DeviceIdentity.temporary(), machine = FakeHostMachine(), local = StandInDevices()
        machine.setDisplays((1...UInt32(displays)).map { FakeHostMachine.display($0, name: "屏幕 \($0)", isMain: $0 == 1) })
        prepare(local)
        let host = try await LoopbackHost.start(trusting: [me], machine: machine), network = try TestNetwork(to: host, as: me)
        let desktop = try RemoteDesktop(host: SavedHost(peer: host.peer), path: network.path, patience: Self.impatient, devices: local.devices, onAction: { _ in }, onPhase: { _ in })
        let main = RemoteWindowController(model: desktop.model, screenView: desktop.screen)
        stops.append {
            await desktop.close()
            main.close()
            network.stop()
            await host.stop()
            local.remove()
        }
        desktop.session.start()
        let rig = Rig(desktop: desktop, main: main, host: host, network: network, local: local)
        await expect("连上") { rig.model.phase == .connected }
        return rig
    }

    func testThePictureGoesOntoTheClipboard() async throws {
        let rig = try await start()
        await expect("有画面") { rig.model.hasPicture }
        XCTAssertTrue(rig.canChooseInMenu())
        rig.main.perform(.copyPicture)
        await expect("说一句") { rig.model.notice == "画面拷好了，可以粘贴" }
        XCTAssertEqual(rig.copied, CGSize(width: 640, height: 400), "窗口再小，拷的也是原来的大小，没有黑边")
        XCTAssertTrue(rig.onClipboard { $0.types?.contains(.writtenByPeaceDesk) == true }, "不能又送回那台")
    }

    /// 停住的旧画面不是那台现在的样子，拷了会让人以为是现在的。
    func testOnlyThePresentPictureIsCopied() async throws {
        let rig = try await start { $0.display.isHeld = true }
        rig.expectNothingToCopy("还没有画面")
        XCTAssertFalse(rig.canChooseInMenu())
        rig.local.display.isHeld = false
        await expect("有画面") { rig.model.hasPicture }

        for (why, change, restore) in [
            ("黑着屏", { $0.isScreenOff = true }, { $0.isScreenOff = false }),
            ("正在恢复", { $0.problems = [.pictureRecovering] }, { $0.problems = [] }),
            ("录不了屏，盖着卡片", { $0.problems = [.screenRecordingDenied] }, { $0.problems = [] }),
        ] as [(String, (RemoteSessionModel) -> Void, (RemoteSessionModel) -> Void)] {
            change(rig.model)
            rig.expectNothingToCopy(why)
            XCTAssertFalse(rig.canChooseInMenu(), why)
            restore(rig.model)
            XCTAssertTrue(rig.canChooseInMenu(), why)
        }

        let connectedAt = try XCTUnwrap(rig.desktop.session.connectedAt)
        rig.network.isDown = true
        await expect("断线") { rig.isReconnecting }
        rig.expectNothingToCopy("断线了")
        // 换了一条新的连接连回来，画面还没跟上：眼前的还是断开前的。
        rig.network.cutControlChannels()
        rig.local.display.isHeld = true
        rig.network.isDown = false
        // 实时那条会先自己恢复一下，那时也算连着，要等到真的换成新的。
        await expect("连回来") { rig.model.phase == .connected && (rig.desktop.session.connectedAt ?? 0) > connectedAt }
        XCTAssertTrue(rig.model.hasPicture)
        rig.expectNothingToCopy("新的一张还没来")
    }

    /// 网络断一两秒又自己恢复，还是原来那条连接。那边没动静就不会再送一张，眼前的就是它现在的样子。
    func testAStillPictureCanBeCopiedOnceTheLinkHealsItself() async throws {
        let rig = try await start()
        await expect("有画面") { rig.model.hasPicture }
        rig.host.machine.arrange { $0.isContentMoving = false }
        let connectedAt = rig.desktop.session.connectedAt
        // 新的连接都拨不通，只能靠原来那条。
        rig.network.holdsDials = true
        rig.network.isDown = true
        await expect("断线") { rig.isReconnecting }
        rig.network.isDown = false
        await expect("自己恢复了") { rig.model.phase == .connected }
        XCTAssertEqual(rig.desktop.session.connectedAt, connectedAt)
        await pause(100)
        XCTAssertTrue(rig.canChooseInMenu())
        rig.main.perform(.copyPicture)
        await expect("说一句") { rig.model.notice != nil }
        XCTAssertEqual(rig.model.notice, "画面拷好了，可以粘贴")
        rig.network.holdsDials = false
    }

    private func openSecondScreen(_ rig: Rig) async throws -> ExtraWindowController {
        var opened: ExtraWindowController?
        rig.desktop.extraScreens.show = { opened = $0 as? ExtraWindowController }
        rig.model.perform(.openScreen(2))
        let extra = try XCTUnwrap(opened)
        await expect("第二块屏有画面") { extra.screen.picture == .live }
        return extra
    }

    private func canCopy(_ extra: ExtraWindowController) -> Bool {
        let item = NSMenuItem()
        item.representedObject = PeaceDeskShortcut.copyPicture
        return extra.validateMenuItem(item)
    }

    /// 主窗口盖着，一张都不画。人在另一个窗口里把那台点亮、接着用，那里的画面是活的，就不能还当它黑着。
    func testANewPictureInAnotherWindowMeansTheScreenIsBackOn() async throws {
        let rig = try await start(displays: 2)
        await expect("开始控制") { rig.model.hasPicture && rig.model.isControlling }
        let extra = try await openSecondScreen(rig)
        rig.local.display.isHeld = true
        rig.model.carryOut(.sleepDisplay)
        await expect("关了") { rig.model.isScreenOff }
        XCTAssertFalse(canCopy(extra))
        rig.desktop.screen.onInput(.key(code: 0, isDown: true, isRepeat: false, flags: []))
        await expect("亮了，新画面也来了") { !rig.model.isScreenOff }
        XCTAssertTrue(canCopy(extra))
    }

    /// 那块屏正在恢复的一两秒，窗口不变样，画面其实停在旧的一张上。
    func testAnotherWindowDoesNotCopyWhileItsPictureRecovers() async throws {
        let rig = try await start(displays: 2)
        await expect("有画面") { rig.model.hasPicture }
        let extra = try await openSecondScreen(rig)
        XCTAssertTrue(canCopy(extra))
        rig.host.machine.report(.recovering, on: 2)
        await expect("正在恢复") { !canCopy(extra) }
        XCTAssertEqual(extra.screen.picture, .live, "窗口不变样")
        rig.host.machine.report(.running, on: 2)
        await expect("恢复了") { canCopy(extra) }
    }

    /// 开着好几个窗口时，拷的是最前面那个里的那块屏，也在那个窗口里说。
    func testAnotherWindowCopiesItsOwnScreen() async throws {
        let rig = try await start(displays: 2)
        await expect("有画面") { rig.model.hasPicture }
        var opened: ExtraWindowController?
        rig.desktop.extraScreens.show = { opened = $0 as? ExtraWindowController }
        rig.model.perform(.openScreen(2))
        let extra = try XCTUnwrap(opened), screen = Offscreen(extra.window!), item = NSMenuItem()
        item.representedObject = PeaceDeskShortcut.copyPicture
        // 拷好了是主线程上的一个任务来说的，要让它轮得到，所以不能用 `screen.wait` 一直占着。
        func expectTip(_ text: String) async {
            await expect("说「\(text)」") {
                screen.settle()
                return screen.says(text)
            }
        }
        XCTAssertFalse(extra.validateMenuItem(item))
        extra.perform(.copyPicture)
        await expectTip("现在没有画面可拷")
        await expect("第二块屏有画面") { extra.screen.picture == .live }
        XCTAssertTrue(extra.validateMenuItem(item))
        extra.perform(.copyPicture)
        await expectTip("画面拷好了，可以粘贴")
        XCTAssertEqual(rig.copied, CGSize(width: 640, height: 400))
        XCTAssertNil(rig.model.notice, "人没在看主窗口")
        let stage = try XCTUnwrap(extra.window?.contentView)
        XCTAssertTrue(stage.hitTest(NSPoint(x: stage.bounds.midX, y: stage.bounds.maxY - 50)) === extra.screen.screen, "点在提示上也归画面")
        addTeardownBlock { @MainActor [rules = RemoteTips.rules] in RemoteTips.rules = rules }
        RemoteTips.rules.reading = { _ in .zero }
        extra.perform(.copyPicture)
        await expect("说完整个拿掉") {
            screen.settle()
            return !screen.says("画面拷好了") && stage.subviews.count == 2
        }

        rig.model.isScreenOff = true
        XCTAssertFalse(extra.validateMenuItem(item), "那台黑着屏")
    }
}

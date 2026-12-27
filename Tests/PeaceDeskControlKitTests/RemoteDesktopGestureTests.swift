import AppKit
@testable import PeaceDeskControlKit
import PeaceDeskCore
@testable import PeaceDeskHostKit
import PeaceDeskLink
import PeaceDeskTestKit
import XCTest

/// 手指在画面上捏合、旋转、轻点，一直到那台 Mac 的替身。被控端在 127.0.0.1 上，窗口从不显示。
@MainActor final class RemoteDesktopGestureTests: XCTestCase {
    @MainActor private final class Rig {
        let desktop: RemoteDesktop, host: LoopbackHost, network: TestNetwork
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.titled], backing: .buffered, defer: true)
        private(set) var extra: ExtraWindowController?

        init(host: LoopbackHost, me: DeviceIdentity, local: StandInDevices) throws {
            self.host = host
            network = try TestNetwork(to: host, as: me)
            let patience = RemoteSession.Patience(untilReconnecting: 400_000, untilRealtimeBlocked: 1_200_000, untilUnreachable: .milliseconds(700),
                                                  betweenAttempts: .milliseconds(100), checkInterval: .milliseconds(20))
            desktop = try RemoteDesktop(host: SavedHost(peer: host.peer), path: network.path, patience: patience, devices: local.devices, onAction: { _ in }, onPhase: { _ in })
            window.isReleasedWhenClosed = false
            window.contentView = desktop.screen
            desktop.extraScreens.show = { [weak self] in self?.extra = $0 as? ExtraWindowController }
        }

        var model: RemoteSessionModel { desktop.model }
        /// 那台 Mac 上做出来的手势，和各在哪块屏上。
        var gestures: [TrackpadGesture] { host.machine.now.events.compactMap(\.gesture) }
        var displays: [UInt32] { host.machine.now.events.compactMap { if case .gesture(_, let at, _) = $0 { at.display } else { nil } } }

        /// 在主窗口的画面中间做这几步。画面是 (0, 50, 800, 500)。
        func perform(_ steps: TrackpadGesture...) throws { for step in steps { try desktop.screen.perform(step, at: NSPoint(x: 400, y: 300)) } }
    }

    private var stops: [() async -> Void] = []

    override func setUp() async throws { Offscreen.prepare() }

    override func tearDown() async throws {
        for stop in stops.reversed() { await stop() }
        stops = []
    }

    /// 有两块屏的被控机，主窗口在看第一块，已经在控制。
    private func start() async throws -> Rig {
        let me = try DeviceIdentity.temporary(), machine = FakeHostMachine(), local = StandInDevices()
        machine.setDisplays([FakeHostMachine.display(1, name: "屏幕 1", isMain: true), FakeHostMachine.display(2, name: "屏幕 2")])
        let host = try await LoopbackHost.start(trusting: [me], machine: machine), rig = try Rig(host: host, me: me, local: local)
        stops.append {
            await rig.desktop.close()
            rig.window.close()
            rig.network.stop()
            await host.stop()
            local.remove()
        }
        rig.desktop.session.start()
        await expect("连上，开始控制") { rig.model.isControlling && rig.model.displays.count == 2 && rig.desktop.picture.pictureRect == CGRect(x: 0, y: 50, width: 800, height: 500) }
        return rig
    }

    func testEveryStepReachesTheOtherMac() async throws {
        let rig = try await start()
        let steps: [TrackpadGesture] = [.pinch(.began), .pinch(.changed, 0.25), .pinch(.changed, -0.5), .pinch(.ended), .turn(.began), .turn(.changed, -12.5), .turn(.cancelled), .smartMagnify]
        for step in steps { try rig.desktop.screen.perform(step, at: NSPoint(x: 200, y: 425), flags: .maskShift) }
        await expect("一步不少，次序不乱") { rig.gestures == steps }
        for case .gesture(_, let at, let flags) in rig.host.machine.now.events {
            XCTAssertEqual([at.x, at.y], [0.25, 0.25])
            XCTAssertEqual(flags, .shift)
        }
    }

    func testAnotherWindowSaysWhichScreenItIs() async throws {
        let rig = try await start()
        rig.model.perform(.openScreen(2))
        let extra = try XCTUnwrap(rig.extra), view = extra.screen.screen
        await expect("有画面") { extra.screen.picture == .live }
        view.isControlling = true
        let middle = view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
        for step in [.pinch(.began), .pinch(.ended)] as [TrackpadGesture] { try view.perform(step, at: NSPoint(x: middle.x.rounded(), y: middle.y.rounded())) }
        await expect("到了") { rig.gestures == [.pinch(.began), .pinch(.ended)] }
        XCTAssertEqual(rig.displays, [2, 2])
    }

    /// 新版认不出这种输入，同一个包里的按键也会跟着收不到。
    func testAnOlderMacIsSentNothingNew() async throws {
        let rig = try await start(), press = InputEvent.key(code: 0, isDown: true, isRepeat: false, flags: [])
        rig.model.abilities.remove(.trackpadGestures)
        try rig.perform(.pinch(.began), .pinch(.changed, 0.5), .pinch(.ended), .smartMagnify)
        rig.desktop.screen.onInput(press)
        await expect("按键照常") { rig.host.machine.now.events.contains(press) }
        XCTAssertEqual(rig.gestures, [])
        XCTAssertEqual(rig.host.machine.now.moves, [], "鼠标也没有动过")
    }

    func testTheMiniWindowOnlyWatches() async throws {
        let rig = try await start(), press = InputEvent.key(code: 0, isDown: true, isRepeat: false, flags: [])
        rig.model.isMini = true
        await expect("停下") { !rig.model.isControlling }
        try rig.perform(.pinch(.began), .pinch(.changed, 0.5), .pinch(.ended), .smartMagnify)
        rig.desktop.screen.onInput(press)
        await expect("后面的到了") { rig.host.machine.now.events.contains(press) }
        XCTAssertEqual(rig.gestures, [])
    }

    /// 手指还捏着就出了事，那台 Mac 上的应用要等到一个取消，不然它会一直等着。
    func testAPinchCutShortIsCancelled() async throws {
        let ways: [(String, @MainActor (Rig) async -> Void)] = [
            ("断线", { $0.network.isDown = true }),
            ("放开控制", { $0.model.perform(.stopControlling) }),
            ("切到别的应用", { _ in NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: nil) }),
            ("换屏", { $0.model.request.display = 2 }),
            ("进小窗", { $0.model.isMini = true }),
            ("断开", { await $0.desktop.session.disconnect() }),
        ]
        for (name, happen) in ways {
            let rig = try await start()
            try rig.perform(.pinch(.began), .pinch(.changed, 0.5))
            await expect("捏着") { rig.gestures.count == 2 }
            await happen(rig)
            await expect(name) { rig.gestures == [.pinch(.began), .pinch(.changed, 0.5), .pinch(.cancelled)] }
        }
    }

    /// 换了屏、断过一下，手指都没离开：回来以后算新的一次，不是接着动一个已经取消的。
    func testFingersThatNeverLeftBeginAgain() async throws {
        let rig = try await start()
        try rig.perform(.pinch(.began), .pinch(.changed, 0.5))
        await expect("捏着") { rig.gestures.count == 2 }
        rig.model.request.display = 2
        await expect("换屏") { rig.model.showing == 2 && rig.gestures.last == .pinch(.cancelled) }
        try rig.perform(.pinch(.changed, 0.25))
        await expect("在新的那块上重新开始") { rig.gestures.suffix(2) == [.pinch(.began), .pinch(.changed, 0.25)] }

        rig.network.isDown = true
        await expect("断线") { rig.gestures.last == .pinch(.cancelled) && !rig.model.isControlling }
        // 只让原来的线路恢复：新的会话要是正好也在顶上来，那一下送过去的会丢。
        rig.network.restoreRealtime()
        await expect("接着控制") { rig.model.phase == .connected && rig.model.isControlling }
        let before = rig.gestures.count
        try rig.perform(.pinch(.changed, 0.125), .pinch(.ended))
        await expect("又重新开始") { rig.gestures.dropFirst(before) == [.pinch(.began), .pinch(.changed, 0.125), .pinch(.ended)] }
    }
}

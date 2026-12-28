#if DEBUG
import AppKit
import Carbon.HIToolbox
import CryptoKit
@testable import PeaceDeskControlKit
import PeaceDeskCore
import PeaceDeskShare
import LocalAuthentication

/// 从头到尾走一遍「演示」菜单里的每一样，和要两头配合的几样功能，看反应对不对。走完一次一分多钟，不用人点，也不用看着。
@MainActor struct DemoCheck {
    let runtime: ControllerRuntime, session: RemoteSessionModel, host: DemoHostProcess, front: DemoFrontWindow
    /// 演示自己的临时文件夹。
    let folder: URL

    private final class Tally { var failures = 0 }
    private let tally = Tally()

    nonisolated static var isWanted: Bool { ProcessInfo.processInfo.environment["PEACEDESK_DEMO_CHECK"] != nil }

    /// 指纹和安全芯片的替身：钥匙是软件的，什么框都不弹。
    static let owner = SavedPasswords.System(makeKey: {
        let key = P256.KeyAgreement.PrivateKey()
        return (key.rawRepresentation, key.publicKey)
    }, agree: { key, temporaryKey, _ in
        try P256.KeyAgreement.PrivateKey(rawRepresentation: key).sharedSecretFromKeyAgreement(with: temporaryKey)
    }, confirmOwner: { _ in OwnerConfirmation(context: LAContext()) })

    /// 返回有几样不对。
    func run() async -> Int {
        await expect(String(localized: "连上了"), within: 15) { session.phase == .connected && session.statistics.host.encodedFrames > 0 }
        await expect(String(localized: "没人动，三秒里一张都没重画"), within: 12) { .now - host.changedAt > .seconds(3) }
        host.send(.plugDisplay)
        await expect(String(localized: "多出第二块屏"), within: 5) { session.displays.count == 2 }
        await checkTwoScreens()
        await checkAddedScreen()
        session.request.display = DemoDesktop.externalDisplay
        await expect(String(localized: "改看第二块屏"), within: 5) { session.showing == DemoDesktop.externalDisplay && session.statistics.host.width == 1_920 }
        host.send(.unplugDisplay)
        await expect(String(localized: "拔掉以后回到主屏"), within: 8) { session.displays.count == 1 && session.showing == 1 && session.statistics.host.width == 2_560 }
        host.send(.stopSharing)
        await expect(String(localized: "有人停止了共享"), within: 5) { session.problems.contains(.captureFailed) }
        session.perform(.rebuildPicture)
        await expect(String(localized: "再要一次画面就回来"), within: 5) { session.problems.isEmpty }
        host.send(.denyRecording)
        await expect(String(localized: "没有录屏授权"), within: 5) { session.problems.contains(.screenRecordingDenied) }
        host.send(.allowRecording)
        await expect(String(localized: "又给了授权"), within: 8) { session.problems.isEmpty }

        session.files.perform(.open(path: nil))
        await expect(String(localized: "看得到那边的文件"), within: 5) { session.files.items.count == 3 }
        let home = session.files.path, downloads = folder.appending(path: String(localized: "下载"))
        session.files.perform(.fetch([home + "/\(String(localized: "文稿"))/\(String(localized: "大文件（60 MB）.bin"))"]))
        await expect(String(localized: "取回 60 MB"), within: 30) { session.files.transfers.contains { $0.direction == .fromHost && $0.state == .finished } }
        session.files.perform(.send([downloads.appending(path: String(localized: "大文件（60 MB）.bin"))]))
        await expect(String(localized: "再发过去"), within: 30) { session.files.transfers.contains { $0.direction == .toHost && $0.state == .finished } }
        await checkDropping()
        await checkScreenCover()
        await checkUnlocking()
        await checkPorts()

        host.goAway(for: .seconds(6))
        await expect(String(localized: "断网以后在重连"), within: 4) { if case .reconnecting = session.phase { true } else { false } }
        await expect(String(localized: "网回来就接上"), within: 15) { session.phase == .connected }
        session.perform(.lockScreen)
        await expect(String(localized: "锁了屏"), within: 5) { session.screen == .locked }
        session.perform(.power(.sleepDisplay))
        await expect(String(localized: "熄了屏"), within: 5) { session.isScreenOff }
        session.perform(.power(.restart))
        await expect(String(localized: "重启，断开了"), within: 15) { session.phase != .connected }
        await expect(String(localized: "开机以后自己连回来，停在锁屏"), within: 60) { session.phase == .connected && session.screen == .locked }
        host.send(.disconnect)
        await expect(String(localized: "有人在那边点了断开"), within: 5) { session.phase == .ended(.byHost(.stoppedAtHost)) }
        runtime.model.perform(.connect(session.id))
        await expect(String(localized: "人点一下又连上"), within: 15) { session.phase == .connected }
        return tally.failures
    }

    // MARK: 几块屏

    private func checkTwoScreens() async {
        let second = DemoDesktop.externalDisplay
        session.perform(.openScreen(second))
        await expect(String(localized: "第二块屏开在自己的窗口里"), within: 8) { extra(second)?.screen.picture == .live && host.state.captures == 2 }
        press(\.countButton, on: 1)
        await expect(String(localized: "点主窗口，只有主屏有反应"), within: 3) { host.state.clicks == [1: 1, second: 0] }
        press(\.countButton, on: second)
        await expect(String(localized: "点第二个窗口，只有第二块屏有反应"), within: 3) { host.state.clicks == [1: 1, second: 1] }
        for id in [1, second] { press(\.animationButton, on: id) }
        let drawn = host.state.pictures
        await expect(String(localized: "两块屏的球一起跑，各画了 60 张"), within: 8) { [1, second].allSatisfy { host.state.pictures[$0, default: 0] >= drawn[$0, default: 0] + 60 } }
        host.send(.stopSharing)
        await expect(String(localized: "停止共享，两块屏都停了"), within: 6) { session.problems.contains(.captureFailed) && extra(second)?.screen.picture == .stale && .now - host.changedAt > .seconds(2) }
        session.perform(.rebuildPicture)
        await expect(String(localized: "再要一次，主窗口又动起来"), within: 5) { session.problems.isEmpty && .now - host.changedAt < .seconds(1) }
        for id in [1, second] { press(\.animationButton, on: id) }
        extra(second)?.close()
        await expect(String(localized: "关掉第二个窗口，就不再采那块屏"), within: 5) { host.state.captures == 1 && session.openScreens.isEmpty }
    }

    private func checkAddedScreen() async {
        session.perform(.addScreen(LocalScreen(.main).shape))
        await expect(String(localized: "另建一块，在新窗口打开，也有画面"), within: 10) { session.displays.count == 3 && added.flatMap(extra)?.screen.picture == .live }
        guard let added else { return }
        press(\.countButton, on: added)
        await expect(String(localized: "加的那块点得动"), within: 3) { host.state.clicks[added] == 1 }
        extra(added)?.close()
        await expect(String(localized: "关掉它的窗口，那块屏就没了"), within: 8) { session.displays.count == 2 && host.state.captures == 1 }
    }

    private var added: UInt32? { session.addedScreens.first?.display }

    // MARK: 文件、遮屏、密码

    private func checkDropping() async {
        let file = folder.appending(path: "\(String(localized: "下载"))/\(String(localized: "拖过去的.txt"))"), trip = place(of: { $0.icon(1) }, on: 1)
        try? Data(String(localized: "从这台 Mac 拖过去的。\n").utf8).write(to: file)
        session.files.perform(.aim(at: DropPoint(x: trip.x, y: trip.y)))
        await expect(String(localized: "拖到「旅行」上，说得出会放进它里面"), within: 5) { if case .folder(let folder) = session.files.dropDestination { folder.path.hasSuffix("/\(String(localized: "桌面"))/\(String(localized: "旅行"))") } else { false } }
        session.files.perform(.drop([file], at: DropPoint(x: trip.x, y: trip.y)))
        session.files.perform(.aim(at: nil))
        await expect(String(localized: "松手，落进了「旅行」"), within: 10) {
            session.files.transfers.first?.state == .finished && FileManager.default.fileExists(atPath: folder.appending(path: "\(String(localized: "演示 Mac"))/\(String(localized: "桌面"))/\(String(localized: "旅行"))/\(String(localized: "拖过去的.txt"))").path)
        }
    }

    private func checkScreenCover() async {
        front.showWindow(nil)
        var seen: DemoFront { front.picture.front }
        await expect(String(localized: "看得到那台 Mac 的屏幕"), within: 5) { seen.picture != nil }
        session.coverScreen(true)
        await expect(String(localized: "遮住以后，站在它前面只看得到黑屏"), within: 8) { session.screenCover.isOn && seen.isCovered && seen.picture == nil }
        press(\.countButton, on: 1)
        await expect(String(localized: "遮着的时候这边照常用"), within: 3) { host.state.clicks[1] == 2 }
        // 有一头的心跳走不通，十秒一到就会自己锁屏撤掉。
        try? await Task.sleep(for: .seconds(11))
        await expect(String(localized: "过了十秒还遮着"), within: 0) { session.screenCover.isOn && seen.isCovered && session.screen == .unlocked }
        session.coverScreen(false)
        await expect(String(localized: "揭开又看得到"), within: 8) { !session.screenCover.isOn && !seen.isCovered && seen.picture != nil }
        session.coverScreen(true)
        await expect(String(localized: "再遮一次"), within: 8) { session.screenCover.isOn && seen.isCovered }
        if let click = NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) {
            for _ in 0..<3 { front.picture.mouseDown(with: click) }
        }
        await expect(String(localized: "站在它前面的人快点三下，屏锁上了才揭开"), within: 8) { !session.screenCover.isOn && !seen.isCovered && session.screen == .locked }
        // 不然以后每次连上都会自动遮。
        session.coverScreen(false)
        front.close()
    }

    private func checkUnlocking() async {
        // 锁着满一秒的，才算是人自己输的密码。
        try? await Task.sleep(for: .milliseconds(1_200))
        // 自检的窗口都在后面，键盘不在它手上，只好这样说。
        session.isControlling = true
        for code in [kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_Return] {
            for isDown in [true, false] { view(of: 1)?.onInput(.key(code: UInt16(code), isDown: isDown, isRepeat: false, flags: [])) }
        }
        await expect(String(localized: "自己输密码解开，问要不要记住"), within: 5) { session.screen == .unlocked && session.unlock.question == .remember }
        session.isControlling = false
        session.unlock.perform(.startRemembering)
        HostPassword(DemoDesktop.password).map { session.unlock.perform(.remember($0)) }
        await expect(String(localized: "记住了密码"), within: 5) { session.unlock.hasPassword && session.unlock.entry == nil }
        host.send(.lockScreen)
        await expect(String(localized: "又锁上了"), within: 5) { session.screen == .locked }
        session.unlock.perform(.unlock)
        await expect(String(localized: "用存着的密码解开"), within: 10) { session.screen == .unlocked && session.unlock.stage == .idle }
    }

    // MARK: 端口映射

    private func checkPorts() async {
        runtime.model.perform(.showPorts(session.id))
        guard let panel = NSApp.windows.lazy.compactMap({ $0.windowController as? PortsWindowController }).first, let page = panel.model.mappings.first, panel.model.mappings.count == 1 else {
            return await expect(String(localized: "端口映射里有那个网页，也只有它"), within: 0) { false }
        }
        session.perform(.authorizeTerminal)
        await expect(String(localized: "授权以后连上了"), within: 10) { panel.model.link == .connected }
        let text = await read(page, in: panel.model)
        await expect(String(localized: "打得开那台 Mac 上的网页"), within: 0) { text?.contains(DemoWebPage.sentence) == true }
        // 拿演示自己另一个真的有人在听的端口来试：不是那个网页的，一律当没有，绝不接到这台 Mac 上别的程序那里去。
        guard let port = host.port else { return await expect(String(localized: "演示 Mac 说过自己的端口"), within: 0) { false } }
        let other = PortMapping(port: port, localPort: page.localPort + 1)
        panel.model.perform(.save([page, other]))
        await expect(String(localized: "加一个别的端口，重新连上"), within: 10) { panel.model.localPorts.count == 2 && panel.model.link == .connected }
        // 窗口被挡着就不会去试通不通。
        panel.onVisibilityChange(true)
        await expect(String(localized: "那一个没有东西在听，网页还通着"), within: 6) { panel.model.answers == [page.id: .listening, other.id: .nobodyListening] }
        let leaked = await read(other, in: panel.model)
        await expect(String(localized: "那个端口也确实打不开"), within: 0) { leaked == nil }
        panel.close()
    }

    /// 和点「打开」以后浏览器问的一样，只是不真的开浏览器。
    private func read(_ mapping: PortMapping, in ports: PortsModel) async -> String? {
        let settings = URLSessionConfiguration.ephemeral
        // 系统设了代理也不走。
        (settings.connectionProxyDictionary, settings.timeoutIntervalForRequest) = ([:], 5)
        guard let url = ports.url(of: mapping), let (page, _) = try? await URLSession(configuration: settings).data(from: url) else { return nil }
        return String(decoding: page, as: UTF8.self)
    }

    // MARK: 动手

    private func extra(_ display: UInt32) -> ExtraWindowController? { NSApp.windows.lazy.compactMap { $0.windowController as? ExtraWindowController }.first { $0.screen.display == display } }

    private func view(of display: UInt32) -> RemoteScreenView? {
        func find(in view: NSView?) -> RemoteScreenView? { view as? RemoteScreenView ?? view?.subviews.lazy.compactMap(find).first }
        return extra(display)?.screen.screen ?? find(in: NSApp.windows.first { $0.windowController is RemoteWindowController }?.contentView)
    }

    /// 演示 Mac 上的一样东西在画面的哪里，0 到 1。
    private func place(of thing: (DemoScreen) -> CGRect, on display: UInt32) -> (x: Float, y: Float) {
        guard let screen = DemoScreen.all(session.displays).first(where: { $0.id == display }) else { return (0, 0) }
        return (Float(thing(screen).midX / screen.size.width), Float(thing(screen).midY / screen.size.height))
    }

    /// 在看着那块屏的窗口里点一下。
    private func press(_ button: KeyPath<DemoScreen, CGRect>, on display: UInt32) {
        guard let view = view(of: display) else { return }
        let (x, y) = place(of: { $0[keyPath: button] }, on: display), position = PointerPosition(sequence: view.pointerSequence, x: x, y: y, display: view.display)
        for isDown in [true, false] { view.onInput(.button(0, isDown: isDown, clickCount: 1, at: position, flags: [])) }
    }

    private func expect(_ name: String, within seconds: Double, _ isTrue: () -> Bool) async {
        let begun = ContinuousClock.now
        while !isTrue(), ContinuousClock.now - begun < .seconds(seconds) { try? await Task.sleep(for: .milliseconds(50)) }
        let took = String(format: String(localized: "%.1f 秒"), (ContinuousClock.now - begun) / .seconds(1))
        if isTrue() { return print("✓ \(name) \(took)") }
        tally.failures += 1
        print("✗ \(name) \(took)：\(session.phase) 屏 \(session.displays.map(\.id)) 看着 \(session.showing.map(String.init) ?? "-") \(session.statistics.host.width) 宽 问题 \(session.problems.map(\.rawValue)) \(session.screen) 文件 \(session.files.items.map(\.name)) \(session.files.problem ?? "")" +
              " 传输 \(session.files.transfers.map { "\($0.name) \($0.state)" }) 那边 \(host.state) 遮屏 \(session.screenCover) 解锁 \(session.unlock.stage) \(session.unlock.entry.map { "\($0)" } ?? "-") 提示 \(session.notice ?? "-")")
    }
}
#endif

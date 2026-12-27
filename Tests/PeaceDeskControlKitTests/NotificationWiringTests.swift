import AppKit
@testable import PeaceDeskControlKit
import PeaceDeskCore
@testable import PeaceDeskHostKit
@testable import PeaceDeskLink
@testable import PeaceDeskShare
import PeaceDeskTestKit
import XCTest

/// 从主控端真的入口一路走到通知，看接对了没有。被控端在 127.0.0.1 上，窗口从不显示。
@MainActor final class NotificationWiringTests: XCTestCase {
    private let desk = StandInNotifications(), local = StandInDevices(), me = try! DeviceIdentity.temporary()
    private var host: LoopbackHost!
    private var runtime: ControllerRuntime!
    private var shown: [NSWindowController] = []
    private var home: URL { local.folder.appending(path: "那台 Mac") }
    private var id: DeviceID { host.peer.id }

    override func setUp() async throws {
        Offscreen.prepare()
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        host = try await LoopbackHost.start(trusting: [me])
        let server = FileServer(roots: [home], dropFolder: home.appending(path: "Downloads/PeaceDesk")), book = try HostBook(url: nil)
        host.machine.arrange { $0.serveFiles = { await server.serve($0) } }
        try book.add(host.peer, address: "127.0.0.1")
        try book.update(id) {
            $0.terminal = TerminalAccess(userName: "me", hostKeys: ["ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8g"], isRemoteLoginOn: true, isKeyAuthorized: true)
        }
        // 上次关掉了哪个，这次打开还是关着的。
        desk.choices.whenTerminalRings = false
        runtime = ControllerRuntime(book: book, system: .init(
            computerName: "随身的 Mac", unlockIdentity: { [me] in me }, isAccessibilityGranted: { false }, requestAccessibility: {}, open: { _ in }, copy: { _ in }, showFailure: { XCTFail($0) },
            show: { self.shown.append($0) }, showDevices: {}, capturesSystemShortcuts: false, saveCapturesSystemShortcuts: { _ in }, notifications: desk.system),
            terminals: RemoteTerminals(folder: local.folder, sshPath: TerminalStandIn.path, makeKey: { _ in .temporary() }), devices: local.devices, sessionPort: host.port,
            inspector: HostInspector(knock: { _ in .silent }, isOffline: { false }, isOnPrivateNetwork: { true }))
    }

    override func tearDown() async throws {
        for window in shown { window.close() }
        await runtime.shutDown()
        await host.stop()
        local.remove()
    }

    func testATerminalIsAnnouncedUntilItIsSeen() async throws {
        XCTAssertEqual(runtime.model.notifies, .init(whenTerminalRings: false))
        runtime.model.perform(.openTerminal(id))
        await expect("打开终端") { !shown.isEmpty }
        let terminal = try XCTUnwrap(shown.first as? TerminalWindowController)
        terminal.screen.feed(text: "\u{1b}]9;关着的时候\u{7}\u{1b}]2;说完了\u{7}")
        await expect("都收到了") { terminal.programTitle == "说完了" }
        runtime.model.perform(.setNotifies(.init()))
        XCTAssertEqual(runtime.model.notifies, .init())
        XCTAssertEqual(desk.saved, [.init()])
        terminal.screen.feed(text: "\u{1b}]9;打开以后\u{7}")
        await expect("弹一条") { !desk.posted.isEmpty }
        XCTAssertEqual(desk.posted, [.init(id: RemoteNotifications.id(of: terminal), title: host.peer.name, body: "打开以后")])
        terminal.window?.becomeMain()
        XCTAssertEqual(desk.center, [:], "看过了就收走")
        terminal.onStop(terminal)
        await expect("停下来也弹一条") { desk.posted.count == 2 }
        XCTAssertEqual(desk.posted.last?.body, "停下来了 · 说完了")
    }

    private func connect() async throws -> RemoteSessionModel {
        runtime.model.perform(.connect(id))
        await expect("连上") { runtime.model.sessions[id]?.phase == .connected }
        return try XCTUnwrap(runtime.model.sessions[id])
    }

    private func write(_ names: String..., in folder: URL) throws -> [URL] {
        try names.map { name in
            let file = folder.appending(path: name)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("内容".utf8).write(to: file)
            return file
        }
    }

    /// 一批说一次，数的是文件，不是选中了几项。看过那台 Mac 的窗口就收走。
    func testFilesThatEndWhileThePersonIsElsewhereAreAnnounced() async throws {
        let session = try await connect(), files = session.files
        _ = try write("相册/一.jpg", "相册/二.jpg", in: local.folder)
        let letter = try write("信.txt", in: local.folder)[0]
        _ = try write("报告.txt", in: home)
        files.perform(.send([letter]))
        await expect("传完") { files.transfers.first?.state == .finished }
        XCTAssertEqual(desk.posted, [], "一下子就传完了")

        // 现在起，刚开始传的也已经传了一分钟。
        desk.now = .now + .seconds(60)
        files.perform(.send([letter, local.folder.appending(path: "相册")]))
        await expect("传完了") { desk.posted.count == 1 }
        XCTAssertEqual(desk.posted, [.init(id: RemoteNotifications.filesID(of: id), title: session.hostName, body: "传完了 3 个文件")])
        files.perform(.fetch([home.path + "/报告.txt", home.path + "/没有这个"]))
        await expect("漏了一个") { desk.posted.count == 2 }
        files.perform(.fetch([home.path + "/没有这个"]))
        await expect("没传成") { desk.posted.count == 3 }
        XCTAssertEqual(desk.posted.dropFirst().map(\.body), ["传完了 1 个文件，有 1 个没传成", "有 1 个文件没传成"])
        XCTAssertEqual(Set(desk.center.values.map(\.body)), ["传完了 3 个文件", "有 1 个文件没传成"], "传完了的，不能把没传成的顶掉")
        files.perform(.send([letter]))
        await expect("又传完一批") { desk.posted.count == 4 }
        XCTAssertEqual(Set(desk.center.values.map(\.body)), ["传完了 1 个文件", "有 1 个文件没传成"], "同一台 Mac，新的顶掉旧的")
        shown.first { $0 is RemoteWindowController }?.window?.becomeMain()
        XCTAssertEqual(desk.center, [:])
    }

    /// 人自己取消、自己关掉窗口的，他知道。那台 Mac 断开了的，他不知道。
    func testOnlyWhatThePersonDidNotStopIsAnnounced() async throws {
        // 没人接话，一直传不动。
        host.machine.arrange { $0.serveFiles = nil }
        let session = try await connect(), files = session.files, letter = try write("信.txt", in: local.folder)
        desk.now = .now + .seconds(60)
        files.perform(.send(letter))
        await expect("开了通道") { host.machine.now.fileChannels == 1 }
        files.perform(.cancel(files.transfers[0].id))
        await expect("通道关了") { host.machine.now.fileChannels == 0 }
        files.perform(.send(letter))
        await expect("又开了一条") { host.machine.now.fileChannels == 1 }
        await host.server.disconnectController()
        await expect("断开了") { !desk.posted.isEmpty }
        XCTAssertEqual(desk.posted.map(\.body), ["有文件没传成：已经和那台 Mac 断开。下次再传同一个文件，会接着传。"])

        runtime.model.perform(.disconnect(id))
        await expect("窗口关了") { runtime.model.sessions[id] == nil }
        let again = try await connect().files
        again.perform(.send(letter))
        await expect("再开一条") { host.machine.now.fileChannels == 1 }
        shown.last?.close()
        await expect("通道关了") { host.machine.now.fileChannels == 0 }
        XCTAssertEqual(desk.posted.count, 1)
        XCTAssertEqual(desk.bounces, 0)
    }
}

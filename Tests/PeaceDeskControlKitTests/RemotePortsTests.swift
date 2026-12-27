import AppKit
import PeaceDeskCore
import PeaceDeskLink
import Synchronization
import XCTest
@testable import PeaceDeskControlKit

/// 「端口映射」什么时候开始连、还差哪一步、什么时候断开。ssh 是替身，窗口从不显示出来。
@MainActor final class RemotePortsTests: XCTestCase {
    private let id = DeviceID.sample(1)
    /// 本机的端口每次都挑空着的：3000 这种常用的，跑测试的这台 Mac 上可能真有应用在用。
    private var web = PortMapping(port: 3_000, localPort: 0), api = PortMapping(port: 4_000, localPort: 0)
    private let did = Recorder<ControllerAction>(), asked = Recorder<SessionAction>()
    private var folder = URL(fileURLWithPath: "/")
    private var controller: ControllerModel!
    private var terminals: RemoteTerminals!
    private var ports: RemotePorts!
    private var shown: [PortsWindowController] = [], opened: [URL] = []

    override func setUp() async throws {
        Offscreen.prepare()
        (web.localPort, api.localPort) = (try StandInPort.free(), try StandInPort.free())
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("peacedesk-\(UUID().uuidString.prefix(8))")
        controller = ControllerModel { [did] in did.record($0) }
        terminals = RemoteTerminals(folder: folder, sshPath: TerminalStandIn.path, makeKey: { _ in .temporary() })
        // 记下带着什么启动、进程号是多少，之后什么都不做。
        try TerminalStandIn.write("echo \"$@\" >> \"$dir/runs\"; echo $$ > \"$dir/pid\"; : >> \"$log\"; echo peacedesk-ready; exec sleep 60", for: terminals.agent())
        ports = RemotePorts(controller: controller, terminals: terminals, open: { [unowned self] in opened.append($0) }, show: { [unowned self] in shown.append($0 as! PortsWindowController) },
                            save: { [unowned self] id, mappings in
                                guard let index = controller.hosts.firstIndex(where: { $0.id == id }) else { return }
                                controller.hosts[index].portMappings = mappings
                            }, makeShell: { _, forwards in
                                var shell = try terminalShell()
                                shell.forwards = forwards
                                return shell
                            })
    }

    override func tearDown() async throws {
        ports.stop()
        terminals.stop()
        try FileManager.default.removeItem(at: folder)
    }

    private func access(isRemoteLoginOn: Bool = true, isKeyAuthorized: Bool = true, isForwardingAuthorized: Bool? = true) -> TerminalAccess {
        TerminalAccess(userName: "me", hostKeys: [], isRemoteLoginOn: isRemoteLoginOn, isKeyAuthorized: isKeyAuthorized, isForwardingAuthorized: isForwardingAuthorized)
    }

    private func host(_ mappings: [PortMapping], _ access: TerminalAccess?) -> SavedHost {
        var host = SavedHost.sample(1, "书房的 Mac mini")
        (host.portMappings, host.terminal) = (mappings, access)
        return host
    }

    private func open() throws -> PortsModel {
        ports.openPanel(for: id)
        return try XCTUnwrap(shown.last).model
    }

    private var runs: [String] { ((try? String(contentsOf: folder.appending(path: "ssh/runs"), encoding: .utf8)) ?? "").split(separator: "\n").map(String.init) }
    private var pid: pid_t? { (try? String(contentsOf: folder.appending(path: "ssh/pid"), encoding: .utf8)).flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) } }

    // MARK: 开始

    /// 应用一启动不自己连，会弹指纹框，人不知道是为什么。打开面板才连，只带上开着的。
    func testOpeningThePanelConnectsWhatIsTurnedOn() async throws {
        api.isOn = false
        controller.hosts = [host([web, api], access())]
        await pause(50)
        XCTAssertNil(pid)
        let model = try open()
        await expect("连上") { model.link == .connected }
        XCTAssertEqual(runs.count, 1)
        XCTAssertTrue(runs[0].contains("127.0.0.1:\(web.localPort):localhost:3000") && !runs[0].contains("localhost:4000"), runs[0])

        ports.openPanel(for: id)
        XCTAssertTrue(shown.count == 2 && shown[0] === shown[1], "还是同一个面板")
        // 画面连上又断开，和映射没有关系。
        let session = RemoteSessionModel(id: id, hostName: "书房的 Mac mini")
        controller.sessions = [id: session]
        session.phase = .connected
        await pause(50)
        session.terminal = access()
        await pause(50)
        controller.sessions = [:]
        await pause(50)
        XCTAssertEqual(model.link, .connected)
        XCTAssertEqual(runs.count, 1, "不用重新连")
    }

    /// 没授权就一步一步来，每一步只说差什么，好了自己接着往下走。
    func testEachMissingStepIsSaidAndTheNextOneFollows() async throws {
        controller.hosts = [host([web], nil)]
        let model = try open()
        XCTAssertEqual(model.obstacle, .notConnected)
        model.perform(.connect)
        XCTAssertEqual(did.take(), [.connect(id)])

        let session = RemoteSessionModel(id: id, hostName: "书房的 Mac mini") { [asked] in asked.record($0) }
        controller.sessions = [id: session]
        session.phase = .connected
        await expect("等它说能不能") { model.obstacle == .noAnswerYet }
        session.terminal = access(isRemoteLoginOn: false, isKeyAuthorized: false, isForwardingAuthorized: false)
        await expect("没打开「远程登录」") { model.obstacle == .remoteLoginOff }
        // 旧版授权过的钥匙只能开终端。
        session.terminal = access(isForwardingAuthorized: false)
        await expect("要再授权一次") { model.obstacle == .notAuthorized(opensTerminal: true) }
        XCTAssertNil(model.link)
        model.perform(.authorize)
        XCTAssertEqual(asked.take(), [.authorizeTerminal])
        session.terminal = access()
        await expect("授权好了自己就连上") { model.link == .connected }
        XCTAssertEqual(runs.count, 1)
    }

    /// 以前授权过、现在没连着画面，也能用。那台 Mac 的「远程登录」关没关，ssh 会说真话。
    func testAnAuthorizedMacNeedsNoPicture() async throws {
        controller.hosts = [host([web], access(isRemoteLoginOn: false))]
        let model = try open()
        await expect("连上") { model.link == .connected }
        XCTAssertNil(model.obstacle)
    }

    // MARK: 改动

    func testChangesAreSavedAndAppliedAtOnce() async throws {
        controller.hosts = [host([], access())]
        let model = try open()
        XCTAssertNil(model.link, "没有映射就不连")
        model.perform(.save([web]))
        XCTAssertEqual(controller.hosts[0].portMappings, [web])
        await expect("连上") { model.link == .connected }
        XCTAssertEqual(model.mappings, [web])
        model.perform(.save([web, api]))
        await expect("带着两条重新连上") { runs.count == 2 && model.link == .connected }
        XCTAssertTrue(runs[1].contains("127.0.0.1:\(web.localPort):localhost:3000") && runs[1].contains("127.0.0.1:\(api.localPort):localhost:4000"), runs[1])

        let last = try XCTUnwrap(pid)
        model.perform(.save([]))
        await expect("全部删掉就断开") { model.link == nil && kill(last, 0) != 0 }
        model.perform(.open(try XCTUnwrap(URL(string: "http://localhost:3000"))))
        XCTAssertEqual(opened.map(\.absoluteString), ["http://localhost:3000"])
    }

    func testTheTitleFollowsTheName() async throws {
        controller.hosts = [host([], nil)]
        _ = try open()
        let window = try XCTUnwrap(shown[0].window)
        XCTAssertEqual(window.title, "端口映射 · 书房的 Mac mini")
        controller.hosts[0].peer.name = "书房\n的 iMac"
        await expect("跟着改名") { window.title == "端口映射 · 书房的 iMac" }
    }

    // MARK: 结束

    /// 收回授权以后钥匙不能用了，连着的也要断。
    func testLosingTheAuthorizationEndsSSH() async throws {
        controller.hosts = [host([web], access())]
        let model = try open()
        await expect("连上") { model.link == .connected }
        let ssh = try XCTUnwrap(pid), session = RemoteSessionModel(id: id, hostName: "书房的 Mac mini")
        session.phase = .connected
        session.terminal = access(isKeyAuthorized: false, isForwardingAuthorized: false)
        controller.sessions = [id: session]
        await expect("断开，说明要授权") { model.link == nil && model.obstacle == .notAuthorized(opensTerminal: false) }
        await expect("ssh 退出") { kill(ssh, 0) != 0 }
    }

    func testRemovingTheMacEndsSSHAndItsPanel() async throws {
        controller.hosts = [host([web], access())]
        let model = try open()
        await expect("连上") { model.link == .connected }
        let ssh = try XCTUnwrap(pid)
        controller.hosts = []
        await expect("断开") { model.link == nil && kill(ssh, 0) != 0 }
        ports.openPanel(for: id)
        XCTAssertEqual(shown.count, 1, "已经没有这台了")
        // 重新配对以后是新的一份。
        controller.hosts = [host([], access())]
        ports.openPanel(for: id)
        XCTAssertFalse(shown[0] === shown[1])
    }

    func testQuittingEndsSSH() async throws {
        controller.hosts = [host([web], access())]
        let model = try open()
        await expect("连上") { model.link == .connected }
        let ssh = try XCTUnwrap(pid)
        ports.stop()
        await expect("ssh 退出") { kill(ssh, 0) != 0 }
        controller.hosts[0].portMappings = [api]
        await pause(100)
        XCTAssertEqual(runs.count, 1, "正在退出，不能又启动一个")
    }

    /// 人看得见面板时才去试通不通，每次打开都重新看一遍。
    func testPortsAreCheckedEachTimeThePanelComesIntoView() async throws {
        let visits = Atomic(0)
        controller.hosts = [host([web], access())]
        let model = try open(), panel = shown[0]
        await expect("连上") { model.link == .connected }
        // 顶替 ssh 听着这个端口，数有几个连接。
        let port = try StandInPort(web.localPort) {
            visits.add(1, ordering: .relaxed)
            close($0)
        }
        await pause(100)
        XCTAssertEqual(visits.load(ordering: .relaxed), 0)
        panel.onVisibilityChange(true)
        await expect("看一遍") { visits.load(ordering: .relaxed) == 1 }
        panel.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: panel.window))
        panel.onVisibilityChange(true)
        await expect("再看一遍") { visits.load(ordering: .relaxed) == 2 }
        port.close()
    }
}

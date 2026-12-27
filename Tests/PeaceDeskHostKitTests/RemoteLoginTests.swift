import PeaceDeskLink
import Synchronization
import XCTest
@testable import PeaceDeskHostKit

final class RemoteLoginTests: XCTestCase {
    private let laptop = remoteLoginDevice(0xAB), tablet = remoteLoginDevice(0xCD)

    /// 按真实 tmux 3.5a 和系统 screen 4.00.03 的退出码和输出写的替身，包括 screen 只在首尾用的 `\r\n`。
    private final class Tools: Sendable {
        struct State {
            var tmuxServers: Set<String> = []
            var screens: [String] = []
            var ignoresQuit = false
            var tmuxFailure: String?
            /// 每条端口映射的连接：承载它的 sshd 进程号，和它上面那个带记号的命令。
            var connections: [(process: Int, command: String)] = []
            var calls: [[String]] = []
        }
        let state: Mutex<State>
        init(_ state: State) { self.state = Mutex(state) }

        func run(_ executable: String, _ arguments: [String]) -> (status: Int32, output: String) {
            state.withLock { state in
                state.calls.append([executable] + arguments)
                if executable == RemoteLogin.screenPath {
                    if arguments == ["-ls"] {
                        guard !state.screens.isEmpty else { return (1, "No Sockets found in /var/folders/T/.screen.\n\r\n") }
                        return (1, "There are screens on:\r\n" + state.screens.map { "\t\($0)\t(Detached)\n" }.joined() + "\(state.screens.count) Sockets in /var/folders/T/.screen.\n\r\n")
                    }
                    guard arguments.count == 4, arguments[0] == "-S", arguments[2...] == ["-X", "quit"] else { return (1, "usage") }
                    if !state.ignoresQuit { state.screens.removeAll { $0 == arguments[1] } }
                    return (0, "")
                }
                if executable == "/bin/ps" {
                    func line(_ process: Int, of parent: Int, _ command: String) -> String { String(format: "%5d %5d ", process, parent) + command + "\n" }
                    // 这台 Mac 上也开着 PeaceDesk，它启动的 ssh 带着同样的记号。
                    return (0, line(1, of: 0, "/sbin/launchd") + line(500, of: 1, "/Applications/PeaceDesk.app/Contents/MacOS/PeaceDesk")
                        + line(501, of: 500, "/usr/bin/ssh -T -- 192.0.2.10 exec /bin/sh -c 'echo ready; read -r line' peacedesk-abababab-ports")
                        + state.connections.map { ($0.process == 1 ? "" : line($0.process, of: 1, "sshd-session: me@notty")) + line($0.process + 10_000, of: $0.process, $0.command) }.joined())
                }
                if executable == "/bin/kill" {
                    if !state.ignoresQuit { state.connections.removeAll { [String($0.process)] == arguments } }
                    return (0, "")
                }
                guard arguments.count == 3, arguments[0] == "-L", arguments[2] == "kill-server" else { return (1, "usage") }
                if let failure = state.tmuxFailure { return (1, failure) }
                guard state.tmuxServers.contains(arguments[1]) else { return (1, "error connecting to /private/tmp/tmux-501/\(arguments[1]) (No such file or directory)\n") }
                if !state.ignoresQuit { state.tmuxServers.remove(arguments[1]) }
                return (0, "")
            }
        }
    }

    private func login(_ tools: Tools, tmux: [String] = ["/bin/ls"]) -> RemoteLogin {
        RemoteLogin(tmuxPaths: tmux) { tools.run($0, $1) }
    }

    // MARK: 结束会话

    /// 取消配对只结束这一台设备开的终端，别的设备和用户自己开的都不受影响。
    func testEndingSessionsStopsOnlyThisDevice() async throws {
        let tools = Tools(.init(tmuxServers: ["peacedesk-abababab", "peacedesk-cdcdcdcd", "default"],
                                screens: ["11.peacedesk-abababab-1.", "12.peacedesk-abababab-10.", "13.peacedesk-cdcdcdcd-1.", "14.mine", "15.ttys001.mac"]))
        try await login(tools).endSessions(of: laptop)
        tools.state.withLock {
            XCTAssertEqual($0.tmuxServers, ["peacedesk-cdcdcdcd", "default"])
            XCTAssertEqual($0.screens, ["13.peacedesk-cdcdcdcd-1.", "14.mine", "15.ttys001.mac"])
        }
    }

    /// 端口映射没有会话可以结束，不断开的话，取消配对以后隧道还一直通着。
    func testEndingSessionsAlsoDropsTheConnectionsThatForwardPorts() async throws {
        func command(_ name: String) -> String { "/bin/sh -c echo ready; read -r line \(name)" }
        let others = [(process: 77, command: command("peacedesk-cdcdcdcd-ports")), (78, command("peacedesk-abababab-ports.txt")), (79, "vim peacedesk-abababab-ports notes")]
        // 父进程是 1 的，承载它的连接已经没了。杀 1 号进程可是大事。
        let orphan = (process: 1, command: command("peacedesk-abababab-ports"))
        let tools = Tools(.init(connections: [(process: 4_321, command: command("peacedesk-abababab-ports")), (4_400, command("peacedesk-abababab-ports")), orphan] + others))
        try await login(tools).endSessions(of: laptop)
        tools.state.withLock {
            XCTAssertEqual($0.connections.map(\.process), [1, 77, 78, 79])
            XCTAssertEqual($0.calls.filter { $0[0] == "/bin/kill" }, [["/bin/kill", "4321"], ["/bin/kill", "4400"]])
        }
    }

    func testEndingSessionsWhenNoneAreRunningIsFine() async throws {
        let tools = Tools(.init(tmuxServers: ["peacedesk-cdcdcdcd"]))
        try await login(tools).endSessions(of: laptop)
        try await login(tools, tmux: ["/nonexistent/tmux"]).endSessions(of: laptop)
        tools.state.withLock { XCTAssertFalse($0.calls.contains { $0[0] == "/nonexistent/tmux" }) }
    }

    /// 没结束掉必须报错：界面上写着「已取消配对」，对方的终端却还开着，比报错危险得多。
    func testSurvivingSessionsAreReported() async {
        let states = [Tools.State(tmuxServers: ["peacedesk-abababab"], ignoresQuit: true), Tools.State(screens: ["11.peacedesk-abababab-1."], ignoresQuit: true),
                      Tools.State(ignoresQuit: true, connections: [(process: 4_321, command: "/bin/sh -c echo ready; read -r line peacedesk-abababab-ports")]),
                      Tools.State(tmuxFailure: "protocol version mismatch (client 9, server 8)")]
        for state in states {
            var login = login(Tools(state))
            login.recheckInterval = .milliseconds(1)
            do {
                try await login.endSessions(of: laptop)
                XCTFail("应该报错：\(state)")
            } catch { XCTAssertTrue(error is RemoteLoginError, "\(error)") }
        }
    }

    /// 异常退出留下的死套接字结束不掉，不能让取消配对永远报错。
    func testDeadScreenSocketsAreIgnored() async throws {
        try await RemoteLogin(tmuxPaths: []) { _, _ in (1, "There is a screen on:\r\n\t11.peacedesk-abababab-1.\t(Dead ???)\nRemove dead screens with 'screen -wipe'.\r\n") }.endSessions(of: laptop)
    }

    /// 设备编号是十六进制，会话名是用户起的，都可能碰巧带着 dead 这几个字母。
    func testSessionsWhoseNamesLookDeadAreStillEnded() async throws {
        let tools = Tools(.init(screens: ["11.peacedesk-deaddead-dead."]))
        let dead = try JSONDecoder().decode(DeviceID.self, from: JSONEncoder().encode(Data([0xDE, 0xAD, 0xDE, 0xAD]) + Data(repeating: 0, count: 28)))
        try await login(tools).endSessions(of: dead)
        tools.state.withLock { XCTAssertEqual($0.screens, []) }
    }

    /// 主控端的命令在这台 Mac 上放过两个小文件，取消配对时一起收走。
    func testRevokingAlsoRemovesTheFilesLeftForTheTerminal() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("peacedesk-revoke-\(UUID().uuidString)"), files = folder.appending(path: "Terminal")
        try FileManager.default.createDirectory(at: files.appending(path: "73"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data("altscreen on\n".utf8).write(to: files.appending(path: "screenrc"))
        let tools = Tools(.init(screens: ["11.peacedesk-abababab-1."])), grants = HostTerminalGrants(keys: AuthorizedKeys(url: folder.appending(path: "authorized_keys")), login: login(tools), files: files)
        try await grants.revoke(laptop)
        XCTAssertFalse(FileManager.default.fileExists(atPath: files.path))
        // 再收一次也不出错：从来没开过终端的，本来就没有。
        try await grants.revoke(laptop)
    }

    // MARK: 执行命令

    func testCommandOutputAndStatus() async throws {
        let ok = try await RemoteLogin.runCommand("/bin/sh", ["-c", "echo out; echo err >&2; exit 3"])
        XCTAssertEqual(ok.status, 3)
        XCTAssertEqual(ok.output, "out\nerr\n")
    }

    /// 用户的环境里可能设过这两个变量，带过去就会去别的地方找会话，找不到就以为没有。
    func testCommandsDoNotInheritSocketLocations() async throws {
        setenv("TMUX_TMPDIR", "/elsewhere", 1)
        setenv("SCREENDIR", "/elsewhere", 1)
        defer { unsetenv("TMUX_TMPDIR"); unsetenv("SCREENDIR") }
        let environment = try await RemoteLogin.runCommand("/usr/bin/env", []).output
        XCTAssertFalse(environment.contains("elsewhere"), environment)
    }

    /// 卡死的 tmux 服务不能拖住取消配对。
    func testHungCommandIsStopped() async throws {
        let start = ContinuousClock.now
        do {
            _ = try await RemoteLogin.runCommand("/bin/sh", ["-c", "trap '' TERM; while :; do sleep 0.1; done"], timeout: .milliseconds(300))
            XCTFail("应该超时")
        } catch {}
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(3))
    }

    /// 平时每半分钟就要问一次还有哪些终端。每次漏掉一个打开的文件，几个小时以后就什么都打不开了。
    func testCommandsLeaveNothingOpen() async throws {
        func openFiles() throws -> Int { try FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count }
        _ = try await RemoteLogin.runCommand("/usr/bin/true", [])
        let before = try openFiles()
        for _ in 0..<20 { _ = try await RemoteLogin.runCommand("/usr/bin/true", []) }
        XCTAssertLessThan(try openFiles(), before + 10)
    }

    // MARK: 主机信息

    func testHostKeysAreReadWithoutCommentsAndBrokenFilesAreSkipped() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("peacedesk-hostkeys-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for type in ["ed25519", "ecdsa"] {
            _ = try remoteLoginOutput("/usr/bin/ssh-keygen", "-q", "-t", type, "-N", "", "-C", "root@home-mac", "-f", folder.appendingPathComponent("ssh_host_\(type)_key").path)
        }
        try Data("ssh-rsa AAAAC3NzaC1lZDI1NTE5AAAAIB root@home-mac\n".utf8).write(to: folder.appendingPathComponent("ssh_host_rsa_key.pub"))
        try Data("ssh-ed25519\n".utf8).write(to: folder.appendingPathComponent("ssh_host_dsa_key.pub"))
        let keys = RemoteLogin(hostKeyFolder: folder).hostPublicKeys()
        let expected = try ["ecdsa", "ed25519"].map {
            try String(contentsOf: folder.appendingPathComponent("ssh_host_\($0)_key.pub"), encoding: .utf8).split(separator: " ").prefix(2).joined(separator: " ")
        }
        XCTAssertEqual(keys, expected)
        XCTAssertEqual(RemoteLogin(hostKeyFolder: folder.appendingPathComponent("missing")).hostPublicKeys(), [])
    }

    func testUserNameIsTheLoginName() { XCTAssertEqual(RemoteLogin().userName, NSUserName()) }

    func testListeningIsDecidedByConnecting() throws {
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = UInt32(INADDR_LOOPBACK).bigEndian
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let port = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { target in
                XCTAssertEqual(Darwin.bind(listener, target, size), 0)
                XCTAssertEqual(getsockname(listener, target, &size), 0)
            }
            return UInt16(bigEndian: $0.pointee.sin_port)
        }
        XCTAssertEqual(listen(listener, 1), 0)
        XCTAssertTrue(RemoteLogin(sshPort: port).isListening())
        close(listener)
        XCTAssertFalse(RemoteLogin(sshPort: port).isListening())
    }
}

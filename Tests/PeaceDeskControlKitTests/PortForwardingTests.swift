import PeaceDeskHostKit
import PeaceDeskLink
import Network
import Synchronization
import XCTest
@testable import PeaceDeskControlKit

/// 用替身脚本顶替 ssh，看映射怎么开始、换端口、重启和结束，通不通说得对不对。不连真的 sshd。
@MainActor final class PortForwardingTests: XCTestCase {
    private var folder = URL(fileURLWithPath: "/")
    private var agent: SSHAgent!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("peacedesk-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        agent = try SSHAgent(key: .temporary(), in: folder)
    }

    override func tearDown() async throws {
        agent.stop()
        try FileManager.default.removeItem(at: folder)
    }

    // MARK: 给 ssh 的参数

    func testOneSSHCarriesEveryMappingAndOpensNoTerminal() async throws {
        let web = mapping(3_000), printer = mapping(80, at: "192.0.2.30", localPort: 8_080), (model, _) = try start([web, printer])
        await expect("连上") { model.link == .connected }
        let runs = try contents("runs")
        XCTAssertEqual(runs.filter(\.isNewline).count, 1, runs)
        for part in ["-T", "-L 127.0.0.1:3000:localhost:3000", "-L 127.0.0.1:8080:192.0.2.30:80", "peacedesk-\(terminalDevice(0xC0))-ports\n"] { XCTAssertTrue(runs.contains(part), "\(part)：\(runs)") }
        for part in ["-tt", "tmux", "screen"] { XCTAssertFalse(runs.contains(part), "\(part)：\(runs)") }
        XCTAssertEqual(model.localPorts, [web.id: 3_000, printer.id: 8_080])
    }

    /// 以 ssh 自己解析出来的为准。`-G` 只打印，不联网。
    func testSSHUnderstandsEveryOption() throws {
        var shell = try terminalShell()
        shell.forwards = [try PortForward(mapping(3_000), localPort: 3_000), try PortForward(mapping(80, at: "fd00::30"), localPort: 8_080)]
        let result = try TerminalCommand.run("/usr/bin/ssh", ["-G"] + shell.arguments(agent: agent, files: SSHFiles(knownHosts: URL(fileURLWithPath: "/tmp/known hosts"), log: URL(fileURLWithPath: "/dev/null"))))
        XCTAssertEqual(result.status, 0, result.text)
        let options = Set(result.text.split(separator: "\n").map(String.init))
        for option in ["localforward [127.0.0.1]:3000 [localhost]:3000", "localforward [127.0.0.1]:8080 [fd00::30]:80", "exitonforwardfailure yes", "clearallforwardings no", "requesttty false",
                       "forwardagent no", "permitlocalcommand no", "controlmaster false", "passwordauthentication no", "kbdinteractiveauthentication no", "stricthostkeychecking true",
                       "serveraliveinterval 5", "serveralivecountmax 3"] { XCTAssertTrue(options.contains(option), "\(option)：\(result.text)") }
        XCTAssertEqual(options.filter { $0.hasPrefix("localforward") }.count, 2)
        XCTAssertFalse(options.contains { $0.hasPrefix("remoteforward") || $0.hasPrefix("dynamicforward") })
        // 映射的不需要终端，开终端的不能带着映射。
        shell.forwards = []
        XCTAssertFalse(shell.arguments(agent: agent, files: SSHFiles(in: folder)).contains { $0 == "-L" || $0 == "-T" })
    }

    /// 两边说好的记号要对得上：被控机照它找到这条连接，收回授权时一起断开。
    func testTheHostFindsAndEndsTheConnection() async throws {
        let controller = terminalDevice(Data((0..<32).map { _ in .random(in: 0...255) }))
        // 顶替 sshd：命令由它启动，它结束就是连接断了。命令放在环境里，写在参数里的话，它自己也带着记号，跟着没命的就是跑测试的这个进程。
        let sshd = Process(), input = Pipe(), output = Pipe()
        sshd.executableURL = URL(fileURLWithPath: "/bin/sh")
        sshd.arguments = ["-c", "/bin/zsh -fc \"$COMMAND\"; exit 0", "sshd"]
        sshd.environment = ["COMMAND": PortForwarding.remoteCommand(group: "peacedesk-\(controller)")]
        (sshd.standardInput, sshd.standardOutput) = (input, output)
        try sshd.run()
        addTeardownBlock {
            try? input.fileHandleForWriting.close()
            sshd.waitUntilExit()
        }
        XCTAssertEqual(String(decoding: output.fileHandleForReading.availableData, as: UTF8.self), PortForwarding.readySign + "\n")
        try await RemoteLogin().endSessions(of: terminalDevice(0x77))
        XCTAssertTrue(sshd.isRunning, "别的 Mac 的不动")
        try await RemoteLogin().endSessions(of: controller)
        await expect("连接断了") { !sshd.isRunning }
    }

    /// 那边的登录 shell 是什么都有可能。连接断开时输入就到头了，命令要自己结束。
    func testTheRemoteCommandWorksInEveryLoginShellAndEndsWithTheConnection() {
        let shells = ["/bin/zsh", "/bin/bash", "/bin/sh", "/bin/tcsh", "/bin/ksh", "/bin/dash"], command = PortForwarding.remoteCommand(group: "peacedesk-c0c0c0c0")
        DispatchQueue.concurrentPerform(iterations: shells.count) { index in
            let result = try? TerminalCommand.run(shells[index], ["-c", command])
            XCTAssertEqual(result?.text, PortForwarding.readySign + "\n", shells[index])
        }
    }

    // MARK: 开始和结束

    /// 那台 Mac 的欢迎词也是输出。那时登录还没成，端口也不一定听上了。
    func testAWelcomeMessageIsNotBeingConnected() async throws {
        let (model, _) = try start([mapping(3_000)], ssh: """
            echo '欢迎使用'; : > "$dir/greeted"
            while [ ! -e "$dir/go" ]; do sleep 0.02; done
            : >> "$log"; printf peacedesk-; sleep 0.05; echo ready; exec sleep 60
            """)
        await expect("说过欢迎词") { exists("greeted") }
        await pause(100)
        XCTAssertEqual(model.link, .connecting)
        try Data().write(to: folder.appendingPathComponent("go"))
        await expect("连上") { model.link == .connected }
    }

    /// 被占着的换一个。占着的应用走了也不换回来：打开着的网址不能变。
    func testATakenPortIsSwappedAndTheNewOneIsKept() async throws {
        let web = mapping(3_000), api = mapping(4_000), taken = Mutex<Set<UInt16>>([3_000])
        let (model, forwarding) = try start([web], isTaken: { port in taken.withLock { $0.contains(port) } })
        await expect("连上") { model.link == .connected }
        XCTAssertEqual(model.localPorts, [web.id: 3_001])
        taken.withLock { $0 = [] }
        forwarding.run([web, api])
        await expect("带着两条连上") { model.link == .connected }
        XCTAssertEqual(model.localPorts, [web.id: 3_001, api.id: 4_000])
        XCTAssertTrue(try contents("runs").contains("-L 127.0.0.1:3001:localhost:3000"))
    }

    /// 看着空着，ssh 却听不上。不换一个的话，会一直重试同一个。
    func testAPortSSHCannotUseIsSwappedToo() async throws {
        let web = mapping(3_000)
        let (model, _) = try start([web], ssh: """
            echo "$@" >> "$dir/runs"
            case "$*" in *127.0.0.1:3000:*)
                printf 'bind [127.0.0.1]:3000: Address already in use\\r\\nchannel_setup_fwd_listener_tcpip: cannot listen to port: 3000\\r\\nCould not request local forwarding.\\r\\n' >> "$log"
                exit 255;;
            esac
            : >> "$log"; echo peacedesk-ready; exec sleep 60
            """)
        await expect("换一个就连上") { model.link == .connected }
        XCTAssertEqual(model.localPorts, [web.id: 3_001])
    }

    func testOnlyAChangeRestartsSSH() async throws {
        let web = mapping(3_000), api = mapping(4_000), (model, forwarding) = try start([web])
        await expect("连上") { model.link == .connected }
        let first = try pid
        forwarding.run([web])
        await pause(100)
        XCTAssertEqual(model.link, .connected)
        XCTAssertEqual(try contents("runs").filter(\.isNewline).count, 1, "一样的不重启")
        forwarding.run([web, api])
        XCTAssertEqual(model.link, .connecting)
        await expect("带着两条重新连上") { model.link == .connected }
        XCTAssertEqual(try contents("runs").filter(\.isNewline).count, 2)
        await expect("旧的退出了") { kill(first, 0) != 0 }

        let second = try pid
        forwarding.run([])
        XCTAssertNil(model.link)
        XCTAssertFalse(forwarding.isRunning)
        XCTAssertTrue(model.localPorts.isEmpty && model.answers.isEmpty)
        await expect("全部关掉，ssh 也退出") { kill(second, 0) != 0 }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: agent.folder.path).sorted(), ["agent", "key.pub"], "不留文件")
    }

    /// 关掉又马上打开。旧的 ssh 还没退出，端口还占着，不能当成别的应用在用，换一个。
    func testTurningOffAndOnKeepsThePort() async throws {
        let port = try StandInPort.free(), web = mapping(3_000, localPort: port), api = mapping(4_000, localPort: try StandInPort.free())
        for wanted in [[[], [web]], [[api], [api, web]]] {
            let (model, forwarding) = try start([web], isTaken: LocalPort.isTaken)
            await expect("连上") { model.link == .connected }
            let old = try StandInPort(port)
            for mappings in wanted { forwarding.run(mappings) }
            await pause(200)
            XCTAssertEqual(model.link, .connecting, "旧的还没放开")
            old.close()
            await expect("又连上") { model.link == .connected }
            XCTAssertEqual(model.localPorts[web.id], port)
            forwarding.stop()
        }
    }

    /// 断线后自己重连。那段时间里不知道通不通，以前的结果不能还挂着。
    func testALostConnectionIsRetriedAndForgetsTheAnswers() async throws {
        let port = try StandInForward(in: folder), web = mapping(3_000, localPort: port.number)
        let (model, forwarding) = try start([web], ssh: """
            echo "$log" > "$dir/log"; : >> "$log"; echo x >> "$dir/runs"; echo peacedesk-ready
            [ $(wc -l < "$dir/runs") -gt 1 ] && exec sleep 60
            while [ ! -e "$dir/drop" ]; do sleep 0.02; done
            printf 'Timeout, server 127.0.0.1 not responding.\\r\\n' >> "$log"; exit 255
            """, second: .milliseconds(200))
        forwarding.isWatched = true
        await expect("通了") { model.answers[web.id] == .listening }
        port.answer = .nothing
        try Data().write(to: folder.appendingPathComponent("drop"))
        await expect("等着重连") { if case .waiting(_, seconds: 1) = model.link { true } else { false } }
        XCTAssertEqual(model.answers, [:])
        await expect("又连上") { model.link == .connected }
        XCTAssertEqual(model.localPorts, [web.id: port.number])
    }

    /// 没按指纹就停下来等人，不能一遍遍弹框。
    func testRefusingTheFingerprintStopsUntilAskedAgain() async throws {
        let web = mapping(3_000)
        let (model, forwarding) = try start([web], ssh: """
            echo x >> "$dir/runs"; [ $(wc -l < "$dir/runs") -gt 1 ] && { : >> "$log"; echo peacedesk-ready; exec sleep 60; }
            printf 'sign_and_send_pubkey: signing failed for ECDSA "PeaceDesk" from agent: agent refused operation\\r\\nme@127.0.0.1: Permission denied (publickey).\\r\\n' >> "$log"; exit 255
            """)
        await expect("停下来") { model.link == .stopped(reason: "没有确认是你本人") }
        forwarding.run([web])
        await pause(100)
        XCTAssertEqual(try contents("runs"), "x\n", "别的事变了，也不自己再试")
        forwarding.retry()
        await expect("再试就连上") { model.link == .connected }
    }

    /// 钥匙打不开之类的，停在一句话上。再试一次要真的再试。
    func testProblemsBeforeStartingCanBeRetried() async throws {
        var isBroken = true
        let model = PortsModel(hostName: "书房的 Mac mini"), web = mapping(3_000)
        try TerminalStandIn.write(Self.working, for: agent)
        let forwarding = PortForwarding(model: model, sshPath: TerminalStandIn.path, isTaken: { _ in false }, agent: { [agent] in
            guard !isBroken else { throw LinkError.identity("钥匙打不开") }
            return agent!
        }, makeShell: Self.shell)
        addTeardownBlock { @MainActor in forwarding.stop() }
        forwarding.run([web])
        await expect("停下来") { if case .stopped = model.link { true } else { false } }
        forwarding.run([web])
        XCTAssertTrue(forwarding.isRunning)
        isBroken = false
        forwarding.retry()
        await expect("连上") { model.link == .connected }
    }

    /// 本机一个空着的端口都没有，也要说出来，不能悄悄少一条。
    func testNoFreePortIsSaid() async throws {
        let (model, _) = try start([mapping(3_000)], isTaken: { _ in true })
        await expect("说出来") { if case .waiting(let reason, _) = model.link { reason == "这台 Mac 上找不到空着的端口" } else { false } }
        XCTAssertFalse(exists("runs"))
    }

    func testReasonsAreExplained() {
        func outcome(_ code: Int32?, _ log: String) -> TerminalConnection.Outcome { PortForwarding.outcome(exitCode: code, log: log) }
        /// 开终端时怎么说，这里就怎么说，只是不带 ssh 的原话。
        func terminal(_ log: String) -> TerminalConnection.Outcome {
            var outcome = TerminalConnection.outcome(exitCode: 255, log: log)
            outcome.detail = nil
            return outcome
        }
        let refused = "debug1: channels.c:channel_post_port_listener():2031 (bin=/usr/bin/ssh, pid=1): Connection to port 3000 forwarding to localhost port 3000 requested.\r\nchannel 4: open failed: connect failed: Connection refused\r\n"
        // 那边的服务没开，不等于那台 Mac 没打开「远程登录」。
        XCTAssertEqual(outcome(255, refused), .init(reason: "连接已断开", retries: true))
        for log in ["Timeout, server 192.0.2.10 not responding.\r\n", "ssh: connect to host 192.0.2.10 port 22: Connection refused\r\n", "me@192.0.2.10: Permission denied (publickey).\r\n",
                    "Host key verification failed.\r\n"] {
            XCTAssertEqual(outcome(255, refused + log + refused), terminal(log), log)
            XCTAssertNotEqual(outcome(255, log), outcome(255, ""), log)
            XCTAssertNil(outcome(255, log).detail, log)
        }
        XCTAssertFalse(outcome(255, "me@192.0.2.10: Permission denied (publickey).\r\n").retries, "再试也一样，还会反复弹指纹框")
        XCTAssertEqual(outcome(255, "channel_setup_fwd_listener_tcpip: cannot listen to port: 3000\r\nCould not request local forwarding.\r\n"), .init(reason: "这台 Mac 的 3000 端口被占着", retries: true))
        // 那边的命令自己不会结束：有它的退出码，是那台 Mac 断开的。
        for code in [0, 1, 143, 255, nil] as [Int32?] { XCTAssertEqual(outcome(code, ""), .init(reason: "连接已断开", retries: true)) }
    }

    // MARK: 那边有没有服务

    func testAPortNobodyListensOnIsSaidAndCheckedAgain() async throws {
        let port = try StandInForward(in: folder), web = mapping(3_000, localPort: port.number), (model, forwarding) = try start([web])
        port.answer = .refused
        await expect("连上") { model.link == .connected }
        await pause(100)
        XCTAssertEqual(port.connections, 0, "没人看着面板，不去碰")
        XCTAssertNil(model.answers[web.id], "没试过，不能说通了")
        forwarding.isWatched = true
        await expect("没有东西在听") { model.answers[web.id] == .nobodyListening }
        XCTAssertEqual(model.link, .connected)
        port.answer = .confirmed
        await expect("服务起来了，自己会知道") { model.answers[web.id] == .listening }

        // 有的数据库把连上又走的当成攻击，封掉来源。
        let connections = port.connections
        await pause(300)
        XCTAssertEqual(port.connections, connections, "通着的不反复去碰")
        port.answer = .refused
        forwarding.isWatched = false
        forwarding.isWatched = true
        await expect("再打开面板时重新看一遍") { model.answers[web.id] == .nobodyListening }
    }

    /// 那台 Mac 还在找，没有下文时不下结论，也不一个接一个地连。迟到的回答照样算。
    func testSilenceIsSaidAndALateAnswerStillCounts() async throws {
        let port = try StandInForward(in: folder), web = mapping(3_000, localPort: port.number), (model, forwarding) = try start([web])
        port.answer = .nothing
        forwarding.isWatched = true
        await expect("没有回音") { model.answers[web.id] == .silent }
        XCTAssertEqual(port.connections, 1)
        try port.answerLate(.confirmed)
        await expect("通了") { model.answers[web.id] == .listening }
        XCTAssertEqual(port.connections, 1)
    }

    /// 浏览器连的也算数，不用等我们自己去试。
    func testConnectionsMadeByOtherAppsAreRead() async throws {
        let port = try StandInForward(in: folder), web = mapping(3_000, localPort: port.number), api = mapping(4_000), (model, _) = try start([web, api])
        await expect("连上") { model.link == .connected }
        port.answer = .refused
        let browser = LocalSocket(port: port.number)
        await expect("看见了") { model.answers == [web.id: .nobodyListening] }
        withExtendedLifetime(browser) {}
    }

    // MARK: 工具

    /// 登录成功、端口都听上了，什么都不再做。
    private static let working = "echo \"$@\" >> \"$dir/runs\"; echo $$ > \"$dir/pid\"; echo \"$log\" > \"$dir/log\"; : >> \"$log\"; echo peacedesk-ready; exec sleep 60"

    private static func shell(_ forwards: [PortForward]) throws -> RemoteShell {
        var shell = try terminalShell()
        shell.forwards = forwards
        return shell
    }

    private func mapping(_ port: UInt16, at address: String? = nil, localPort: UInt16? = nil) -> PortMapping { PortMapping(address: address, port: port, localPort: localPort ?? port) }

    private func start(_ mappings: [PortMapping], ssh: String = working, second: Duration = .milliseconds(20), isTaken: @escaping (UInt16) -> Bool = { _ in false }) throws -> (model: PortsModel, forwarding: PortForwarding) {
        try TerminalStandIn.write(ssh, for: agent)
        let model = PortsModel(hostName: "书房的 Mac mini")
        let forwarding = PortForwarding(model: model, sshPath: TerminalStandIn.path, second: second, isTaken: isTaken, agent: { [agent] in agent! }, makeShell: Self.shell)
        addTeardownBlock { @MainActor in forwarding.stop() }
        forwarding.run(mappings)
        return (model, forwarding)
    }

    private var pid: pid_t { get throws { try XCTUnwrap(pid_t(contents("pid").trimmingCharacters(in: .whitespacesAndNewlines))) } }

    private func contents(_ name: String) throws -> String { try String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8) }

    private func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).path) }
}

/// 这台 Mac 上一个有人在听的端口，只在 localhost 上。
final class StandInPort: Sendable {
    let number: UInt16
    private let listener: Int32
    private let source: DispatchSourceRead

    /// - Parameters:
    ///   - number: 不写就挑一个空着的。
    ///   - accept: 每来一个连接调一次，由它来关。
    init(_ number: UInt16? = nil, isIPv6: Bool = false, accept onConnect: @escaping @Sendable (Int32) -> Void = { Darwin.close($0) }) throws {
        for candidate in number.map({ [$0] }) ?? (0..<100).map({ _ in UInt16.random(in: 20_000...45_000) }) {
            let listener = socket(isIPv6 ? AF_INET6 : AF_INET, SOCK_STREAM, 0), address = SocketAddress(host: isIPv6 ? .ipv6(.loopback) : .ipv4(.loopback), port: candidate)!
            var on: Int32 = 1
            guard setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size)) == 0, fcntl(listener, F_SETFD, FD_CLOEXEC) == 0, fcntl(listener, F_SETFL, O_NONBLOCK) == 0,
                  address.withSockaddr({ bind(listener, $0, $1) }) == 0, listen(listener, 16) == 0 else {
                Darwin.close(listener)
                continue
            }
            (self.number, self.listener) = (candidate, listener)
            source = DispatchSource.makeReadSource(fileDescriptor: listener, queue: DispatchQueue(label: "peacedesk.stand-in-port"))
            source.setEventHandler { while case let connection = accept(listener, nil, nil), connection >= 0 { onConnect(connection) } }
            source.setCancelHandler { Darwin.close(listener) }
            source.resume()
            return
        }
        throw LinkError.socket("测试用的端口", errno)
    }

    deinit { source.cancel() }

    /// 等它真的不听了才返回。
    func close() {
        source.cancel()
        while LocalPort.isTaken(number) { usleep(1_000) }
    }

    static func free() throws -> UInt16 {
        let port = try StandInPort()
        port.close()
        return port.number
    }
}

/// 顶替真的 ssh 听着本机的端口：有人连进来，就在替身的日志里照真的那样写下那台 Mac 怎么说。
private final class StandInForward: Sendable {
    enum Answer { case confirmed, refused, nothing }

    private struct State {
        var answer = Answer.confirmed, connections = 0
    }

    private let state = Mutex(State())
    private let folder: URL
    private let port = Mutex<StandInPort?>(nil)

    var number: UInt16 { port.withLock { $0!.number } }
    var connections: Int { state.withLock { $0.connections } }
    var answer: Answer {
        get { state.withLock { $0.answer } }
        set { state.withLock { $0.answer = newValue } }
    }

    /// - Parameter folder: 替身脚本把日志的位置写在里面的 `log` 里。
    init(in folder: URL) throws {
        self.folder = folder
        let opened = try StandInPort { [weak self] in self?.accepted($0) }
        port.withLock { $0 = opened }
    }

    private func accepted(_ connection: Int32) {
        // 等对方先走再关，没有服务时真的 ssh 会马上关，对我们没有分别。
        DispatchQueue.global().asyncAfter(deadline: .now() + 1) { close(connection) }
        let (answer, channel) = state.withLock { state in
            state.connections += 1
            return (state.answer, 3 + state.connections)
        }
        try? write("debug1: channels.c:channel_post_port_listener():2031 (bin=/usr/bin/ssh, pid=1): Connection to port \(number) forwarding to localhost port 3000 requested.")
        try? write("debug1: channels.c:channel_new():559 (bin=/usr/bin/ssh, pid=1): channel \(channel): new direct-tcpip [direct-tcpip] (inactive timeout: 0)")
        try? write(answer, channel)
    }

    /// 给最近一个连接补上回答。
    func answerLate(_ answer: Answer) throws { try write(answer, 3 + connections) }

    private func write(_ answer: Answer, _ channel: Int) throws {
        switch answer {
        case .confirmed: try write("debug2: channels.c:channel_input_open_confirmation():3677 (bin=/usr/bin/ssh, pid=1): channel \(channel): open confirm rwindow 2097152 rmax 32768")
        case .refused: try write("channel \(channel): open failed: connect failed: Connection refused")
        case .nothing: break
        }
    }

    private func write(_ line: String) throws {
        let path = try String(contentsOf: folder.appendingPathComponent("log"), encoding: .utf8).trimmingCharacters(in: .newlines), log = open(path, O_WRONLY | O_APPEND)
        guard log >= 0 else { throw LinkError.socket("替身的日志", errno) }
        defer { close(log) }
        _ = (line + "\r\n").utf8CString.withUnsafeBytes { Darwin.write(log, $0.baseAddress, $0.count - 1) }
    }
}

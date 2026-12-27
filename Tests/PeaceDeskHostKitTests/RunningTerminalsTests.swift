import PeaceDeskLink
import Synchronization
import XCTest
@testable import PeaceDeskHostKit

/// 列会话和接会话都用替身：不碰这台 Mac 上真的 tmux 和 screen，也不打开「终端」。
final class RunningTerminalsTests: XCTestCase {
    private let laptop = remoteLoginDevice(0xAB), tablet = remoteLoginDevice(0xCD)
    private let folder = FileManager.default.temporaryDirectory.appending(path: "peacedesk 终端 \(UUID().uuidString)")

    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    /// 按真实 tmux 3.5a 和系统 screen 4.00.03 的退出码和输出写的替身。
    private final class Tools: Sendable {
        struct State {
            /// 每个服务里 `list-sessions` 的输出。
            var tmux: [String: String] = [:]
            /// 每行一个，后面是状态。
            var screens: [String] = []
            /// 每行一个进程：是谁启动的、用哪个终端设备。
            var processes = ""
            /// 卡死的程序，等到时限也没有回音。
            var hung: Set<String> = []
            var calls: [[String]] = []
            /// 交给「终端」的那个文件里写的。
            var scripts: [String] = []
            /// 「终端」刚启动，还没来得及读。
            var isTerminalStarting = false
        }
        let state: Mutex<State>
        init(_ state: State) { self.state = Mutex(state) }

        func run(_ executable: String, _ arguments: [String]) throws -> (status: Int32, output: String) {
            try state.withLock { state in
                state.calls.append([executable] + arguments)
                if state.hung.contains(executable) { throw RemoteLoginError.noResponse(executable) }
                if arguments == ["-ls"] {
                    guard !state.screens.isEmpty else { return (1, "No Sockets found in /var/folders/T/.screen.\n\r\n") }
                    return (1, "There are screens on:\r\n" + state.screens.map { "\t\($0)\n" }.joined() + "\(state.screens.count) Sockets in /var/folders/T/.screen.\n\r\n")
                }
                if executable == "/bin/ps" { return (0, state.processes) }
                guard arguments.contains("list-sessions") else { return (0, "") }
                guard arguments[0] == "-L", let sessions = state.tmux[arguments[1]] else { return (1, "error connecting to /private/tmp/tmux-501/\(arguments[1]) (No such file or directory)\n") }
                return (0, sessions)
            }
        }
        /// 顶替「终端」。那个文件运行起来，第一件事是删掉自己。
        func open(_ file: URL) throws {
            // 别人不能读，更不能改：「终端」会把里面写的直接运行。
            XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o700)
            let script = try String(contentsOf: file, encoding: .utf8)
            try state.withLock {
                $0.scripts.append(script)
                if !$0.isTerminalStarting { try FileManager.default.removeItem(at: file) }
            }
        }
        var calls: [[String]] { state.withLock { $0.calls } }
        var scripts: [String] { state.withLock { $0.scripts } }
    }

    /// `/bin/ls` 只是用来当一个装着的 tmux，不会真的运行。
    private func terminals(_ tools: Tools, tmux: [String] = ["/bin/ls"]) -> RunningTerminals {
        RunningTerminals(tmuxPaths: tmux, ttyFolder: folder.path, run: { try tools.run($0, $1) }, open: { try tools.open($0) }, retryInterval: .milliseconds(1))
    }

    private func tmux(_ number: Int, of device: DeviceID, usedAt: TimeInterval = 1_798_266_000) -> RunningTerminal {
        RunningTerminal(device: device, number: number, lastUsedAt: Date(timeIntervalSince1970: usedAt), session: .tmux(path: "/bin/ls"))
    }

    private func screen(_ name: String, _ number: Int, of device: DeviceID) -> RunningTerminal { RunningTerminal(device: device, number: number, session: .screen(name: name)) }

    // MARK: 找

    func testFindsWhatEachPairedMacLeftRunning() async {
        // tmux 按名字排，10 在 2 前面。
        let tools = Tools(.init(tmux: ["peacedesk-abababab": "1798266000 1\n1798260000 10\n1798266060 2\n"],
                                screens: ["4321.peacedesk-cdcdcdcd-1.\t(Attached)", "4400.peacedesk-abababab-3.\t(Detached)", "4500.peacedesk-cdcdcdcd-2.\t(Multi, detached)"]))
        let found = await terminals(tools, tmux: ["/nonexistent/tmux", "/bin/ls", "/bin/cat"]).opened(by: [tablet, laptop])
        XCTAssertEqual(found, [screen("4321.peacedesk-cdcdcdcd-1.", 1, of: tablet), screen("4500.peacedesk-cdcdcdcd-2.", 2, of: tablet),
                               tmux(1, of: laptop), tmux(2, of: laptop, usedAt: 1_798_266_060), screen("4400.peacedesk-abababab-3.", 3, of: laptop), tmux(10, of: laptop, usedAt: 1_798_260_000)])
        XCTAssertEqual(Set(tools.calls.map { $0[0] }), ["/bin/ls", "/usr/bin/screen", "/bin/ps"], "和主控端一样，只用第一个装着的 tmux")
    }

    /// screen 自己不说多久没动，看里面的程序最后一次读按键是什么时候。在里面又开了几个窗口的，按最近的那个算。
    func testIdleTimeInScreenComesFromTheProgramsInside() async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (device, readAt) in [("ttys001", 1_798_260_000), ("ttys002", 1_798_266_000), ("ttys003", 1_798_269_000)] {
            let path = folder.appending(path: device).path
            // 不用普通文件：刚建好的，会有别的程序来读一遍，读取时间就成了现在。
            XCTAssertEqual(mkfifo(path, 0o600), 0)
            // 只有输出不算，所以后来又写过的时间不能拿来用。
            let times = [timeval(tv_sec: readAt, tv_usec: 0), timeval(tv_sec: readAt + 9_999, tv_usec: 0)]
            XCTAssertEqual(utimes(path, times), 0)
        }
        let tools = Tools(.init(screens: [4_321, 4_400, 4_500, 4_600].enumerated().map { "\($1).peacedesk-abababab-\($0 + 1).\t(Detached)" },
                                processes: "    1 ??      \n 4321 ttys002 \n 4321 ttys001 \n14321 ttys003 \n 4400 ttys003 \n 4500 ttys009 \n 4600 ??      \n"))
        let found = await terminals(tools).opened(by: [laptop])
        XCTAssertEqual(found.map(\.lastUsedAt), [Date(timeIntervalSince1970: 1_798_266_000), Date(timeIntervalSince1970: 1_798_269_000), nil, nil])
        XCTAssertEqual(tools.calls.filter { $0[0] == "/bin/ps" }.count, 1, "问一次就够")
    }

    /// 名字谁都能起。人自己开的、别的 Mac 的、长得像的，一律不列。
    func testOnlyNamesWeGiveAreListed() async {
        let names = ["work", "a b", "it's", "\"1\"", "1;reboot", "1 2", "3\\nx", "01", "+1", "-1", "0", "10000", "１", "1.", "", "99999999999999999999"]
        let screens = ["11.work", "12.ttys001.mac", "13.peacedesk-abababab-1", "14.peacedesk-abababab-1.x", "15.peacedesk-abababab-01.", "16.peacedesk-abababab-.", "17.peacedesk-ababababa-1.",
                       "18.peacedesk-efefefef-1.", "019.peacedesk-abababab-1.", "+20.peacedesk-abababab-1.", "x.peacedesk-abababab-1.", ".peacedesk-abababab-1.", "21.mypeacedesk-abababab-1.",
                       "22.peacedesk-abababab-1;reboot.", "23.peacedesk-abababab-1 -X quit."].map { $0 + "\t(Detached)" } + ["24.peacedesk-abababab-1.\t(Dead ???)", "25.peacedesk-abababab-1."]
        let tools = Tools(.init(tmux: ["peacedesk-abababab": names.map { "1798266000 \($0)\n" }.joined() + "1\n 1\nnan 1\n-5 1\n1e999 1\n", "default": "1798266000 1\n"], screens: screens))
        let found = await terminals(tools).opened(by: [laptop, tablet])
        XCTAssertEqual(found, [])
        XCTAssertTrue(tools.calls.filter { $0[0] == "/bin/ls" }.allSatisfy { ["peacedesk-abababab", "peacedesk-cdcdcdcd"].contains($0[2]) }, "只问我们自己的服务，不问人自己的")
    }

    /// 没配对过的 Mac 不会留下终端，不用去问。
    func testNothingIsAskedBeforeAnyMacIsPaired() async {
        let tools = Tools(.init(screens: ["11.peacedesk-abababab-1.\t(Detached)"])), found = await terminals(tools).opened(by: [])
        XCTAssertEqual(found, [])
        XCTAssertEqual(tools.calls, [])
    }

    /// 一个程序卡死了，另一个里面的还要列得出来。查不出多久没动的，也照样列。
    func testAProgramThatDoesNotAnswerIsSkipped() async {
        let state = Tools.State(tmux: ["peacedesk-abababab": "1798266000 1\n"], screens: ["4400.peacedesk-abababab-3.\t(Detached)"])
        let inTmux = tmux(1, of: laptop), inScreen = screen("4400.peacedesk-abababab-3.", 3, of: laptop)
        for (hung, left) in [("/bin/ls", [inScreen]), ("/usr/bin/screen", [inTmux]), ("/bin/ps", [inTmux, inScreen])] {
            var state = state
            state.hung = [hung]
            let found = await terminals(Tools(state)).opened(by: [laptop])
            XCTAssertEqual(found, left)
        }
        let none = await terminals(Tools(.init()), tmux: ["/nonexistent/tmux"]).opened(by: [laptop])
        XCTAssertEqual(none, [])
    }

    // MARK: 接

    private var file: URL { folder.appending(path: "terminal.command") }

    func testTerminalRunsOnlyTheOneCommandThatPicksItUp() async throws {
        let tools = Tools(.init(tmux: ["peacedesk-abababab": "1798266000 7\n"], screens: ["4400.peacedesk-cdcdcdcd-3.\t(Attached)"])), terminals = terminals(tools)
        let unset = "'/usr/bin/env' '-u' 'TMUX' '-u' 'TMUX_TMPDIR' '-u' 'STY' '-u' 'SCREENDIR'"
        for (terminal, command) in [(tmux(7, of: laptop), "'/bin/ls' '-u' '-L' 'peacedesk-abababab' 'attach-session' '-t' '=7'"),
                                    (screen("4400.peacedesk-cdcdcdcd-3.", 3, of: tablet), "'/usr/bin/screen' '-U' '-x' '4400.peacedesk-cdcdcdcd-3.'")] {
            try await terminals.continueHere(terminal, in: folder)
            XCTAssertEqual(tools.scripts.last, "#!/bin/sh\n/bin/rm -f \"$0\"\nexec \(unset) \(command)\n")
        }
        XCTAssertEqual(tools.scripts.count, 2)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [], "用过就没了，不越积越多")
    }

    /// 接连挑两个时，「终端」可能刚启动，还没读到第一个。这时盖掉它，两个窗口接到的会是同一个终端。
    func testASecondPickWaitsUntilTheFirstHasBeenRead() async throws {
        let tools = Tools(.init(tmux: ["peacedesk-abababab": "1798266000 1\n1798266000 2\n"], isTerminalStarting: true)), terminals = terminals(tools), folder = folder, second = tmux(2, of: laptop)
        try await terminals.continueHere(tmux(1, of: laptop), in: folder)
        let picking = Task { try await terminals.continueHere(second, in: folder) }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(tools.scripts.count, 1)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), tools.scripts.first)
        try FileManager.default.removeItem(at: file)
        try await picking.value
        XCTAssertEqual(tools.scripts.map { $0.contains("'=2'") }, [false, true])
    }

    /// 上次的一直没人读，不能从此就打不开了。
    func testAFileNobodyReadDoesNotStandInTheWay() async throws {
        let tools = Tools(.init(tmux: ["peacedesk-abababab": "1798266000 1\n1798266000 2\n"], isTerminalStarting: true)), terminals = terminals(tools)
        try await terminals.continueHere(tmux(1, of: laptop), in: folder)
        for writtenAt in [Date.now.addingTimeInterval(-11), .now.addingTimeInterval(86_400)] {
            try FileManager.default.setAttributes([.modificationDate: writtenAt], ofItemAtPath: file.path)
            try await terminals.continueHere(tmux(2, of: laptop), in: folder)
        }
        XCTAssertEqual(tools.scripts.count, 3)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["terminal.command"])
    }

    /// 两边窗口不一样大时，按最后动过的那边算。只设这台设备自己的服务，不碰人自己的。
    func testTheWindowInUseDecidesTheSize() async throws {
        let tools = Tools(.init(tmux: ["peacedesk-abababab": "1798266000 7\n"], screens: ["4400.peacedesk-cdcdcdcd-3.\t(Attached)", "11.work\t(Attached)"])), terminals = terminals(tools)
        try await terminals.continueHere(tmux(7, of: laptop), in: folder)
        XCTAssertEqual(tools.calls.filter { $0.contains("window-size") }, [["/bin/ls", "-L", "peacedesk-abababab", "set-window-option", "-g", "window-size", "latest"]])
        XCTAssertEqual(tools.calls.filter { $0.contains("fit") }, [])
        // screen 要等这边接上了才能说，什么时候接上没法知道，所以说好几遍。
        try await terminals.continueHere(screen("4400.peacedesk-cdcdcdcd-3.", 3, of: tablet), in: folder)
        let fits = tools.calls.filter { $0.contains("fit") }
        XCTAssertGreaterThan(fits.count, 1)
        XCTAssertEqual(Set(fits), [["/usr/bin/screen", "-S", "4400.peacedesk-cdcdcdcd-3.", "-X", "fit"]])
        XCTAssertEqual(tools.calls.filter { $0.contains("window-size") }.count, 1)
    }

    /// 菜单上的可能是半分钟以前查的。已经没了就直说，不打开一个只有报错的窗口。
    func testATerminalThatIsGoneIsNotOpened() async {
        let tools = Tools(.init(tmux: ["peacedesk-abababab": "1798266000 1\n"], screens: ["4401.peacedesk-cdcdcdcd-3.\t(Detached)"]))
        // 第二个是同一个号，但早就换了一个。
        for terminal in [tmux(7, of: laptop), screen("4400.peacedesk-cdcdcdcd-3.", 3, of: tablet)] {
            do {
                try await terminals(tools).continueHere(terminal, in: folder)
                XCTFail("应该报错")
            } catch { XCTAssertEqual(error.localizedDescription, "那个终端找不到了，多半已经结束。") }
        }
        XCTAssertEqual(tools.scripts, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    /// 名字已经挑过一遍，到了命令里还要再加引号：万一哪天漏进来一个，也只是一个找不到的名字。
    func testWordsReachTheCommandExactlyAsTheyAre() async throws {
        let words = ["a b", "it's", "''", "\"x\"", "1;echo no", "第一行\n第二行", "$(echo no)", "`echo no`", "$HOME", "\\", "*", "~", "#", "&& echo no", "-n", "", " "]
        let result = try await RemoteLogin.runCommand("/bin/sh", ["-c", "for word in \(words.map(RunningTerminals.quoted).joined(separator: " ")); do printf '%s|' \"$word\"; done"])
        XCTAssertEqual(result.output, words.map { $0 + "|" }.joined())
    }
}

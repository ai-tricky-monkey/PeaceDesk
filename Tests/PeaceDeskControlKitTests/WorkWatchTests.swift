import AppKit
@testable import PeaceDeskControlKit
import Synchronization
import XCTest

/// 那台 Mac 上的活忙了一阵停下来，从字节一路走到通知。
///
/// ssh 是替身，打什么由测试说了算。钟自己拨，通知只记下来，不弹真的。
@MainActor final class WorkWatchTests: XCTestCase {
    private let desk = StandInNotifications(), clock = StandInClock()
    private lazy var notifications = RemoteNotifications(system: desk.system)
    private var folder = URL(fileURLWithPath: "/")
    private var agent: SSHAgent!
    private var pasteboard: NSPasteboard!
    private var terminals: [TerminalWindowController] = []
    /// 往里写一行，替身就打一行。
    private var mouth: FileHandle!
    private var lines = 0

    override func setUp() async throws {
        Offscreen.prepare()
        folder = FileManager.default.temporaryDirectory.appending(path: "peacedesk-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        agent = try SSHAgent(key: .temporary(), in: folder)
        pasteboard = NSPasteboard(name: .init("peacedesk-test-\(UUID().uuidString)"))
        let pipe = folder.appending(path: "mouth").path
        XCTAssertEqual(mkfifo(pipe, 0o600), 0)
        mouth = FileHandle(fileDescriptor: open(pipe, O_RDWR), closeOnDealloc: true)
        try TerminalStandIn.write("exec 3<\"$dir/mouth\"; echo ready; while read -r words <&3; do [ \"$words\" = bye ] && exit 255; printf '%b\\n' \"$words\"; done", for: agent)
    }

    override func tearDown() async throws {
        for terminal in terminals { terminal.close() }
        terminals = []
        agent.stop()
        pasteboard.releaseGlobally()
        try FileManager.default.removeItem(at: folder)
    }

    private func makeTerminal() -> TerminalWindowController {
        let terminal = TerminalWindowController(host: terminalDevice(0x0A), hostName: "书房的 Mac mini", agent: agent, sshPath: TerminalStandIn.path, pasteboard: pasteboard, clock: clock,
                                                allowsClipboardWrite: { false }, makeShell: { _ in try terminalShell() })
        terminal.onBell = { [notifications] terminal, words in notifications.terminalRang(terminal, saying: words()) }
        terminal.onStop = { [notifications] in notifications.terminalStopped($0) }
        terminals.append(terminal)
        return terminal
    }

    private func connect(_ terminal: TerminalWindowController) async {
        terminal.connection.connect()
        await expect("连上") { terminal.statusText == nil }
    }

    private func screen(_ terminal: TerminalWindowController) -> String { terminal.screen.visibleRowsText(0..<terminal.screen.terminalDimensions.rows).joined(separator: "\n") }

    /// 那边打出一行，等它显示出来。
    private func say(_ words: String = "", in terminal: TerminalWindowController) async throws {
        lines += 1
        let mark = "<\(lines)>"
        try mouth.write(contentsOf: Data("\(words)\(mark)\n".utf8))
        await expect("显示 \(mark)") { screen(terminal).contains(mark) }
    }

    /// 那边忙这么多秒，隔两三秒打一行。
    private func work(_ seconds: Double, in terminal: TerminalWindowController) async throws {
        for _ in 0..<Int(seconds / 2.5) {
            try await say(in: terminal)
            pass(2.5)
        }
    }

    private func pass(_ seconds: Double) {
        clock.advance(by: .seconds(seconds))
        desk.now += .seconds(seconds)
    }

    // MARK: 从字节到通知

    func testTheMacAndTheProgramAreNamed() async throws {
        let terminal = makeTerminal()
        await connect(terminal)
        try await work(40, in: terminal)
        XCTAssertEqual(desk.posted, [])
        pass(25)
        await expect("叫一声") { !desk.posted.isEmpty }
        XCTAssertEqual(desk.posted, [.init(id: RemoteNotifications.id(of: terminal), title: "书房的 Mac mini", body: "停下来了")])
        try await say("\\033]2;make test\\007", in: terminal)
        try await work(40, in: terminal)
        pass(25)
        await expect("又一声") { desk.posted.count == 2 }
        XCTAssertEqual(desk.posted.last?.body, "停下来了 · make test")
        XCTAssertEqual(desk.center.count, 1, "同一个终端，新的顶掉旧的")
    }

    /// 人敲过键就从头数起。终端自己回答那边的问话，不是人敲的。
    func testOnlyThePersonsKeysStartItOver() async throws {
        let terminal = makeTerminal()
        await connect(terminal)
        try await work(20, in: terminal)
        // 问光标在哪、问是什么终端、要知道有没有焦点。
        try await say("\\033[6n\\033[c\\033[?1004h", in: terminal)
        await expect("答了三样") { screen(terminal).components(separatedBy: "^[[").count > 3 }
        try await work(20, in: terminal)
        pass(25)
        await expect("叫一声") { desk.posted.count == 1 }

        try await work(20, in: terminal)
        terminal.screen.send(txt: "x")
        try await work(20, in: terminal)
        pass(30)
        try await work(40, in: terminal)
        XCTAssertEqual(desk.posted.count, 1, "人敲过键，前后都不够久")
        pass(25)
        await expect("又一声") { desk.posted.count == 2 }
    }

    /// 在 tmux 里翻前面的输出，每翻一下那边都重画一屏，那不是在忙。翻上去以后里面出的传不过来，也不是停了。
    func testLookingBackInTmuxStartsItOver() async throws {
        let terminal = makeTerminal()
        await connect(terminal)
        try await say("\\033[?1049h\\033]7272;tmux\\007", in: terminal)
        await expect("知道是 tmux") { terminal.screen.isInTmux }
        try await work(40, in: terminal)
        try terminal.swipe(3)
        pass(30)
        try await work(40, in: terminal)
        XCTAssertEqual(desk.posted, [])
        pass(25)
        await expect("叫一声") { desk.posted.count == 1 }
    }

    func testDisconnectingStartsItOver() async throws {
        let terminal = makeTerminal()
        await connect(terminal)
        try await work(40, in: terminal)
        try mouth.write(contentsOf: Data("bye\n".utf8))
        await expect("断开了") { terminal.statusText != nil }
        pass(60)
        await expect("自己又连上", within: 20) { terminal.statusText == nil }
        try await work(20, in: terminal)
        pass(30)
        try await work(40, in: terminal)
        XCTAssertEqual(desk.posted, [])
        pass(25)
        await expect("叫一声") { desk.posted.count == 1 }
    }

    /// 窗口关了就不叫，也没有人还在等它停。
    func testClosingTheWindowEndsTheWatch() async throws {
        weak var watch: WorkWatch?
        do {
            let terminal = makeTerminal()
            await connect(terminal)
            try await work(40, in: terminal)
            watch = terminal.work
            terminal.close()
            pass(60)
            await pause(50)
            XCTAssertEqual(desk.posted, [])
            terminals = []
        }
        await expect("不等了") { watch == nil }
    }

    func testRedrawingForANewSizeDoesNotPutItOff() async throws {
        let terminal = makeTerminal()
        await connect(terminal)
        try await work(40, in: terminal)
        pass(10)
        let columns = terminal.screen.terminalDimensions.cols
        terminal.window?.setContentSize(NSSize(width: 500, height: 300))
        terminal.window?.layoutIfNeeded()
        await expect("窄了") { terminal.screen.terminalDimensions.cols < columns }
        try await say(String(repeating: "重画", count: 500), in: terminal)
        pass(11)
        await expect("叫一声") { desk.posted.count == 1 }
    }

    /// ⌘T 开出来的标签页也一样。
    func testNewTabsAreWatchedToo() async throws {
        let tab = makeTerminal().makeTab()
        terminals.append(tab)
        await connect(tab)
        try await work(40, in: tab)
        pass(25)
        await expect("叫一声") { desk.posted.map(\.id) == [RemoteNotifications.id(of: tab)] }
    }

    // MARK: 人知不知道

    func testSomeoneWhoSawItStopIsNotTold() async throws {
        let terminal = makeTerminal()
        await connect(terminal)
        try await work(20, in: terminal)
        terminal.window?.resignMain()
        try await work(20, in: terminal)
        pass(25)
        await expect("看了一半就走开的，要叫") { desk.posted.count == 1 }

        try await work(40, in: terminal)
        // 看着它停下来，过了几秒才走开。
        pass(4)
        terminal.window?.resignMain()
        pass(25)
        try await work(40, in: terminal)
        XCTAssertEqual(desk.posted.count, 1)
        // 一直看着的也不叫。
        (desk.isAppInFront, desk.currentWindow) = (true, terminal.window)
        pass(25)
        try await work(20, in: terminal)
        XCTAssertEqual(desk.posted.count, 1)
        desk.isAppInFront = false
        try await work(20, in: terminal)
        pass(25)
        await expect("现在没在看了") { desk.posted.count == 2 }
    }

    /// 响铃已经叫过他，停下来时不再说一遍。关着「终端响铃时通知我」的，响了他也不知道，还是要说。
    func testABellIsNotFollowedByTheSameNews() async throws {
        let terminal = makeTerminal()
        await connect(terminal)
        try await work(40, in: terminal)
        try await say("\\033]9;编译好了\\007", in: terminal)
        await expect("程序自己说了") { desk.posted.map(\.body) == ["编译好了"] }
        pass(25)
        try await work(40, in: terminal)
        XCTAssertEqual(desk.posted.count, 1)
        notifications.choices.whenTerminalRings = false
        try await say("\\033]9;又编译好了\\007", in: terminal)
        pass(25)
        await expect("停下来了") { desk.posted.map(\.body) == ["编译好了", "停下来了"] }
    }

    func testTheSwitchTurnsItOffWhileItIsBeingAwaited() async throws {
        let terminal = makeTerminal()
        await connect(terminal)
        try await work(40, in: terminal)
        notifications.choices.whenTerminalStops = false
        pass(25)
        try await work(20, in: terminal)
        notifications.choices.whenTerminalStops = true
        try await work(20, in: terminal)
        XCTAssertEqual(desk.posted, [])
        pass(25)
        await expect("又打开了") { desk.posted.count == 1 }
    }

    // MARK: 快不快

    /// 刷屏时一秒能来几万次，都在读取线程上。算的是这个线程真正用掉的时间，别的程序忙不忙都一样。
    func testCountingIsCheap() {
        let watch = WorkWatch(clock: SuspendingClock()), begun = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        for _ in 0..<100_000 { watch.received(4_096) }
        let spent = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - begun
        XCTAssertLessThan(spent, 1_000_000_000, "十万次用了 \(spent / 1_000_000) 毫秒")
    }
}

/// 自己拨的钟。睡着的等到拨过去才醒；没有人拨的，测试完了也不能一直睡下去。
private final class StandInClock: Clock {
    private let time = Mutex(SuspendingClock.now)

    var now: SuspendingClock.Instant { time.withLock(\.self) }
    var minimumResolution: Duration { .zero }

    func advance(by step: Duration) { time.withLock { $0 += step } }

    func sleep(until deadline: SuspendingClock.Instant, tolerance: Duration?) async throws {
        let patience = ContinuousClock.now + .seconds(30)
        while now < deadline, .now < patience { try await Task.sleep(for: .milliseconds(2)) }
    }
}

import XCTest
@testable import PeaceDeskControlKit

/// 什么算忙了一阵又停下来。只喂时刻和字节数，不碰界面、线程和真的时间。
///
/// 状态栏的字节数和间隔，照真的 tmux 3.5 量出来的写。
final class WorkStoppedDetectorTests: XCTestCase {
    private var detector = WorkStoppedDetector()
    /// 从打开终端起过了多少个 0.1 秒。
    private var ticks = 0
    private var now: Duration { .milliseconds(100 * ticks) }
    /// 什么时候再去看它停了没有。没忙够的时候不用看。
    private var nextLook: Duration?
    /// 是什么时候说「停下来了」的。
    private var stops: [Duration] = []
    /// 一直都在自己刷新的状态栏，每一格来多少字节。
    private var statusBar: (_ tick: Int) -> Int = { _ in 0 }

    /// 过这么多秒。`output` 说每一格来多少字节。
    private func pass(_ seconds: Double, _ output: (_ tick: Int) -> Int = { _ in 0 }) {
        for tick in 0..<Int((seconds * 10).rounded()) {
            if let nextLook, nextLook <= now { look() }
            let bytes = output(tick) + statusBar(ticks)
            if bytes > 0, detector.received(bytes, at: now) { nextLook = now }
            ticks += 1
        }
    }

    private func look() {
        guard let left = detector.timeUntilStopped(at: now) else { return nextLook = nil }
        nextLook = left > .zero ? now + left : nil
        if left <= .zero { stops.append(now) }
    }

    /// 转着圈的动画，AI 编程助手干活时都有。
    private let spinner: (Int) -> Int = { _ in 18 }

    /// 隔这么久打一行。
    private func line(every seconds: Double, bytes: Int = 60) -> (Int) -> Int { { $0 % Int((seconds * 10).rounded()) == 0 ? bytes : 0 } }

    // MARK: 叫

    func testWorkThatGoesQuietIsAnnouncedOnce() {
        pass(40, spinner)
        let end = now
        pass(300)
        XCTAssertEqual(stops.count, 1)
        XCTAssertLessThanOrEqual((stops.first ?? .zero) - end, .seconds(25), "停了二十来秒就该说")
        // 又忙一小会儿，不够第二次。
        pass(20, spinner)
        pass(300)
        XCTAssertEqual(stops.count, 1)
        pass(40, spinner)
        pass(60)
        XCTAssertEqual(stops.count, 2)
    }

    func testShortCommandsAreNotAnnounced() {
        for _ in 0..<20 {
            pass(28, spinner)
            pass(60)
        }
        // 一下子打出很多，也还是一下子。
        pass(3) { _ in 60_000 }
        pass(60)
        XCTAssertEqual(stops, [])
    }

    /// 编译、跑测试都是一阵一阵的。
    func testPausesDoNotEndTheWork() {
        for _ in 0..<5 {
            pass(8, spinner)
            pass(8)
        }
        XCTAssertEqual(stops, [])
        pass(60)
        XCTAssertEqual(stops.count, 1)
        pass(40, line(every: 2.5))
        pass(60)
        XCTAssertEqual(stops.count, 2, "两三秒一行，也是一直在忙")
        // 歇了一会儿又打出结果，只说一次。
        for result in [40, 6_000] {
            let before = stops.count
            pass(60, spinner)
            pass(12)
            pass(0.1) { _ in result }
            pass(60)
            XCTAssertEqual(stops.count, before + 1, "\(result) 字节的结果")
        }
    }

    // MARK: 不像在忙的

    /// 隔几秒刷一次，刷完一秒多，量 CPU 的命令出了结果再补一下。
    private func bar(every seconds: Int, bytes: Int, isTwice: Bool) -> (Int) -> Int {
        { [0, isTwice ? 13 : 0].contains($0 % (seconds * 10)) ? bytes : 0 }
    }

    func testStatusBarsAreNotWork() {
        for (seconds, bytes, isTwice) in [(60, 165, false), (15, 165, false), (15, 624, true), (10, 624, true), (5, 1_061, false), (5, 624, true)] {
            (detector, nextLook, stops) = (.init(), nil, [])
            statusBar = bar(every: seconds, bytes: bytes, isTwice: isTwice)
            pass(3_600)
            XCTAssertEqual(stops, [], "\(seconds) 秒一刷，闲着一小时")
            pass(43, spinner)
            let end = now
            pass(300)
            XCTAssertEqual(stops.count, 1, "\(seconds) 秒一刷，忙完")
            XCTAssertLessThanOrEqual((stops.first ?? .zero) - end, .seconds(35), "\(seconds) 秒一刷，不能一直等下去")
        }
    }

    /// 几个命令各有各的快慢，值有时变有时不变，看上去毫无规律。
    func testAnIrregularStatusBarOnAnIdleTerminalIsNeverAnnounced() {
        statusBar = { tick in
            let (round, phase) = tick.quotientAndRemainder(dividingBy: 50)
            return [0: round % 3 == 0, 4: round * 7 % 5 < 2, 13: round * 11 % 7 < 5][phase] == true ? 300 : 0
        }
        pass(4 * 3_600)
        XCTAssertEqual(stops, [])
    }

    /// 前面忙过一阵，后面几个大文件编得慢，隔几秒才打一行：还没停。
    func testSlowOutputAfterAWhileIsNotAStop() {
        pass(40, spinner)
        for _ in 0..<4 {
            for gap in [3.4, 6.1, 4.2, 7.3, 3.8, 5.6, 6.9, 4.4] {
                pass(gap)
                pass(0.1) { _ in 60 }
            }
        }
        XCTAssertEqual(stops, [])
        // 隔得再久，一次打出一大段的，也不是状态栏。
        for _ in 0..<8 {
            pass(18)
            pass(0.1) { _ in 5_000 }
        }
        XCTAssertEqual(stops, [])
        pass(60)
        XCTAssertEqual(stops.count, 1)
    }

    /// `top`、开着动画的程序一直在画。
    func testProgramsThatNeverStopDrawingAreNotAnnounced() {
        for output in [line(every: 1.2, bytes: 5_000), spinner] {
            pass(3_600, output)
            // 人按 q 退出，只剩下提示符。
            detector.startOver()
            pass(0.1) { _ in 40 }
            pass(60)
        }
        XCTAssertEqual(stops, [])
    }

    // MARK: 人和窗口引起的

    /// 人敲一下，回显一点。`pause` 是两下之间。
    private func type(_ keys: Int, every pause: Double = 0.3, echo: Int = 30) {
        for _ in 0..<keys {
            detector.startOver()
            pass(0.1) { _ in echo }
            pass(pause - 0.1)
        }
    }

    /// 打字的回显、翻历史、在编辑器里改东西，多久都不算忙。从最后一下重新数起。
    func testWhatThePersonTypesIsNotWork() {
        type(400)
        type(400, echo: 3_000)
        pass(20, spinner)
        pass(60)
        XCTAssertEqual(stops, [])
        pass(20, spinner)
        type(1)
        pass(20, spinner)
        pass(60)
        XCTAssertEqual(stops, [], "一条接一条的短命令，加起来再久也是短命令")
        type(1)
        pass(40, spinner)
        pass(60)
        XCTAssertEqual(stops.count, 1)
    }

    /// 拖着窗口的边改大小，那边一遍遍地重画整屏。
    func testRedrawingForANewSizeIsNotWork() {
        pass(60) { _ in
            detector.willRedraw(at: now)
            return 12_000
        }
        pass(60)
        XCTAssertEqual(stops, [])

        pass(40, spinner)
        let end = now
        pass(15)
        detector.willRedraw(at: now)
        pass(1.2) { [1, 11].contains($0) ? 12_000 : 0 }
        pass(60)
        XCTAssertEqual(stops.count, 1)
        XCTAssertLessThanOrEqual((stops.first ?? .zero) - end, .seconds(25), "安静不能被它打断")
    }

    /// 接上旧会话时的整屏重画，画完就没了。
    func testRedrawingAfterConnectingIsNotWork() {
        for _ in 0..<30 {
            detector.startOver()
            pass(1.5) { _ in 2_000 }
            pass(30)
        }
        XCTAssertEqual(stops, [])
    }

    /// 断网也是没动静。ssh 过 20 秒才发现、再过半秒退出，在那之前不能说停下来了。
    func testALostConnectionIsNotAStop() {
        pass(40, spinner)
        pass(20.6)
        detector.startOver()
        pass(60)
        XCTAssertEqual(stops, [])
    }

    // MARK: 人已经知道的

    func testWhatThePersonAlreadyKnowsIsNotAnnounced() {
        statusBar = bar(every: 15, bytes: 624, isTwice: true)
        // 响完铃才打出提示符；停了一会儿才响，后面还有状态栏在刷。
        for silence in [0, 6.0] {
            pass(40, spinner)
            pass(silence)
            detector.personKnows(at: now)
            pass(0.3) { $0 == 2 ? 60 : 0 }
            pass(60)
        }
        XCTAssertEqual(stops, [])
        // 半路上响的不算，后来又忙了好一阵。
        pass(20, spinner)
        detector.personKnows(at: now)
        pass(20, spinner)
        pass(60)
        XCTAssertEqual(stops.count, 1)
    }
}

import PeaceDeskCore
import PeaceDeskLink
import PeaceDeskMedia
import Synchronization
import XCTest
@testable import PeaceDeskHostKit

/// 一台假的 Mac：有哪些屏、屏上是什么、每条流怎么表现，都由测试决定。时间也是假的，由测试往前拨。
private final class FakeMac: DisplayListing, Sendable {
    enum Output: Equatable {
        case state(CaptureState)
        /// 画面内容用一个灰度表示。
        case picture(UInt8)
    }

    /// 单独截图时会怎样。
    enum Screenshots: Equatable {
        case normal
        /// 总和流里的不一样。
        case showing(UInt8)
        case failing
        case hanging
    }

    /// `@unchecked Sendable`：只看它还在不在，不碰内容。
    struct Picture: @unchecked Sendable { weak var pixels: CVPixelBuffer? }

    struct State {
        /// 从比任何一台 Mac 开机都久的时刻起。真假两个时钟哪里混着用了，马上就会倒挂崩掉，不会只在刚开机时才露出来。
        var now: UInt64 = 1 << 50
        var isRealTime = false
        var displays = [FakeMac.display(1)]
        var content: UInt8 = 10
        var screenshots = Screenshots.normal
        var streams: [FakeStream] = []
        var outputs: [Output] = []
        var lastPicture = Picture()
        var wakes = 0, listings = 0, questions = 0
        var isPermitted = true
        var notify: (@Sendable () -> Void)?
        /// 新开的流怎么表现，默认是立刻给出当前画面。
        var onOpen: @Sendable (FakeStream) -> Void = { $0.show() }
        var onWake: @Sendable (FakeMac) -> Void = { _ in }
    }

    let state = Mutex(State())
    var now: UInt64 { state.withLock { $0.isRealTime ? LinkClock.now() : $0.now } }

    static func display(_ id: UInt32, width: Int = 1_920, height: Int = 1_080) -> DisplayInfo {
        DisplayInfo(id: id, name: "屏 \(id)", width: width, height: height, refreshRate: 60, scale: 1, isMain: id == 1, isVirtual: false, supportsHDR: true)
    }

    static func picture(_ gray: UInt8, at time: UInt64 = 0) -> VideoFrame {
        var pixels: CVPixelBuffer?
        CVPixelBufferCreate(nil, 96, 54, PictureColor.standard.pixelFormat, nil, &pixels)
        CVPixelBufferLockBaseAddress(pixels!, [])
        memset(CVPixelBufferGetBaseAddressOfPlane(pixels!, 0), Int32(gray), CVPixelBufferGetBytesPerRowOfPlane(pixels!, 0) * 54)
        CVPixelBufferUnlockBaseAddress(pixels!, [])
        return VideoFrame(pixels: pixels!, capturedAt: time)
    }

    func displays() -> [DisplayInfo] { state.withLock { $0.displays } }
    func start(onChange: @escaping @Sendable () -> Void) { state.withLock { $0.listings += 1 } }
    func stop() { state.withLock { $0.listings += 1 } }

    var system: ScreenCapture.System {
        ScreenCapture.System(
            now: { self.now },
            open: { display, settings, excluded, queue, onEvent in
                let stream = FakeStream(mac: self, display: display, settings: settings, excluded: excluded(), queue: queue, onEvent: onEvent)
                self.state.withLock {
                    $0.streams.append(stream)
                    return $0.onOpen
                }(stream)
                return stream
            },
            observeChanges: { notify in
                self.state.withLock { $0.notify = notify }
                return { self.state.withLock { $0.notify = nil } }
            },
            isPermitted: { self.state.withLock { $0.isPermitted } },
            askForContent: { self.state.withLock { $0.questions += 1 } }
        )
    }

    func screenCapture(exclusion: CaptureExclusion = CaptureExclusion()) -> ScreenCapture {
        ScreenCapture(displays: self, exclusion: exclusion, wakeDisplay: {
            self.state.withLock {
                $0.wakes += 1
                return $0.onWake
            }(self)
        }, onFrame: { frame in
            CVPixelBufferLockBaseAddress(frame.pixels, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(frame.pixels, .readOnly) }
            let gray = CVPixelBufferGetBaseAddressOfPlane(frame.pixels, 0)!.load(as: UInt8.self)
            let picture = Picture(pixels: frame.pixels)
            self.state.withLock {
                $0.outputs.append(.picture(gray))
                $0.lastPicture = picture
            }
        }, onState: { new in self.state.withLock { $0.outputs.append(.state(new)) } }, system: system)
    }

    var streams: [FakeStream] { state.withLock { $0.streams } }
    var outputs: [Output] { state.withLock { $0.outputs } }
    var states: [CaptureState] { outputs.compactMap { if case .state(let state) = $0 { state } else { nil } } }
    var pictures: [UInt8] { outputs.compactMap { if case .picture(let gray) = $0 { gray } else { nil } } }

    /// 屏上换了内容，好好工作的流会给出新的一帧。
    func show(_ content: UInt8) {
        state.withLock {
            $0.content = content
            return $0.streams
        }.forEach { if !$0.isFrozen { $0.show() } }
    }

    func set<Value>(_ path: WritableKeyPath<State, Value> & Sendable, _ value: sending Value) { state.withLock { $0[keyPath: path] = value } }
    func change() { state.withLock { $0.notify }?() }

    /// 拨动时钟，每次 50 ms，到了它定的时刻才叫它。队列上排着的事也会一起做完。
    func run(_ capture: ScreenCapture, for seconds: Double, until isDone: () -> Bool = { false }) {
        for _ in 0..<Int((seconds * 20).rounded(.up)) {
            let now = state.withLock {
                $0.now += 50_000
                return $0.now
            }
            capture.queue.sync { if let alarm = capture.alarm, let at = alarm.at, now >= at { alarm.fire() } }
            if isDone() { return }
        }
        capture.queue.sync {}
    }
}

/// 一条假的流。`close` 只是记一笔：真的流停得很慢甚至停不下来，之后还会接着来画面。
private final class FakeStream: ScreenStream {
    struct State {
        var settings: CaptureSettings
        var isClosed = false, isFrozen = false
        var updates: [@Sendable (Bool) -> Void] = []
        var answersUpdates = true
        var excluded: Set<CGWindowID>
        var exclusions: [@Sendable (Bool) -> Void] = []
        /// nil 是一直不应答。
        var answerToExclusions: Bool? = true
    }

    let mac: FakeMac
    let display: UInt32
    let opened: CaptureSettings
    let state: Mutex<State>
    private let queue: DispatchQueue
    private let onEvent: @Sendable (ScreenStreamEvent) -> Void

    init(mac: FakeMac, display: UInt32, settings: CaptureSettings, excluded: Set<CGWindowID>, queue: DispatchQueue, onEvent: @escaping @Sendable (ScreenStreamEvent) -> Void) {
        self.mac = mac
        self.display = display
        opened = settings
        state = Mutex(State(settings: settings, excluded: excluded))
        self.queue = queue
        self.onEvent = onEvent
    }

    var settings: CaptureSettings { state.withLock { $0.settings } }
    var isClosed: Bool { state.withLock { $0.isClosed } }
    /// 画面里没有这些窗口。
    var excluded: Set<CGWindowID> { state.withLock { $0.excluded } }
    /// 不报错，也不再给新画面。
    var isFrozen: Bool {
        get { state.withLock { $0.isFrozen } }
        set { state.withLock { $0.isFrozen = newValue } }
    }

    func show() { emit(mac.state.withLock { $0.content }) }

    func emit(_ gray: UInt8) {
        let frame = FakeMac.picture(gray, at: mac.now)
        queue.async { self.onEvent(.frame(frame)) }
    }

    func fail(_ failure: CaptureFailure) { queue.async { self.onEvent(.failed(failure)) } }

    func update(_ settings: CaptureSettings, _ completion: @escaping @Sendable (Bool) -> Void) {
        let answers = state.withLock {
            $0.settings = settings
            $0.updates.append(completion)
            return $0.answersUpdates
        }
        if answers { completion(true) }
    }

    func exclude(_ windows: Set<CGWindowID>, _ completion: @escaping @Sendable (Bool) -> Void) {
        let answer = state.withLock {
            $0.exclusions.append(completion)
            if $0.answerToExclusions == true { $0.excluded = windows }
            return $0.answerToExclusions
        }
        if let answer { completion(answer) }
    }

    func takePicture(_ settings: CaptureSettings, _ completion: @escaping @Sendable (VideoFrame?) -> Void) {
        let (content, screenshots) = mac.state.withLock { ($0.content, $0.screenshots) }
        switch screenshots {
        case .normal: completion(FakeMac.picture(content))
        case .showing(let gray): completion(FakeMac.picture(gray))
        case .failing: completion(nil)
        case .hanging: break
        }
    }

    func close() { state.withLock { $0.isClosed = true } }
}

final class CaptureScreenTests: XCTestCase {
    private let mac = FakeMac()
    private lazy var capture = mac.screenCapture()
    private let target = CaptureTarget(display: 1, framesPerSecond: 60)

    private func start() {
        capture.capture(target)
        mac.run(capture, for: 0.1)
        XCTAssertEqual(mac.outputs, [.state(.recovering), .state(.running), .picture(10)])
    }

    /// 后台线程上做的事（点亮屏幕）没有别的办法等。
    private func eventually(_ message: String, _ isTrue: () -> Bool) {
        let deadline = Date.now + 5
        while !isTrue() {
            guard Date.now < deadline else { return XCTFail(message) }
            usleep(1_000)
        }
    }

    // MARK: 基本

    func testReportsRunningRightBeforeTheFirstPicture() {
        start()
        mac.show(20)
        mac.run(capture, for: 0.1)
        XCTAssertEqual(mac.outputs.suffix(1), [.picture(20)])
        XCTAssertEqual(mac.state.withLock { $0.listings }, 0, "显示器列表的回调是会话在用的，不能抢")
    }

    func testRepeatingTheSameTargetIsHarmless() {
        start()
        for _ in 0..<5 { capture.capture(target) }
        mac.run(capture, for: 1)
        XCTAssertEqual(mac.streams.count, 1)
        XCTAssertEqual(mac.states, [.recovering, .running])
    }

    func testStopClosesTheStreamAndStaysQuiet() {
        start()
        capture.stop()
        mac.run(capture, for: 0.1)
        XCTAssertTrue(mac.streams[0].isClosed)
        mac.streams[0].show()
        mac.streams[0].fail(.other)
        mac.change()
        mac.run(capture, for: 20)
        XCTAssertEqual(mac.streams.count, 1)
        XCTAssertEqual(mac.outputs, [.state(.recovering), .state(.running), .picture(10)])

        capture.rebuild()
        mac.run(capture, for: 1)
        XCTAssertEqual(mac.streams.count, 1, "没有人在看，重建没有意义")
        capture.capture(target)
        mac.run(capture, for: 1)
        XCTAssertEqual(mac.outputs.suffix(3), [.state(.recovering), .state(.running), .picture(10)])
    }

    /// 系统总共只给几张缓冲，停了就不该再压着。刚怀疑流停住、把它丢掉的时候最容易漏。
    func testStopLetsGoOfEveryPicture() {
        start()
        mac.streams[0].isFrozen = true
        mac.set(\.onOpen) { _ in }
        mac.show(200)
        mac.run(capture, for: 7)
        XCTAssertEqual(mac.states.last, .recovering)
        capture.stop()
        mac.run(capture, for: 0.05)
        XCTAssertNil(mac.state.withLock { $0.lastPicture }.pixels)
    }

    func testReleasingItClosesTheStreamAndStopsListening() {
        var capture: ScreenCapture? = mac.screenCapture()
        capture?.capture(target)
        mac.run(capture!, for: 0.1)
        weak let released = capture
        capture = nil
        eventually("没有释放") { released == nil }
        XCTAssertTrue(mac.streams[0].isClosed)
        XCTAssertNil(mac.state.withLock { $0.notify })
    }

    /// 系统卡住的时候，会话那边的线程不能跟着卡住。
    func testCallersNeverWait() {
        let gate = DispatchSemaphore(value: 0), returned = expectation(description: "调用都返回了")
        mac.set(\.onOpen) { stream in
            gate.wait()
            stream.show()
        }
        let capture = capture, target = target
        Thread.detachNewThread {
            capture.capture(target)
            capture.rebuild()
            capture.capture(CaptureTarget(display: 2, framesPerSecond: 60))
            capture.stop()
            returned.fulfill()
        }
        wait(for: [returned], timeout: 5)
        for _ in 0..<3 { gate.signal() }
        capture.queue.sync {}
        XCTAssertTrue(mac.streams.allSatisfy(\.isClosed))
    }

    // MARK: 尺寸、帧率、光标

    func testResizingChangesTheStreamInPlace() {
        start()
        capture.capture(CaptureTarget(display: 1, maxWidth: 1_280, framesPerSecond: 120, drawsCursor: true))
        mac.run(capture, for: 0.1)
        XCTAssertEqual(mac.streams.count, 1)
        XCTAssertEqual([mac.streams[0].settings.width, mac.streams[0].settings.height], [1_280, 720])
        XCTAssertTrue(mac.streams[0].settings.drawsCursor)
        XCTAssertEqual(mac.states, [.recovering, .running], "画面不中断")
    }

    func testChangesDuringAnUpdateEndWithTheLastOne() {
        start()
        mac.streams[0].state.withLock { $0.answersUpdates = false }
        for width in [1_600, 1_280, 960] { capture.capture(CaptureTarget(display: 1, maxWidth: width, framesPerSecond: 60)) }
        mac.run(capture, for: 0.1)
        XCTAssertEqual(mac.streams[0].settings.width, 1_600, "上一次还没改完，不能叠着改")
        for _ in 0..<2 {
            mac.streams[0].state.withLock { $0.updates.last }?(true)
            mac.run(capture, for: 0.1)
        }
        XCTAssertEqual(mac.streams[0].settings.width, 960)
        XCTAssertEqual(mac.streams[0].state.withLock { $0.updates.count }, 2)
    }

    func testChangeBeforeTheFirstPictureIsAppliedAfterIt() {
        mac.set(\.onOpen) { _ in }
        capture.capture(target)
        capture.capture(CaptureTarget(display: 1, maxWidth: 1_280, framesPerSecond: 60))
        mac.run(capture, for: 0.1)
        XCTAssertEqual(mac.streams.count, 1)
        XCTAssertEqual(mac.streams[0].settings.width, 1_920)
        mac.streams[0].show()
        mac.run(capture, for: 0.1)
        XCTAssertEqual(mac.streams[0].settings.width, 1_280)
    }

    func testFailedOrUnansweredUpdateRebuildsWithTheNewSize() {
        for isAnswered in [true, false] {
            let mac = FakeMac(), capture = mac.screenCapture()
            capture.capture(target)
            mac.run(capture, for: 0.1)
            mac.streams[0].state.withLock { $0.answersUpdates = false }
            capture.capture(CaptureTarget(display: 1, maxWidth: 1_280, framesPerSecond: 60))
            mac.run(capture, for: 0.1)
            if isAnswered { mac.streams[0].state.withLock { $0.updates.last }?(false) }
            mac.run(capture, for: 4)
            XCTAssertEqual(mac.streams.count, 2)
            XCTAssertTrue(mac.streams[0].isClosed)
            XCTAssertEqual(mac.streams.last?.opened.width, 1_280)
            XCTAssertEqual(mac.states, [.recovering, .running, .recovering, .running])

            // 重建后还是原来的画面，但这次不是冤枉它停住了，不能因此查得更松。
            mac.streams.last?.isFrozen = true
            mac.show(200)
            mac.run(capture, for: 7) { mac.pictures.last == 200 }
            XCTAssertEqual(mac.pictures.last, 200)
        }
    }

    // MARK: 切换和旧流

    /// 真的流停得很慢，甚至永远停不下来，换屏不能等它。
    func testSwitchingDisplaysDoesNotWaitForTheOldStream() {
        mac.state.withLock { $0.displays.append(FakeMac.display(2)) }
        start()
        capture.capture(CaptureTarget(display: 2, framesPerSecond: 60))
        mac.run(capture, for: 0.1)
        XCTAssertEqual(mac.streams.map(\.display), [1, 2])
        XCTAssertEqual(mac.outputs.suffix(3), [.state(.recovering), .state(.running), .picture(10)])
    }

    func testLateMessagesFromTheOldStreamAreDropped() {
        start()
        let old = mac.streams[0]
        old.state.withLock { $0.answersUpdates = false }
        capture.capture(CaptureTarget(display: 1, maxWidth: 1_280, framesPerSecond: 60))
        mac.run(capture, for: 0.1)

        // 新的流还没出画面，旧流的画面更不能冒充。
        mac.set(\.onOpen) { _ in }
        capture.rebuild()
        old.emit(99)
        mac.run(capture, for: 0.1)
        old.emit(99)
        mac.run(capture, for: 0.1)
        XCTAssertEqual(mac.states.last, .recovering)

        mac.streams[1].emit(30)
        old.emit(99)
        old.fail(.denied)
        old.state.withLock { $0.updates.last }?(false)
        mac.run(capture, for: 0.1)
        XCTAssertEqual(mac.pictures, [10, 30])
        XCTAssertEqual(mac.states.last, .running)
        XCTAssertEqual(mac.streams.count, 2)
    }

    // MARK: 断了以后

    func testEnvironmentChangeReplacesAStreamThatLooksFine() {
        start()
        mac.change()
        mac.run(capture, for: 0.05)
        XCTAssertEqual(mac.states.last, .recovering, "旧画面立刻作废")
        XCTAssertTrue(mac.streams[0].isClosed)
        mac.run(capture, for: 0.5)
        XCTAssertEqual(mac.streams.count, 2)
        XCTAssertEqual(mac.states.last, .running)
    }

    /// A8：采集源不报错，也不再给新画面。
    func testSilentlyFrozenStreamRecoversWithinTenSeconds() {
        start()
        let begin = mac.state.withLock { $0.now }
        mac.streams[0].isFrozen = true
        mac.show(200)
        mac.run(capture, for: 10) { mac.pictures.last == 200 }
        XCTAssertEqual(mac.pictures.last, 200)
        XCTAssertLessThan(mac.state.withLock { $0.now } - begin, 6_200_000, "5 秒查一次，截图不一样再等 0.5 秒，然后马上重建")
        XCTAssertEqual(mac.states, [.recovering, .running, .recovering, .running])
        XCTAssertTrue(mac.streams[0].isClosed)
    }

    func testFrozenStreamRecoversWithinTenSecondsEvenIfScreenshotsAreBrokenToo() {
        for screenshots in [.failing, .hanging] as [FakeMac.Screenshots] {
            let mac = FakeMac(), capture = mac.screenCapture()
            capture.capture(target)
            mac.run(capture, for: 0.1)
            mac.streams[0].isFrozen = true
            mac.set(\.screenshots, screenshots)
            mac.show(200)
            mac.run(capture, for: 10) { mac.pictures.last == 200 }
            XCTAssertEqual(mac.pictures.last, 200)
        }
    }

    func testStillScreenIsLeftAlone() {
        start()
        mac.run(capture, for: 600)
        XCTAssertEqual(mac.streams.count, 1)
        XCTAssertEqual(mac.outputs.count, 3)
    }

    /// 截图和流天生有差别时，屏幕静止十分钟里不能反复打断，更不能说成坏了。
    func testScreenshotsThatAlwaysDifferSeldomInterrupt() {
        start()
        for screenshots in [.showing(250), .failing, .hanging] as [FakeMac.Screenshots] {
            let before = mac.streams.count
            mac.change()
            mac.set(\.screenshots, screenshots)
            mac.run(capture, for: 600)
            XCTAssertLessThanOrEqual(mac.streams.count - before, 9, "\(screenshots)")
            XCTAssertFalse(mac.states.contains(.failed(.captureFailed)))
            XCTAssertEqual(mac.states.last, .running)
        }
    }

    func testWaitsForADisplayThenRecovers() {
        mac.set(\.displays, [])
        capture.capture(target)
        mac.run(capture, for: 0.5)
        eventually("没有去点亮屏幕") { mac.state.withLock { $0.wakes } == 1 }
        XCTAssertEqual(mac.states, [.recovering])
        XCTAssertTrue(mac.streams.isEmpty, "列不出来就不去打扰系统")
        mac.run(capture, for: 3)
        XCTAssertEqual(mac.states, [.recovering, .failed(.noDisplay)])

        mac.run(capture, for: 60)
        XCTAssertEqual(mac.state.withLock { $0.wakes }, 1)
        mac.set(\.displays, [FakeMac.display(1)])
        mac.run(capture, for: 2)
        XCTAssertEqual(mac.outputs.suffix(2), [.state(.running), .picture(10)])
    }

    func testWakingTheDisplayBringsThePictureBack() {
        start()
        mac.set(\.displays, [])
        mac.set(\.onWake) { mac in mac.set(\.displays, [FakeMac.display(1)]) }
        mac.streams[0].fail(.noDisplay)
        mac.run(capture, for: 0.05)
        eventually("没有去点亮屏幕") { mac.state.withLock { $0.wakes } == 1 }
        mac.run(capture, for: 1)
        XCTAssertEqual(mac.states, [.recovering, .running, .recovering, .running])
    }

    /// 屏都熄着的时候一块也列不出来，调用方说不出要哪一块。
    func testDisplayZeroMeansTheMainDisplay() {
        mac.set(\.displays, [])
        mac.set(\.onWake) { mac in mac.set(\.displays, [FakeMac.display(7), FakeMac.display(8)]) }
        capture.capture(CaptureTarget(display: 0, framesPerSecond: 60))
        mac.run(capture, for: 0.05)
        eventually("没有去点亮屏幕") { mac.state.withLock { $0.wakes } == 1 }
        mac.run(capture, for: 1)
        XCTAssertEqual(mac.streams.map(\.display), [7])
        XCTAssertEqual(mac.states, [.recovering, .running])
    }

    /// 选中的屏没了，不能自作主张换一块给人看。
    func testNeverSwitchesToAnotherDisplayByItself() {
        start()
        mac.set(\.displays, [FakeMac.display(2)])
        mac.change()
        mac.run(capture, for: 5)
        XCTAssertEqual(mac.streams.count, 1)
        XCTAssertEqual(mac.states.last, .failed(.noDisplay))
    }

    func testNewResolutionIsPickedUpAfterADisplayChange() {
        start()
        mac.set(\.displays, [FakeMac.display(1, width: 2_560, height: 1_440)])
        mac.change()
        mac.run(capture, for: 1)
        XCTAssertEqual(mac.streams.last?.opened.width, 2_560)
    }

    func testBeingRefusedIsFinalUntilSomeoneAsksAgain() {
        start()
        mac.streams[0].fail(.denied)
        mac.run(capture, for: 120)
        mac.change()
        mac.run(capture, for: 5)
        XCTAssertEqual(mac.streams.count, 1)
        XCTAssertEqual(mac.states, [.recovering, .running, .failed(.screenRecordingDenied)])

        capture.rebuild()
        mac.run(capture, for: 1)
        XCTAssertEqual(mac.states.suffix(2), [.recovering, .running])

        // 光标、帧率和画面大小随时会变，不是有人要求重来。真要重来的话，刚点了「停止」的人会看着它又录起来。
        mac.streams[1].fail(.denied)
        mac.run(capture, for: 1)
        capture.capture(CaptureTarget(display: target.display, maxWidth: 1_280, framesPerSecond: 30, drawsCursor: true))
        mac.run(capture, for: 1)
        XCTAssertEqual(mac.streams.count, 2)
        XCTAssertEqual(mac.states.last, .failed(.screenRecordingDenied))
    }

    func testSaysItIsBrokenWhenNothingWorksButKeepsTrying() {
        mac.set(\.onOpen) { $0.fail(.other) }
        capture.capture(target)
        mac.run(capture, for: 60) { mac.states.last == .failed(.captureFailed) }
        XCTAssertEqual(mac.streams.count, 6)
        XCTAssertEqual(mac.states, [.recovering, .failed(.captureFailed)])
        mac.set(\.onOpen) { $0.show() }
        mac.run(capture, for: 20)
        XCTAssertEqual(mac.states.last, .running)
    }

    // MARK: HDR

    private func captureHDR() { capture.capture(CaptureTarget(display: 1, framesPerSecond: 60, wantsHDR: true)) }

    func testFallsBackToStandardWhenHDRIsRefused() {
        for isReported in [true, false] {
            let mac = FakeMac(), capture = mac.screenCapture()
            mac.set(\.onOpen) { stream in
                if stream.opened.color == .standard { stream.show() } else if isReported { stream.fail(.other) }
            }
            capture.capture(CaptureTarget(display: 1, framesPerSecond: 60, wantsHDR: true))
            mac.run(capture, for: 6)
            XCTAssertEqual(mac.streams.map(\.opened.color), [.hdr, .standard], "报错或者一直没有画面，都算不行")
            XCTAssertEqual(mac.states, [.recovering, .running])

            // 锁一次屏不会让它变好，别每次都白等。
            mac.change()
            mac.run(capture, for: 1)
            XCTAssertEqual(mac.streams.last?.opened.color, .standard)
            // 有人要求重建时再试一次。
            capture.rebuild()
            mac.run(capture, for: 0.1)
            XCTAssertEqual(mac.streams.count, 4)
            XCTAssertEqual(mac.streams[3].opened.color, .hdr)
        }
    }

    func testInterruptedOrDarkScreenIsNotHeldAgainstHDR() {
        mac.set(\.onOpen) { _ in }
        captureHDR()
        mac.run(capture, for: 0.1)
        mac.change()
        mac.run(capture, for: 1)
        mac.streams[1].fail(.noDisplay)
        mac.run(capture, for: 1)
        XCTAssertGreaterThanOrEqual(mac.streams.count, 3)
        XCTAssertTrue(mac.streams.allSatisfy { $0.opened.color == .hdr })
    }

    func testHDRStreamThatWorkedStaysHDRAfterAnError() {
        captureHDR()
        mac.run(capture, for: 0.1)
        mac.streams[0].fail(.other)
        mac.run(capture, for: 1)
        XCTAssertEqual(mac.streams.map(\.opened.color), [.hdr, .hdr])
    }

    func testTogglingHDRRebuilds() {
        start()
        captureHDR()
        mac.run(capture, for: 0.1)
        XCTAssertEqual(mac.streams.map(\.opened.color), [.standard, .hdr])
        XCTAssertTrue(mac.streams[0].isClosed)
    }

    // MARK: 画面里不要的窗口

    /// 等着 `CaptureExclusion.exclude` 的结果。
    private final class Answer: Sendable {
        let isDone = Mutex<Bool?>(nil)
        var value: Bool? { isDone.withLock(\.self) }
    }

    private func exclude(_ windows: Set<CGWindowID>, _ exclusion: CaptureExclusion) -> Answer {
        let answer = Answer()
        exclusion.exclude(windows) { isDone in answer.isDone.withLock { $0 = isDone } }
        return answer
    }

    /// 遮着屏幕时，每条流里都不能有那几块黑的：正在采的马上去掉，后来开的一开始就没有。
    func testWindowsAreLeftOutOfEveryStream() {
        let exclusion = CaptureExclusion()
        capture = mac.screenCapture(exclusion: exclusion)
        start()
        XCTAssertEqual(mac.streams[0].excluded, [])
        let answer = exclude([7, 8], exclusion)
        eventually("没有换好") { answer.value == true }
        XCTAssertEqual(mac.streams[0].excluded, [7, 8])
        XCTAssertEqual(mac.outputs.count, 3, "画面不中断")

        mac.change()
        mac.run(capture, for: 1)
        capture.rebuild()
        mac.run(capture, for: 0.1)
        XCTAssertEqual(mac.streams.map(\.excluded), [[7, 8], [7, 8], [7, 8]])

        let undone = exclude([], exclusion)
        eventually("没有还原") { undone.value == true }
        XCTAssertEqual(mac.streams[2].excluded, [])
    }

    /// 正在开的那条流，照的可能还是以前的名单。
    func testWindowsAreLeftOutAfterTheFirstPicture() {
        let exclusion = CaptureExclusion()
        capture = mac.screenCapture(exclusion: exclusion)
        mac.set(\.onOpen) { _ in }
        capture.capture(target)
        mac.run(capture, for: 0.1)
        let answer = exclude([7], exclusion)
        mac.run(capture, for: 1)
        XCTAssertNil(answer.value)
        XCTAssertEqual(mac.streams[0].excluded, [])
        mac.streams[0].show()
        eventually("没有换好") { answer.value == true }
        XCTAssertEqual(mac.streams[0].excluded, [7])
    }

    /// 换到一半时屏幕变了，接着在新的流上换，不能说成没换好。
    func testExclusionSurvivesARestart() {
        let exclusion = CaptureExclusion()
        capture = mac.screenCapture(exclusion: exclusion)
        start()
        mac.streams[0].state.withLock { $0.answerToExclusions = nil }
        let answer = exclude([7], exclusion)
        mac.run(capture, for: 0.1)
        mac.change()
        mac.streams[0].state.withLock { $0.exclusions }.forEach { $0(false) }
        mac.run(capture, for: 1)
        eventually("没有换好") { answer.value == true }
        XCTAssertEqual(mac.streams[1].excluded, [7])
    }

    /// 中途又换过名单的，前一份换好了不算数。
    func testOnlyTheLatestWindowsCount() {
        let exclusion = CaptureExclusion()
        capture = mac.screenCapture(exclusion: exclusion)
        start()
        mac.streams[0].state.withLock { $0.answerToExclusions = nil }
        // 前一份先送到，不然送过去的两份都是新的。
        let first = exclude([7], exclusion)
        mac.run(capture, for: 0.1)
        let answers = [first, exclude([7, 8], exclusion)]
        mac.run(capture, for: 0.1)
        let requests = mac.streams[0].state.withLock { $0.exclusions }
        XCTAssertEqual(requests.count, 2)
        requests[0](true)
        mac.run(capture, for: 0.1)
        usleep(20_000)
        XCTAssertEqual(answers.map(\.value), [nil, nil])
        requests[1](true)
        eventually("没有换好") { answers.allSatisfy { $0.value == true } }
    }

    /// 两块屏一起看的时候，有一块去不掉就不能算成。
    func testEveryCaptureHasToLeaveThemOut() {
        let exclusion = CaptureExclusion(), macs = [FakeMac(), FakeMac()], captures = macs.map { $0.screenCapture(exclusion: exclusion) }
        for (mac, capture) in zip(macs, captures) {
            capture.capture(target)
            mac.run(capture, for: 0.1)
        }
        macs[1].streams[0].state.withLock { $0.answerToExclusions = false }
        let refused = exclude([7], exclusion)
        eventually("没有答复") { refused.value == false }

        macs[1].streams[0].state.withLock { $0.answerToExclusions = nil }
        let answer = exclude([7, 8], exclusion)
        for (mac, capture) in zip(macs, captures) { mac.run(capture, for: 0.1) }
        usleep(20_000)
        XCTAssertNil(answer.value, "还有一块屏没换好")
        macs[1].streams[0].state.withLock { $0.exclusions.last }?(true)
        eventually("没有换好") { answer.value == true }
        XCTAssertEqual(macs[0].streams[0].excluded, [7, 8])
    }

    func testNobodyWaitsForACaptureThatIsNotRunning() {
        let exclusion = CaptureExclusion()
        let alone = exclude([7], exclusion)
        eventually("没有人在采集也要有答复") { alone.value == true }

        capture = mac.screenCapture(exclusion: exclusion)
        let idle = exclude([8], exclusion)
        eventually("没有在采集也要有答复") { idle.value == true }

        mac.set(\.onOpen) { _ in }
        capture.capture(target)
        let waiting = exclude([9], exclusion)
        mac.run(capture, for: 0.1)
        XCTAssertNil(waiting.value)
        capture.stop()
        eventually("停了就不用等了") { waiting.value == true }

        mac.set(\.onOpen) { $0.show() }
        capture.capture(target)
        mac.run(capture, for: 0.1)
        XCTAssertEqual(mac.streams.last?.excluded, [9])
    }

    /// 重开的时候找不到那几块黑的，再采下去远程只看得到一片黑。
    func testMissingWindowsAreReportedAndTriedAgain() {
        let exclusion = CaptureExclusion(), losses = Mutex(0)
        exclusion.onLost { losses.withLock { $0 += 1 } }
        capture = mac.screenCapture(exclusion: exclusion)
        mac.set(\.onOpen) { _ in }
        captureHDR()
        let answer = exclude([7], exclusion)
        mac.run(capture, for: 0.1)
        mac.streams[0].fail(.windowsMissing)
        mac.run(capture, for: 0.1)
        XCTAssertEqual(losses.withLock(\.self), 1)
        eventually("没有答复") { answer.value == false }

        mac.set(\.onOpen) { $0.show() }
        mac.run(capture, for: 1)
        XCTAssertEqual(mac.states, [.recovering, .running])
        XCTAssertEqual(mac.streams.map(\.opened.color), [.hdr, .hdr], "不是 HDR 的错")
        XCTAssertEqual(mac.streams[1].excluded, [7])
    }

    // MARK: 真的时钟

    /// 别的测试都在拨假的时钟。这里看它到点了会不会自己醒来。
    func testRecoversByItselfInRealTime() {
        mac.set(\.isRealTime, true)
        capture.capture(target)
        eventually("没有开始") { mac.states.last == .running }
        mac.streams[0].fail(.other)
        eventually("没有自己重建") { mac.states == [.recovering, .running, .recovering, .running] }
    }

    func testAlarmKeepsTheEarliestTimeAndCanBeSetAgain() {
        let queue = DispatchQueue(label: "test"), fired = Mutex(0), now = LinkClock.now()
        let alarm = CaptureAlarm(queue: queue) { fired.withLock { $0 += 1 } }
        queue.sync {
            for time in [now + 60_000_000, now + 20_000, now + 30_000_000, nil] { alarm.set(time, now: now) }
            XCTAssertEqual(alarm.at, now + 20_000)
        }
        eventually("没有醒") { fired.withLock { $0 } == 1 }
        XCTAssertGreaterThanOrEqual(LinkClock.now(), now + 20_000)
        queue.sync {
            XCTAssertNil(alarm.at)
            alarm.set(now, now: now + 1_000_000)
        }
        eventually("已经过了的时刻要马上叫") { fired.withLock { $0 } == 2 }
    }

    // MARK: 录屏确认

    func testRenewsThePermissionOnlyWhenAlreadyGranted() {
        mac.set(\.isPermitted, false)
        let renewal = ScreenCapture.makeRenewal(system: mac.system, interval: 0.005)
        defer { renewal.cancel() }
        usleep(50_000)
        XCTAssertEqual(mac.state.withLock { $0.questions }, 0, "没授权时去问会弹窗")
        mac.set(\.isPermitted, true)
        eventually("没有定时去问") { mac.state.withLock { $0.questions } >= 3 }
    }

    // MARK: 乱来

    /// 一通乱来之后，只要系统恢复正常，十秒内就要看到屏上现在的内容。
    func testAnythingEndsWithTheCurrentPicture() {
        struct Dice: RandomNumberGenerator {
            var state: UInt64
            mutating func next() -> UInt64 {
                state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                return state ^ state >> 29
            }
        }
        let behaviors: [@Sendable (FakeStream) -> Void] = [{ $0.show() }, { _ in }, { $0.fail(.other) }, { $0.fail(.noDisplay) }]
        for seed in 1...100 as ClosedRange<UInt64> {
            var dice = Dice(state: seed)
            let mac = FakeMac(), capture = mac.screenCapture()
            mac.set(\.displays, [FakeMac.display(1), FakeMac.display(2)])
            for step in 0..<150 {
                switch Int.random(in: 0..<14, using: &dice) {
                case 0: capture.capture(CaptureTarget(display: .random(in: 0...3, using: &dice), maxWidth: [nil, 640, 1_280].randomElement(using: &dice)!,
                                                      framesPerSecond: 60, wantsHDR: .random(using: &dice)))
                case 1: capture.rebuild()
                case 2: capture.stop()
                case 3: mac.change()
                case 4: mac.set(\.displays, [[], [FakeMac.display(1)], [FakeMac.display(1), FakeMac.display(2)]].randomElement(using: &dice)!)
                case 5: mac.set(\.onOpen, behaviors.randomElement(using: &dice)!)
                case 6: mac.streams.randomElement(using: &dice)?.fail([.other, .noDisplay, .denied, .stoppedByPerson].randomElement(using: &dice)!)
                case 7: mac.streams.randomElement(using: &dice)?.isFrozen.toggle()
                case 8: mac.streams.randomElement(using: &dice)?.state.withLock { $0.answersUpdates.toggle() }
                case 9: mac.set(\.screenshots, [.normal, .showing(250), .failing, .hanging].randomElement(using: &dice)!)
                default: mac.show(UInt8(step % 200))
                }
                mac.run(capture, for: .random(in: 0...3, using: &dice))
                XCTAssertLessThanOrEqual(mac.streams.count { !$0.isClosed }, 1, "同时最多一条流，种子 \(seed)")
            }
            mac.set(\.displays, [FakeMac.display(1)])
            mac.set(\.onOpen) { $0.show() }
            mac.set(\.screenshots, .normal)
            capture.capture(CaptureTarget(display: 1, framesPerSecond: 60))
            // 有人要求重建，或者只是解了锁，都要能好。
            if seed % 2 == 0 { capture.rebuild() } else { mac.change() }
            mac.show(222)
            mac.run(capture, for: 10)
            XCTAssertEqual(mac.pictures.last, 222, "种子 \(seed)")
            XCTAssertEqual(mac.states.last, .running, "种子 \(seed)")
            // 画面只能在「正常」的时候给出去。
            var state: CaptureState?
            for output in mac.outputs {
                switch output {
                case .state(let new): state = new
                case .picture: if state != .running { return XCTFail("没说正常就给了画面，种子 \(seed)") }
                }
            }
        }
    }
}

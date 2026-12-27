import CoreGraphics
import PeaceDeskCore
import PeaceDeskLink
import PeaceDeskMedia
import Foundation

/// 一条画面流。正式的是系统的，测试时是假的。
///
/// 几个方法都立即返回。系统可能很久才应答，也可能永远不应答。
protocol ScreenStream: Sendable {
    func update(_ settings: CaptureSettings, _ completion: @escaping @Sendable (_ isDone: Bool) -> Void)
    /// 画面里从此不要这些窗口，只能是这些。
    func exclude(_ windows: Set<CGWindowID>, _ completion: @escaping @Sendable (_ isDone: Bool) -> Void)
    /// 不经过流，单独截一张。
    func takePicture(_ settings: CaptureSettings, _ completion: @escaping @Sendable (VideoFrame?) -> Void)
    func close()
}

enum ScreenStreamEvent: Sendable {
    case frame(VideoFrame)
    case failed(CaptureFailure)
}

/// 采集一块屏的画面，断了自己恢复。
///
/// 状态都只在 `queue` 上读写，系统也在它上面给画面，所以画面和状态的先后不会乱。公开的方法只往上面排队，不等结果。
public final class ScreenCapture: ScreenCapturing, @unchecked Sendable {
    struct System: Sendable {
        var now: @Sendable () -> UInt64
        /// 建一条流并开始。事件都在 `queue` 上给出。
        var open: @Sendable (_ display: UInt32, _ settings: CaptureSettings, _ excluded: @escaping @Sendable () -> Set<CGWindowID>, _ queue: DispatchQueue,
                             _ onEvent: @escaping @Sendable (ScreenStreamEvent) -> Void) -> any ScreenStream
        /// 锁屏、解锁、显示器睡眠唤醒或增减时调用。返回用来停止的闭包。
        var observeChanges: @Sendable (_ onChange: @escaping @Sendable () -> Void) -> @Sendable () -> Void
        var isPermitted: @Sendable () -> Bool
        /// 问一次有哪些内容可以采集，不关心结果。
        var askForContent: @Sendable () -> Void
    }

    let queue = DispatchQueue(label: "peacedesk.capture.screen", qos: .userInteractive, autoreleaseFrequency: .workItem)
    private let displays: any DisplayListing
    private let wakeDisplay: @Sendable () -> Void
    private let onFrame: @Sendable (VideoFrame) -> Void
    private let onState: @Sendable (CaptureState) -> Void
    private let exclusion: CaptureExclusion
    private let system: System
    private(set) var alarm: CaptureAlarm?
    private var stopObserving: (@Sendable () -> Void)?

    private var target: CaptureTarget?
    private var recovery = CaptureRecovery()

    private var stream: (any ScreenStream)?
    /// 每丢掉一条流就加一。旧流迟到的画面、错误和应答带着旧代号，一律不理。
    private var generation = 0
    /// 流开始时的参数，或者最后一次改成的参数。
    private var settings: CaptureSettings?
    private var isUpdating = false
    private var lastFrame: VideoFrame?
    /// 以为停住了才丢掉的画面，和新流的第一帧比一下，就知道有没有冤枉它。
    private var suspect: VideoFrame?
    /// HDR 开过，但没出过画面。
    private var isHDRBroken = false
    /// 等着画面里去掉那些窗口的。
    private var awaitingExclusion: [@Sendable (_ isDone: Bool) -> Void] = []

    /// 几个回调都来自采集队列，不能在里面等待。
    /// - Parameter wakeDisplay: 列不出要采集的屏时调用，来自后台线程。
    public convenience init(displays: any DisplayListing, exclusion: CaptureExclusion = CaptureExclusion(), wakeDisplay: @escaping @Sendable () -> Void,
                            onFrame: @escaping @Sendable (VideoFrame) -> Void, onState: @escaping @Sendable (CaptureState) -> Void) {
        self.init(displays: displays, exclusion: exclusion, wakeDisplay: wakeDisplay, onFrame: onFrame, onState: onState, system: .live)
    }

    init(displays: any DisplayListing, exclusion: CaptureExclusion = CaptureExclusion(), wakeDisplay: @escaping @Sendable () -> Void,
         onFrame: @escaping @Sendable (VideoFrame) -> Void, onState: @escaping @Sendable (CaptureState) -> Void, system: System) {
        self.displays = displays
        self.exclusion = exclusion
        self.wakeDisplay = wakeDisplay
        self.onFrame = onFrame
        self.onState = onState
        self.system = system
        alarm = CaptureAlarm(queue: queue) { [weak self] in self?.tick() }
        stopObserving = system.observeChanges { [weak self] in self?.environmentChanged() }
        exclusion.join(self)
    }

    deinit {
        stopObserving?()
        stream?.close()
    }

    /// `display` 写 0（`kCGNullDirectDisplay`）就是主屏：屏都熄着的时候一块也列不出来，说不出要哪一块。
    public func capture(_ target: CaptureTarget) {
        queue.async { [self] in
            let old = self.target
            self.target = target
            // 同一个画面只改参数。被拒之后也一样：光标和帧率随时会变，每变一次就重来，等于没拒绝。
            if old?.display == target.display, old?.wantsHDR == target.wantsHDR { applySettings() } else { restart() }
        }
    }

    public func rebuild() {
        queue.async { [self] in
            if target != nil { restart() }
        }
    }

    public func stop() {
        queue.async { [self] in
            target = nil
            suspect = nil
            run(recovery.stop())
            finishExclusion(true)
        }
    }

    /// 画面里不要的窗口换了。没有在采的不用管，开的时候会照新的来。
    func applyExclusion(_ completion: @escaping @Sendable (_ isDone: Bool) -> Void) {
        queue.async { [self] in
            guard target != nil else { return completion(true) }
            awaitingExclusion.append(completion)
            excludeWindows()
        }
    }

    /// 还没出第一帧的先等着：那条流开的时候，照的可能还是以前的。
    private func excludeWindows() {
        guard recovery.isRunning, !awaitingExclusion.isEmpty, let stream else { return }
        let windows = exclusion.windows
        stream.exclude(windows) { [weak self, generation] isDone in
            // 中途又换过的，等后面那次的结果。
            self?.ifCurrent(generation) { if windows == $0.exclusion.windows { $0.finishExclusion(isDone) } }
        }
    }

    private func finishExclusion(_ isDone: Bool) {
        let waiting = awaitingExclusion
        awaitingExclusion = []
        for completion in waiting { completion(isDone) }
    }

    /// 到点了，看看该做什么。
    private func tick() {
        let steps = recovery.tick(at: system.now())
        // 参数改到一半时丢掉的，多半是改坏了，说不上冤枉。
        if steps.contains(.discard), !isUpdating { suspect = lastFrame }
        run(steps)
    }

    private func environmentChanged() {
        queue.async { [self] in
            suspect = nil
            excuseHDR()
            run(recovery.environmentChanged(at: system.now()))
        }
    }

    private func restart() {
        suspect = nil
        isHDRBroken = false
        run(recovery.restart(at: system.now()))
    }

    private func run(_ steps: [CaptureRecovery.Step]) {
        for step in steps {
            switch step {
            case .discard: discard()
            case .open: open()
            // 点亮屏幕要问系统服务，可能会等。
            case .wakeDisplay: DispatchQueue.global(qos: .userInitiated).async(execute: wakeDisplay)
            case .compare: compare()
            case .report(let state): onState(state)
            }
        }
        setAlarm()
    }

    private func setAlarm() { alarm?.set(recovery.wakeAt, now: system.now()) }

    private func discard() {
        generation += 1
        stream?.close()
        stream = nil
        settings = nil
        lastFrame = nil
        isUpdating = false
    }

    private func open() {
        guard let display = targetDisplay, let settings = settings(for: display) else { return run(recovery.failed(.noDisplay, at: system.now())) }
        // 先当它不行，出了第一帧再改回来。这样不管是报错还是一直没有画面，下一次都改用普通的。
        if settings.color == .hdr { isHDRBroken = true }
        self.settings = settings
        stream = system.open(display.id, settings, { [exclusion] in exclusion.windows }, queue) { [weak self, generation] in self?.handle($0, from: generation) }
    }

    private var targetDisplay: DisplayInfo? { displays.displays().first { $0.id == target?.display || target?.display == kCGNullDirectDisplay } }

    private func settings(for display: DisplayInfo) -> CaptureSettings? {
        target.map { CaptureSettings(target: $0, display: display, color: $0.wantsHDR && !isHDRBroken ? .hdr : .standard) }
    }

    /// 还没等到结果就被打断，或者屏根本不在，不是 HDR 的错。
    private func excuseHDR() { if settings?.color == .hdr { isHDRBroken = false } }

    private func handle(_ event: ScreenStreamEvent, from generation: Int) {
        guard generation == self.generation else { return }
        switch event {
        case .frame(let frame):
            let isFirst = !recovery.isRunning
            lastFrame = frame
            run(recovery.gotFrame(at: frame.capturedAt))
            onFrame(frame)
            guard isFirst else { return }
            excuseHDR()
            if let suspect, PictureComparison.looksSame(suspect.pixels, frame.pixels) { recovery.wasFalseAlarm() }
            suspect = nil
            applySettings()
            excludeWindows()
        case .failed(let failure):
            if failure == .noDisplay { excuseHDR() }
            if failure == .windowsMissing {
                excuseHDR()
                finishExclusion(false)
                exclusion.lost()
            }
            run(recovery.failed(failure, at: system.now()))
        }
    }

    /// 尺寸、帧率和录不录光标可以在流上直接改，画面不中断。出第一帧之前、上一次没改完之前先等着。
    private func applySettings() {
        guard recovery.isRunning, !isUpdating, let stream, let wanted = targetDisplay.flatMap(settings), wanted != settings else { return }
        isUpdating = true
        settings = wanted
        recovery.startedUpdate(at: system.now())
        setAlarm()
        stream.update(wanted) { [weak self, generation] isDone in
            self?.ifCurrent(generation) {
                $0.isUpdating = false
                guard isDone else { return $0.run($0.recovery.failed(.other, at: $0.system.now())) }
                $0.recovery.finishedUpdate()
                $0.applySettings()
            }
        }
    }

    private func compare() {
        guard let stream, let settings, let lastFrame else { return }
        stream.takePicture(settings.thumbnail) { [weak self, generation] picture in
            // 截不出来也算不一样：系统这时多半有问题。
            let isSame = picture.map { PictureComparison.looksSame(lastFrame.pixels, $0.pixels) } ?? false
            self?.ifCurrent(generation) {
                $0.recovery.compared(isSame: isSame, at: $0.system.now())
                $0.setAlarm()
            }
        }
    }

    /// 系统的应答从别的线程来，回到队列上再处理。流已经换掉的就不理。
    private func ifCurrent(_ generation: Int, _ body: @escaping @Sendable (ScreenCapture) -> Void) {
        queue.async { [self] in
            if generation == self.generation { body(self) }
        }
    }

    // MARK: 录屏确认

    /// 应用启动后调一次，之后一直有效，和有没有在采集无关。
    ///
    /// 已授权时隔一阵问一次系统，免得录屏确认因为很久没用而过期。没授权时什么都不做，不会弹窗。
    public static func renewPermission() { _ = renewal }

    private static let renewal = makeRenewal(system: .live, interval: 600)

    static func makeRenewal(system: System, interval: Double) -> any DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.setEventHandler { if system.isPermitted() { system.askForContent() } }
        timer.schedule(deadline: .now(), repeating: interval, leeway: .milliseconds(Int(interval * 100)))
        timer.activate()
        return timer
    }
}

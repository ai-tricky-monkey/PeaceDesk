import PeaceDeskLink
import Foundation
import ScreenCaptureKit

/// 声音断了怎么恢复。时刻由调用方传入，微秒。
struct SoundRecovery {
    enum Step: Equatable { case discard, open, fail }

    private enum Phase {
        case idle
        case waiting(until: UInt64)
        /// `since`：这条流从什么时候起有数据，还没来过是 nil。
        case open(since: UInt64?)
        case refused
    }

    private static let silenceLimit: UInt64 = 3_000_000
    private static let stable: UInt64 = 10_000_000

    private var phase = Phase.idle
    private var backoff = RetryBackoff()
    private var failures = 0
    /// 上一次有数据，或者刚打开。
    private var heardAt: UInt64 = 0
    private var patience = Self.silenceLimit

    var wakeAt: UInt64? {
        switch phase {
        case .idle, .refused: nil
        case .waiting(let until): until
        case .open: heardAt + patience
        }
    }

    mutating func start(at now: UInt64) -> [Step] {
        forgetFailures()
        return [.discard] + open(at: now)
    }

    mutating func stop() -> [Step] {
        phase = .idle
        return [.discard]
    }

    mutating func gotSamples(at now: UInt64) {
        guard case .open(let since) = phase else { return }
        heardAt = now
        phase = .open(since: since ?? now)
        if let since, now - since >= Self.stable { forgetFailures() }
    }

    mutating func failed(_ failure: CaptureFailure, at now: UInt64) -> [Step] {
        guard failure != .denied, failure != .stoppedByPerson else {
            phase = .refused
            return [.discard, .fail]
        }
        // 声音要挂在一块屏上采。没有屏由画面那边报，不算声音坏了。
        if failure != .noDisplay { failures += 1 }
        phase = .waiting(until: now + backoff.next())
        return failure != .noDisplay && failures >= RetryBackoff.maxFailures ? [.discard, .fail] : [.discard]
    }

    mutating func tick(at now: UInt64) -> [Step] {
        guard let wakeAt, now >= wakeAt else { return [] }
        if case .waiting = phase { return open(at: now) }
        // 太久没有数据：可能是音频服务重启了，也可能只是没人放声音，分不出来。
        // 所以不算失败，也马上换新的，不留空档；只是一次比一次有耐心。
        patience = max(Self.silenceLimit, backoff.next())
        return [.discard] + open(at: now)
    }

    private mutating func open(at now: UInt64) -> [Step] {
        heardAt = now
        phase = .open(since: nil)
        return [.open]
    }

    private mutating func forgetFailures() {
        failures = 0
        backoff = RetryBackoff()
        patience = Self.silenceLimit
    }
}

/// 只采集系统声音。和画面分成两条流，画面重建时声音不断。
///
/// 状态都只在 `queue` 上读写，系统也在它上面给数据。公开的方法只往上面排队，不等结果。
public final class SystemSoundCapture: SoundCapturing, @unchecked Sendable {
    struct System: Sendable {
        var now: @Sendable () -> UInt64
        /// 建一条流并开始，返回用来关掉它的闭包。两个回调都在 `queue` 上。
        var open: @Sendable (_ queue: DispatchQueue, _ onSample: @escaping @Sendable (CMSampleBuffer) -> Void,
                             _ onFailure: @escaping @Sendable (CaptureFailure) -> Void) -> @Sendable () -> Void
    }

    let queue = DispatchQueue(label: "peacedesk.capture.sound", qos: .userInteractive, autoreleaseFrequency: .workItem)
    private let system: System
    private(set) var alarm: CaptureAlarm?

    private var recovery = SoundRecovery()
    private var onSamples: (@Sendable (CMSampleBuffer, UInt64) -> Void)?
    private var onFailure: (@Sendable () -> Void)?
    private var close: (@Sendable () -> Void)?
    /// 每丢掉一条流就加一，旧流迟到的东西一律不理。
    private var generation = 0

    public convenience init() { self.init(system: .live) }

    init(system: System) {
        self.system = system
        alarm = CaptureAlarm(queue: queue) { [weak self] in self?.tick() }
    }

    deinit { close?() }

    /// 两个回调都来自采集队列，不能在里面等待。连着失败多次以后，每失败一次调一次 `onFailure`，仍会隔一阵再试；没授权的只调一次，不再试。
    public func start(onSamples: @escaping @Sendable (_ samples: CMSampleBuffer, _ capturedAt: UInt64) -> Void, onFailure: @escaping @Sendable () -> Void) {
        queue.async { [self] in
            self.onSamples = onSamples
            self.onFailure = onFailure
            run(recovery.start(at: system.now()))
        }
    }

    public func stop() {
        queue.async { [self] in
            onSamples = nil
            onFailure = nil
            run(recovery.stop())
        }
    }

    private func tick() { run(recovery.tick(at: system.now())) }

    private func run(_ steps: [SoundRecovery.Step]) {
        for step in steps {
            switch step {
            case .discard:
                generation += 1
                close?()
                close = nil
            case .open:
                close = system.open(queue, { [weak self, generation] in self?.receive($0, from: generation) }, { [weak self, generation] failure in
                    guard let self, generation == self.generation else { return }
                    run(recovery.failed(failure, at: system.now()))
                })
            case .fail: onFailure?()
            }
        }
        alarm?.set(recovery.wakeAt, now: system.now())
    }

    private func receive(_ sample: CMSampleBuffer, from generation: Int) {
        guard generation == self.generation else { return }
        let now = system.now()
        recovery.gotSamples(at: now)
        onSamples?(sample, Self.captureTime(of: sample, arrivedAt: now))
    }

    /// 第一个采样点的时刻。时间戳和 `LinkClock` 用的是同一个时钟，而回调会忽早忽晚；差得离谱时才按收到的时刻往回算。
    static func captureTime(of sample: CMSampleBuffer, arrivedAt now: UInt64) -> UInt64 {
        let stamp = sample.presentationTimeStamp.convertScale(1_000_000, method: .default)
        if stamp.isNumeric, abs(stamp.seconds - Double(now) / 1e6) < 1, stamp.value >= 0 { return UInt64(stamp.value) }
        return now - min(now, UInt64(sample.numSamples) * 1_000 / 48)
    }
}

extension SCStreamConfiguration {
    static func sound() -> SCStreamConfiguration {
        let configuration = SCStreamConfiguration()
        configuration.capturesAudio = true
        configuration.excludesCurrentProcessAudio = true
        configuration.sampleRate = 48_000
        configuration.channelCount = 2
        // 画面关不掉，压到最小。
        configuration.width = 2
        configuration.height = 2
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        configuration.showsCursor = false
        return configuration
    }
}

extension SystemSoundCapture.System {
    static let live = Self(now: LinkClock.now) { queue, onSample, onFailure in
        let stream = SystemCaptureStream(type: .audio, queue: queue, onSample: onSample, onFailure: onFailure)
        stream.start(display: nil) { .sound() }
        return { stream.close() }
    }
}

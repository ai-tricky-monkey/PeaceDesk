import PeaceDeskCore
import Foundation
import Synchronization

/// 按节奏把画面包发出去的专用线程。重发的包插在新画面前面。
public final class PacedSender: Sendable {
    private struct Job {
        var burst: PacketBurst
        var indices: [Int]
        var next = 0
        var onSent: (@Sendable () -> Void)?
        var remainingBytes: Int { (indices.count - next) * burst.packetSize }
    }

    private struct State {
        var resends: [Job] = []
        var frames: [Job] = []
        var pacer: PacketPacer
        var isStopped = false
    }

    private let link: RealtimeLink
    private let state: Mutex<State>
    private let wake = DispatchSemaphore(value: 0)

    public init(link: RealtimeLink, bitsPerSecond: Double, burstBytes: Double) {
        self.link = link
        state = Mutex(State(pacer: PacketPacer(bitsPerSecond: bitsPerSecond, burstBytes: burstBytes)))
        let thread = Thread { [weak self, wake] in
            PreciseTiming.makeCurrentThreadRealtime()
            // 不持有 self，发送器释放后线程自己结束。
            while true {
                guard let pause = self?.sendNext() else { return }
                switch pause {
                case .none: break
                case .untilWoken: wake.wait()
                case .microseconds(let wait): Self.sleep(microseconds: wait)
                }
            }
        }
        thread.name = "peacedesk.realtime.send"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    deinit { stop() }

    public func setPace(bitsPerSecond: Double, burstBytes: Double) {
        state.withLock {
            $0.pacer.bitsPerSecond = bitsPerSecond
            $0.pacer.burstBytes = burstBytes
        }
    }

    /// 还没发出去的字节。编码前先看它：发不动时应该少编几帧，而不是编完再丢。
    public var backlogBytes: Int {
        state.withLock { state in state.frames.reduce(0) { $0 + $1.remainingBytes } + state.resends.reduce(0) { $0 + $1.remainingBytes } }
    }

    public var resendBacklogBytes: Int { state.withLock { $0.resends.reduce(0) { $0 + $1.remainingBytes } } }

    public func enqueue(_ burst: PacketBurst, onSent: @escaping @Sendable () -> Void = {}) {
        state.withLock { $0.frames.append(Job(burst: burst, indices: Array(0..<burst.count), onSent: onSent)) }
        wake.signal()
    }

    public func resend(_ burst: PacketBurst, indices: [Int]) {
        state.withLock { $0.resends.append(Job(burst: burst, indices: indices)) }
        wake.signal()
    }

    /// 编码器换代或画面重来时，旧帧没必要再发。
    public func discardPending() {
        state.withLock {
            $0.frames.removeAll()
            $0.resends.removeAll()
        }
    }

    public func stop() {
        state.withLock { $0.isStopped = true }
        wake.signal()
    }

    private enum Pause { case none, untilWoken, microseconds(UInt64) }

    private func sendNext() -> Pause? {
        let now = LinkClock.now()
        let step = state.withLock { state -> (pause: Pause?, packet: (PacketBurst, Int)?, done: (@Sendable () -> Void)?) in
            if state.isStopped { return (nil, nil, nil) }
            let isResend = !state.resends.isEmpty
            guard var job = state.resends.first ?? state.frames.first else { return (.untilWoken, nil, nil) }
            if let wait = state.pacer.take(job.burst.packetSize, at: now) { return (.microseconds(wait), nil, nil) }
            let packet = (job.burst, job.indices[job.next])
            job.next += 1
            let isDone = job.next == job.indices.count
            if isResend {
                if isDone { state.resends.removeFirst() } else { state.resends[0] = job }
            } else {
                if isDone { state.frames.removeFirst() } else { state.frames[0] = job }
            }
            return (Pause.none, packet, isDone ? job.onSent : nil)
        }
        if let (burst, index) = step.packet { burst.withPacket(index) { _ = link.send($0) } }
        step.done?()
        return step.pause
    }

    private static func sleep(microseconds: UInt64) {
        // 一次最多睡 1 ms，这样改了节奏或来了重发请求也能很快反应。
        PreciseTiming.sleep(until: LinkClock.now() + min(microseconds, 1_000))
    }
}

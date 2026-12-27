import PeaceDeskCore
import PeaceDeskLink
import Foundation
import Synchronization

/// 把键鼠送给被控端。按键、点击、滚动逐条编号等确认；移动只发最新位置，停下后再可靠地送一次。
public final class InputSender: Sendable {
    private struct State {
        var lane = InputLaneSender()
        var position: PointerPosition?
        var isPositionUnsent = false
        var positionSentAt: UInt64 = 0
        var isTicking = false
        var isStopped = false
    }

    /// 这么久没再动就算停下了。
    private static let restAfter: UInt64 = 20_000
    /// 高回报率鼠标每秒能产生上千次移动，合并到这个间隔。
    private static let moveInterval: UInt64 = 4_000

    private let link: RealtimeLink
    private let state = Mutex(State())
    private let timer = DispatchSource.makeTimerSource(flags: .strict, queue: DispatchQueue(label: "peacedesk.input.send", qos: .userInteractive))

    public init(link: RealtimeLink) {
        self.link = link
        timer.setEventHandler { [weak self] in self?.flush() }
        timer.schedule(deadline: .distantFuture)
        timer.activate()
    }

    deinit { timer.cancel() }

    public func stop() {
        state.withLock { $0.isStopped = true }
        timer.cancel()
    }

    public func send(_ event: InputEvent) {
        state.withLock { $0.lane.enqueue(event, at: LinkClock.now()) }
        flush()
    }

    public func movePointer(to position: PointerPosition) {
        state.withLock {
            $0.position = position
            $0.isPositionUnsent = true
        }
        flush()
    }

    /// 返回 false 表示这个包不归键鼠管。
    @discardableResult
    public func handle(_ packet: RealtimeLink.Packet) -> Bool {
        guard packet.kind == .inputAck else { return false }
        if case .inputAck(let next)? = try? RealtimeMessage(packet.payload) { state.withLock { $0.lane.acknowledge(next: next) } }
        return true
    }

    private func flush() {
        let packets = state.withLock { state -> [[UInt8]] in
            guard !state.isStopped else { return [] }
            let now = LinkClock.now(), sincePosition = now &- state.positionSentAt
            var packets: [[UInt8]] = []
            if let position = state.position {
                if state.isPositionUnsent, sincePosition >= Self.moveInterval {
                    packets.append(RealtimeMessage.pointer(position).encoded())
                    state.positionSentAt = now
                    state.isPositionUnsent = false
                } else if !state.isPositionUnsent, sincePosition >= Self.restAfter {
                    state.lane.enqueue(.pointerRested(at: position), at: now)
                    state.position = nil
                }
            }
            if let packet = state.lane.packet(at: now) { packets.append(packet) }
            let isNeeded = state.lane.hasPending || state.position != nil
            if isNeeded != state.isTicking {
                state.isTicking = isNeeded
                timer.schedule(deadline: isNeeded ? .now() + .milliseconds(4) : .distantFuture, repeating: .milliseconds(4), leeway: .nanoseconds(0))
            }
            return packets
        }
        for packet in packets { link.send(packet) }
    }
}

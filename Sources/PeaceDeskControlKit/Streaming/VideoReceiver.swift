import PeaceDeskCore
import PeaceDeskLink
import PeaceDeskMedia
import Foundation
import Synchronization

/// 解码好、等着显示的一张画面。时刻都是本机时钟，微秒。
public struct ReceivedPicture: Sendable {
    public var frame: VideoFrame
    public var id: FrameID
    public var epoch: UInt8
    /// 被控端采集的时刻。刚连上还没对好时为 nil。
    public var capturedAt: UInt64?
    public var firstPacketAt: UInt64
    public var completedAt: UInt64
    public var decodedAt: UInt64
}

/// 收包、补丢包、解码，把画面按顺序交给显示。
public final class VideoReceiver: @unchecked Sendable {
    public struct Statistics: Equatable, Sendable {
        /// 都是累计值。
        public var decoded = 0, lostFrames = 0, repairedShards = 0, blocked = 0, decodeErrors = 0
        /// 实时通道上所有的包，包括声音和回报。
        public var receivedPackets = 0, lostPackets = 0, bytes = 0
        public var roundTrip: UInt64 = 0
        public var queueDelay: UInt32 = 0
    }

    private static let feedbackInterval: UInt64 = 50_000
    private static let pingInterval: UInt64 = 200_000

    private let link: RealtimeLink
    private let isLocal: Bool
    private let onPicture: @Sendable (ReceivedPicture) -> Void
    private let decodeQueue = DispatchQueue(label: "peacedesk.video.decode", qos: .userInteractive)
    private let timer: DispatchSourceTimer
    private let state: Mutex<State>

    /// 只在 `decodeQueue` 上用。
    private let decoder = VideoDecoder()

    private struct State {
        var assembler: FrameAssembler
        var flow = FlowMonitor()
        var clock = ClockSync()
        /// 解码进度，和组帧进度差着几帧。
        var epoch: UInt8 = 0
        var gate = RecoveryGate()
        var decoded: DecodedFrames?
        var lastFeedback: UInt64 = 0
        var lastPing: UInt64 = 0
        var counts = Statistics()
        var isStopped = false
    }

    public init(link: RealtimeLink, isLocal: Bool, onPicture: @escaping @Sendable (ReceivedPicture) -> Void) {
        self.link = link
        self.isLocal = isLocal
        self.onPicture = onPicture
        state = Mutex(State(assembler: FrameAssembler(patience: .init(roundTrip: isLocal ? 5_000 : 60_000, isLocal: isLocal))))
        timer = DispatchSource.makeTimerSource(flags: .strict, queue: DispatchQueue(label: "peacedesk.video.receive", qos: .userInteractive))
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.schedule(deadline: .now(), repeating: .milliseconds(5), leeway: .nanoseconds(0))
        timer.activate()
    }

    deinit { timer.cancel() }

    public func stop() {
        state.withLock { $0.isStopped = true }
        timer.cancel()
    }

    public var statistics: Statistics {
        state.withLock {
            var result = $0.counts
            result.lostFrames = $0.assembler.counters.lostFrames
            result.repairedShards = $0.assembler.counters.repairedShards
            result.roundTrip = $0.clock.roundTrip ?? 0
            return result
        }
    }

    /// 把被控端时钟换成本机时钟。
    public func local(fromHost time: UInt64) -> UInt64? { state.withLock { $0.clock.local(fromRemote: time) } }

    /// 实时通道收到的每个包都要经过这里，丢包和延迟按所有的包统计。返回 false 表示内容不归画面管。
    @discardableResult
    public func handle(_ packet: RealtimeLink.Packet) -> Bool {
        let kind = packet.kind
        let (events, reply) = state.withLock { state -> ([FrameAssembler.Event], RealtimeMessage?) in
            guard !state.isStopped else { return ([], nil) }
            state.flow.received(counter: packet.counter, sentAt: packet.sentAt, bytes: packet.wireBytes, at: packet.receivedAt)
            state.counts.bytes += packet.wireBytes
            switch kind {
            case .video:
                return (packet.payload.withUnsafeBytes { state.assembler.accept($0, at: packet.receivedAt) }, nil)
            case .ping:
                guard case .ping(let sentAt, let latest, let epoch)? = try? RealtimeMessage(packet.payload) else { return ([], nil) }
                let events = latest.map { state.assembler.announce(latest: $0, epoch: epoch, at: packet.receivedAt) } ?? []
                return (events, .pong(pingSentAt: sentAt, receivedAt: packet.receivedAt, sentAt: LinkClock.now()))
            case .pong:
                guard case .pong(let sentAt, let receivedAt, let repliedAt)? = try? RealtimeMessage(packet.payload) else { return ([], nil) }
                state.clock.record(sent: sentAt, remoteReceived: receivedAt, remoteSent: repliedAt, received: packet.receivedAt)
                return ([], nil)
            default:
                return ([], nil)
            }
        }
        if let reply { link.send(reply) }
        process(events)
        return kind == .video || kind == .ping || kind == .pong
    }

    private func tick() {
        let now = LinkClock.now()
        let (events, messages) = state.withLock { state -> ([FrameAssembler.Event], [RealtimeMessage]) in
            guard !state.isStopped else { return ([], []) }
            let roundTrip = state.clock.roundTrip ?? (isLocal ? 5_000 : 60_000), queueDelay = UInt64(state.counts.queueDelay)
            state.assembler.patience = .init(roundTrip: roundTrip, queueDelay: queueDelay, isLocal: isLocal)
            let events = state.assembler.tick(at: now)
            var messages: [RealtimeMessage] = []
            let requests = state.assembler.resendRequests(at: now, roundTrip: roundTrip + queueDelay)
            // 一下子缺了很多，多半是线路变窄了。先回报，让对方把速度降下来再重发，不然重发的也要丢掉一半。
            let isFlooded = requests.reduce(0) { $0 + $1.shards.count } >= 40
            if isFlooded || now &- state.lastFeedback >= Self.feedbackInterval { messages.append(Self.feedback(&state, at: now)) }
            if let epoch = state.assembler.epoch { messages += RealtimeMessage.resends(epoch: epoch, requests) }
            if now &- state.lastPing >= Self.pingInterval {
                state.lastPing = now
                messages.append(.ping(sentAt: now, latestFrame: nil, epoch: 0))
            }
            return (events, messages)
        }
        for message in messages { link.send(message) }
        process(events)
    }

    private static func feedback(_ state: inout State, at now: UInt64) -> RealtimeMessage {
        state.lastFeedback = now
        let flow = state.flow.report(at: now)
        state.counts.queueDelay = flow.queueDelay
        state.counts.receivedPackets += Int(flow.received)
        state.counts.lostPackets += Int(flow.lost)
        return .feedback(.init(epoch: state.epoch, decoded: state.decoded, need: state.gate.need, flow: flow))
    }

    private func process(_ events: [FrameAssembler.Event]) {
        guard !events.isEmpty else { return }
        decodeQueue.async { [self] in
            for event in events {
                switch event {
                case .restarted(let epoch):
                    state.withLock {
                        $0.epoch = epoch
                        $0.gate = RecoveryGate()
                        $0.decoded = nil
                    }
                case .lost(let frame):
                    askForHelp { $0.frameLost(frame) }
                case .frame(let frame):
                    decode(frame)
                }
            }
        }
    }

    private func decode(_ frame: AssembledFrame) {
        let (isAdmitted, wasBroken) = state.withLock { state -> (Bool, Bool) in
            let wasBroken = state.gate.need != .nothing
            guard !state.isStopped, state.gate.admit(frame.header) else {
                state.counts.blocked += 1
                return (false, wasBroken)
            }
            return (true, wasBroken)
        }
        guard isAdmitted else { return }
        do {
            let pixels = try decoder.decode(frame.bytes), now = LinkClock.now()
            let (capturedAt, recovered) = state.withLock { state -> (UInt64?, RealtimeMessage?) in
                state.counts.decoded += 1
                if state.decoded == nil { state.decoded = DecodedFrames(latest: frame.id) } else { state.decoded?.insert(frame.id) }
                return (state.clock.local(fromRemote: frame.header.capturedAt), wasBroken ? Self.feedback(&state, at: now) : nil)
            }
            // 恢复了要马上说，免得对方又补一张。
            if let recovered { link.send(recovered) }
            onPicture(ReceivedPicture(frame: VideoFrame(pixels: pixels, capturedAt: frame.header.capturedAt), id: frame.id, epoch: frame.header.epoch,
                                      capturedAt: capturedAt, firstPacketAt: frame.firstPacketAt, completedAt: frame.completedAt, decodedAt: now))
        } catch {
            state.withLock { $0.counts.decodeErrors += 1 }
            askForHelp { $0.decoderFailed(at: frame.id) }
        }
    }

    /// 需要的东西变了就马上说，不等下一次定时回报。
    private func askForHelp(_ change: (inout RecoveryGate) -> Void) {
        let message = state.withLock { state -> RealtimeMessage? in
            let before = state.gate.need
            change(&state.gate)
            return state.gate.need == before || state.isStopped ? nil : Self.feedback(&state, at: LinkClock.now())
        }
        if let message { link.send(message) }
    }
}

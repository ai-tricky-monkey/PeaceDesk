import PeaceDeskCore
import PeaceDeskLink
import PeaceDeskMedia
import Foundation
import Synchronization

/// 把采集来的画面编码、切包、按节奏发给主控端，并根据对方的回报调整。
///
/// 除了 `newest`、`announced`、`published` 和 `isStopped`，所有状态只在 `queue` 上读写。
///
/// 系统的编码器可能卡住两分钟，`queue` 跟着被占住，所以外面谁也不等它：不然锁屏、松键都得等到那时。
public final class VideoSender: @unchecked Sendable {
    public struct Settings: Equatable, Sendable {
        public var framesPerSecond: Int
        /// 走局域网直连。决定码率范围和起步时用哪种编码方式。
        public var isLocal: Bool
        /// 人选定了省流，网络再好也不自己换成清晰。
        public var staysEconomical: Bool
        /// 几路画面走同一条线路时，这一路占几成。
        public var share: Double
        public init(framesPerSecond: Int, isLocal: Bool, staysEconomical: Bool = false, share: Double = 1) {
            self.framesPerSecond = framesPerSecond
            self.isLocal = isLocal
            self.staysEconomical = staysEconomical
            self.share = share
        }

        /// 局域网的上下限只给清晰用。弱 Wi-Fi 只剩几兆时，换成省流还照 8 Mbps 往里塞，线路会一直堵着。
        fileprivate func limits(toleratesLoss: Bool) -> RateController.Limits {
            (isLocal && !toleratesLoss ? RateController.Limits.local : .away).scaled(by: share)
        }
    }

    public struct Statistics: Equatable, Sendable {
        public var width = 0, height = 0
        public var framesPerSecond = 0
        public var toleratesLoss = false
        public var bitsPerSecond = 0
        public var encodeMicroseconds: UInt64 = 0
        public var roundTrip: UInt64 = 0
        public var loss = 0.0
        /// 编码器里最早的一帧是什么时候交进去的，手上没有帧时是 nil。很久都没变就是卡住了。
        public var encodingSince: UInt64?
        /// 以下为累计值。`coarse` 是特意压低了画质的帧。
        public var frames = 0, repeats = 0, keyFrames = 0, refreshes = 0, coarse = 0, skipped = 0, sessions = 0, resentPackets = 0, bytes = 0
    }

    /// 采集端该给多大、多快的画面。
    public struct CaptureDemand: Equatable, Sendable {
        public var maxWidth: Int?
        public var framesPerSecond: Int
    }

    private static let maxBacklog: UInt64 = 25_000
    /// 画面停下多久才开始补画质。30 帧的视频相邻两帧隔 33 ms，不能趁空插进去跟它抢编码器。
    private static let stillAfter: UInt64 = 40_000
    private static let heartbeat: UInt64 = 50_000
    /// 重发排队超过这么久就不接新的重发了：到得太晚对方已经放弃，还会挡住新画面。
    private static let maxResendBacklog: UInt64 = 40_000
    /// 多久没听到主控端就先停下。编出来也只是丢进黑洞，恢复后还要追着补。
    private static let silence: UInt64 = 500_000
    /// 让采集端换了尺寸以后，最多等这么久。原来的画面就比要求的小时，它不会送新尺寸来。
    private static let maxResizeWait: UInt64 = 300_000

    private let link: RealtimeLink
    private let paced: PacedSender
    private let queue = DispatchQueue(label: "peacedesk.video.send", qos: .userInteractive)
    private let timer: DispatchSourceTimer
    private let waker: DispatchSourceTimer
    private let makeEncoder: @Sendable (EncoderSettings, _ bitsPerSecond: Int) throws -> any VideoEncoding
    private let onDemand: @Sendable (CaptureDemand) -> Void
    private let onProblem: @Sendable (VideoError) -> Void

    private let newest = Mutex<VideoFrame?>(nil)
    /// 已经完整发出去的最后一帧。
    private let announced = Mutex<(epoch: UInt8, frame: FrameID, at: UInt64)?>(nil)
    private let published: Mutex<(demand: CaptureDemand, statistics: Statistics)>
    private let isStopped = Atomic(false)

    private var settings: Settings
    private var rate: RateController
    private var pace: PaceController
    private var shapes: StreamShapePlanner
    private var governor: FrameRateGovernor
    private var throttle: FrameThrottle
    /// 只用来数「该编的帧」，不影响真正的节奏。
    private var dueCounter: FrameThrottle
    private var demand: CaptureDemand
    /// 上次让采集端换尺寸是什么时候。
    private var resizeAskedAt: UInt64?
    private var clock = ClockSync()
    /// 包在路上排队多久。`roundTrip` 是最快的一次，不含排队。
    private var queueDelay: UInt64 = 0

    private var encoder: (any VideoEncoding)?
    private var rotation: EncoderRotation?
    private var needsNewSession = false
    private var failures = 0
    private var retryAt: UInt64 = 0
    private var epoch: UInt8 = 0
    private var nextID = FrameID(0)
    /// 编码器里的每一帧各是什么时候交进去的。
    private var encodingSince: [UInt64] = []
    private var isRecoveryInFlight = false

    private var last: VideoFrame?
    private var changedAt: UInt64 = 0
    /// 上一次编码没有产出，这张画面对方还没见过。
    private var isLastUnsent = false
    /// 要换会话，这张画面在等旧会话里的那一帧先出来。
    private var isLastWaiting = false
    /// 对方还没见过的变化，占整屏的比例。
    private var unsentChange = 0.0
    private var refinement = StillPictureRefinement()

    private var need: RecoveryNeed = .nothing
    private var recovery = RecoveryPlanner()
    private var ledger = ReferenceLedger()
    private var confirmed: [Int64] = []
    private var history = SentFrameHistory()

    private var wakeAt: UInt64?
    private var heardAt: UInt64?
    /// 听过的最新一份回报的包编号。
    private var latestFeedback: UInt64 = 0
    private var counts = Statistics()

    /// - Parameters:
    ///   - onDemand: 希望采集端改变尺寸或帧率时调用。
    ///   - onProblem: 编码器连续失败时调用。
    public init(link: RealtimeLink, settings: Settings,
                makeEncoder: @escaping @Sendable (EncoderSettings, _ bitsPerSecond: Int) throws -> any VideoEncoding = { try VideoEncoder(settings: $0, bitsPerSecond: $1) },
                onDemand: @escaping @Sendable (CaptureDemand) -> Void = { _ in },
                onProblem: @escaping @Sendable (VideoError) -> Void = { _ in }) {
        self.link = link
        self.settings = settings
        self.makeEncoder = makeEncoder
        self.onDemand = onDemand
        self.onProblem = onProblem
        rate = RateController(limits: settings.limits(toleratesLoss: false))
        pace = PaceController(isLocal: settings.isLocal, targetBitsPerSecond: rate.bitsPerSecond, share: settings.share)
        shapes = StreamShapePlanner(isLocal: settings.isLocal)
        shapes.staysTolerant = settings.staysEconomical
        governor = FrameRateGovernor(target: settings.framesPerSecond)
        throttle = FrameThrottle(framesPerSecond: settings.framesPerSecond)
        dueCounter = throttle
        demand = CaptureDemand(maxWidth: shapes.shape.maxWidth, framesPerSecond: settings.framesPerSecond)
        published = Mutex((demand, Statistics()))
        paced = PacedSender(link: link, bitsPerSecond: pace.bitsPerSecond, burstBytes: pace.burstBytes)
        timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        waker = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        publish()
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.schedule(deadline: .now(), repeating: .milliseconds(50), leeway: .milliseconds(1))
        timer.activate()
        waker.setEventHandler { [weak self] in
            self?.wakeAt = nil
            self?.pump()
        }
        waker.activate()
    }

    deinit {
        timer.cancel()
        waker.cancel()
        paced.stop()
    }

    /// 起步时采集端就该按这个来。
    public var captureDemand: CaptureDemand { published.withLock { $0.demand } }

    public var statistics: Statistics { published.withLock { $0.statistics } }

    private func publish() {
        var statistics = counts
        statistics.bitsPerSecond = rate.bitsPerSecond
        statistics.roundTrip = roundTrip
        statistics.loss = rate.smoothedLoss
        statistics.encodingSince = encodingSince.first
        statistics.framesPerSecond = demand.framesPerSecond
        statistics.toleratesLoss = shapes.shape.toleratesLoss
        published.withLock { $0 = (demand, statistics) }
    }

    public func stop() {
        isStopped.store(true, ordering: .relaxed)
        newest.withLock { $0 = nil }
        timer.cancel()
        waker.cancel()
        paced.stop()
        queue.async { [self] in
            // 还有帧在里面时就拆，是在考验系统的编码器驱动。它崩了整台 Mac 会重启。
            encoder?.finish()
            (encoder, last) = (nil, nil)
        }
    }

    /// 换画质或帧率。码率和丢包的估计只在换线路时才重来。
    public func apply(_ new: Settings) {
        queue.async { [self] in
            guard new != settings, !isStopped.load(ordering: .relaxed) else { return }
            if new.isLocal != settings.isLocal {
                rate.reset(limits: new.limits(toleratesLoss: false))
                pace = PaceController(isLocal: new.isLocal, targetBitsPerSecond: rate.bitsPerSecond, share: new.share)
                shapes = StreamShapePlanner(isLocal: new.isLocal)
                applyBitRate()
            } else if new.share != settings.share {
                rate.changeShare(by: new.share / settings.share, limits: new.limits(toleratesLoss: shapes.shape.toleratesLoss))
                pace.changeShare(to: new.share, targetBitsPerSecond: rate.bitsPerSecond)
                applyBitRate()
            }
            shapes.staysTolerant = new.staysEconomical
            settings = new
            governor = FrameRateGovernor(target: new.framesPerSecond)
            dueCounter = FrameThrottle(framesPerSecond: new.framesPerSecond)
            updateDemand()
            pump()
        }
    }

    /// 手上的画面已经不能代表屏幕了（锁屏、换屏、采集出错）。新画面到之前什么都不发，免得把旧桌面当成现在的给人看。
    public func forgetPicture() {
        newest.withLock { $0 = nil }
        queue.async { self.last = nil }
    }

    /// 采集到一帧。编码器忙时只留最新的。
    public func submit(_ frame: VideoFrame) {
        newest.withLock { waiting in
            var frame = frame
            // 前面没来得及编的变化，都落到这一张上。
            frame.changedShare += waiting?.changedShare ?? 0
            waiting = frame
        }
        queue.async { [self] in
            let now = LinkClock.now()
            if dueCounter.take(at: now) == nil { governor.frameDue(at: now) }
            pump()
        }
    }

    /// 在实时通道的接收队列上调用。返回 false 表示这个包不归画面管。
    @discardableResult
    public func handle(_ packet: RealtimeLink.Packet) -> Bool {
        switch packet.kind {
        case .feedback, .resend, .ping, .pong: break
        default: return false
        }
        guard let message = try? RealtimeMessage(packet.payload) else { return true }
        switch message {
        case .ping(let sentAt, _, _):
            link.send(.pong(pingSentAt: sentAt, receivedAt: packet.receivedAt, sentAt: LinkClock.now()))
        case .pong(let sentAt, let receivedAt, let repliedAt):
            queue.async {
                self.clock.record(sent: sentAt, remoteReceived: receivedAt, remoteSent: repliedAt, received: packet.receivedAt)
                self.recovery.answered(pingSentAt: sentAt, at: packet.receivedAt)
            }
        case .feedback(let feedback):
            queue.async {
                self.heardAt = packet.receivedAt
                // 换了更近的路，后发的回报会先到。迟到的那份说的是以前的路，照它降码率，画面就白白糊上一阵。
                guard packet.counter >= self.latestFeedback else { return }
                self.latestFeedback = packet.counter
                self.adapt(to: feedback)
            }
        case .resend(let epoch, let requests):
            queue.async { self.resend(requests, epoch: epoch) }
        default: break
        }
        return true
    }

    // MARK: 根据回报调整

    private var roundTrip: UInt64 { clock.roundTrip ?? (settings.isLocal ? 5_000 : 60_000) }

    private func adapt(to feedback: RealtimeMessage.Feedback) {
        guard !isStopped.load(ordering: .relaxed) else { return }
        let now = LinkClock.now(), before = rate.bitsPerSecond
        queueDelay = UInt64(feedback.flow.queueDelay)
        rate.update(feedback.flow, at: now, roundTrip: roundTrip)
        let shape = shapes.update(bitsPerSecond: rate.bitsPerSecond, isIdle: rate.isIdle, roundTrip: roundTrip,
                                  loss: rate.smoothedLoss, recentLoss: rate.recentLoss, recentWidth: rate.recentWidth(at: now), at: now)
        let limits = settings.limits(toleratesLoss: shape.toleratesLoss)
        if limits != rate.limits {
            rate.changeLimits(to: limits)
            pace = PaceController(isLocal: settings.isLocal && !shape.toleratesLoss, targetBitsPerSecond: rate.bitsPerSecond, share: settings.share)
        }
        if abs(rate.bitsPerSecond - appliedBitRate) * 50 > appliedBitRate || (rate.bitsPerSecond != before && rate.bitsPerSecond == rate.limits.ceiling) { applyBitRate() }
        pace.update(feedback.flow, targetBitsPerSecond: rate.bitsPerSecond, at: now)
        paced.setPace(bitsPerSecond: pace.bitsPerSecond, burstBytes: pace.burstBytes)
        updateDemand()
        if feedback.epoch == epoch {
            need = feedback.need
            if let decoded = feedback.decoded { confirmed += ledger.confirm(decoded) }
        }
        pump()
    }

    private var appliedBitRate = 1

    private func applyBitRate() {
        appliedBitRate = rate.bitsPerSecond
        do { try encoder?.setBitRate(rate.bitsPerSecond) } catch { needsNewSession = true }
    }

    private func updateDemand() {
        let rate = min(governor.framesPerSecond, shapes.shape.maxFramesPerSecond ?? .max)
        let wanted = CaptureDemand(maxWidth: shapes.shape.maxWidth, framesPerSecond: rate)
        guard wanted != demand else { return }
        if wanted.maxWidth != demand.maxWidth { resizeAskedAt = LinkClock.now() }
        demand = wanted
        throttle.interval = 1_000_000 / UInt64(rate)
        publish()
        onDemand(wanted)
    }

    /// 按当前节奏发完这么多字节要多少微秒。
    private func sendingTime(_ bytes: Int) -> UInt64 { UInt64(Double(bytes) * 8_000_000 / pace.bitsPerSecond) }

    private func resend(_ requests: [ResendRequest], epoch: UInt8) {
        guard epoch == self.epoch, !isStopped.load(ordering: .relaxed) else { return }
        let now = LinkClock.now()
        for request in requests {
            // 清晰模式补的是两三 MB 的关键帧，缺的包补齐也要几十毫秒，这时再来一张只会更堵。省流模式的刷新帧小，再补一张更快。
            if !shapes.shape.toleratesLoss { recovery.resending(recoveryPoint: request.frame, at: now) }
            guard sendingTime(paced.resendBacklogBytes) <= Self.maxResendBacklog else { return }
            guard let (burst, indices) = history.packets(for: request, at: now, roundTrip: roundTrip + queueDelay) else { continue }
            counts.resentPackets += indices.count
            paced.resend(burst, indices: indices)
            history.postpone(indices, of: request.frame, until: now + sendingTime(paced.resendBacklogBytes))
        }
    }

    // MARK: 编码

    private func tick() {
        guard !isStopped.load(ordering: .relaxed) else { return }
        let now = LinkClock.now()
        // 静止时没有后续帧，主控端靠这个小包发现最后一帧丢了。它自己也可能丢，所以要一直重复。
        let latest = announced.withLock { latest -> (epoch: UInt8, frame: FrameID, at: UInt64)? in
            guard let current = latest, now &- current.at >= Self.heartbeat else { return nil }
            latest?.at = now
            return current
        }
        if let latest { link.send(.ping(sentAt: now, latestFrame: latest.frame, epoch: latest.epoch)) }
        updateDemand()
        publish()
        pump()
    }

    private func wake(after delay: UInt64) {
        let at = LinkClock.now() + delay
        if let wakeAt, wakeAt <= at { return }
        wakeAt = at
        // `asyncAfter` 会被系统推迟几毫秒到上百毫秒，这里等的常常就是动画的最后一帧。
        waker.schedule(deadline: .now() + .microseconds(Int(delay)), leeway: .nanoseconds(0))
    }

    /// 现在该编什么就编什么。任何可能改变答案的事情发生后都要调用。
    private func pump() {
        // 高刷新率时单帧耗时接近帧间隔，要允许两帧同时在编码器里。
        guard !isStopped.load(ordering: .relaxed), encodingSince.count < (demand.framesPerSecond > 90 ? 2 : 1) else { return }
        let now = LinkClock.now()
        guard let heardAt, now < heardAt + Self.silence else { return }
        if now < retryAt { return wake(after: retryAt - now) }
        // 上一帧还没发完就先不编：编出来也只是排队，轮到它时已经旧了。
        guard sendingTime(paced.backlogBytes) <= Self.maxBacklog else { return wake(after: 5_000) }

        let hasNew = newest.withLock { $0 != nil }
        guard hasNew || last != nil else { return }
        let action = isRecoveryInFlight ? .nothing : recovery.plan(for: need, at: now, roundTrip: roundTrip + queueDelay)
        if hasNew {
            if action == .nothing, let wait = throttle.take(at: now) { return wake(after: wait) }
            guard let frame = newest.withLock({ $0.take() }) else { return }
            changedAt = now
            encode(frame, action, isRepeat: false, at: now)
        } else if let last {
            if action == .nothing {
                guard isLastUnsent || !refinement.isSharp else { return }
                let still = now &- changedAt
                if !isLastUnsent, still < Self.stillAfter { return wake(after: Self.stillAfter - still) }
                if let wait = throttle.take(at: now) { return wake(after: wait) }
            }
            encode(VideoFrame(pixels: last.pixels, capturedAt: now), action, isRepeat: true, at: now)
        }
    }

    private func encode(_ frame: VideoFrame, _ action: RecoveryPlanner.Action, isRepeat: Bool, at now: UInt64) {
        var tolerant = shapes.shape.toleratesLoss
        // 默认码控不看帧率，写成固定值，改帧率时就不用换会话。
        var wanted = EncoderSettings(width: frame.width, height: frame.height, framesPerSecond: tolerant ? demand.framesPerSecond : 60,
                                     rateControl: tolerant ? .lossTolerant : .fast, color: PictureColor(of: frame.pixels))
        // 码控、帧率和尺寸一起变，新尺寸的画面却要晚几十毫秒才到。先照旧编，到了一起换：换一次就要发一张关键帧，弱线路上会卡一下。
        if action == .nothing, !needsNewSession, let resizeAskedAt, now &- resizeAskedAt < Self.maxResizeWait, let old = encoder?.settings, (old.width, old.height) == (wanted.width, wanted.height) {
            (wanted.rateControl, wanted.framesPerSecond) = (old.rateControl, old.framesPerSecond)
            tolerant = old.rateControl == .lossTolerant
        }
        let isReplacing = encoder?.settings != wanted || needsNewSession
        // 旧会话里还有帧没出来时先等，两代的帧不能交错。它出来后会再走到这里。
        if isReplacing, !encodingSince.isEmpty {
            (last, isLastWaiting) = (frame, true)
            return
        }
        // 往下随时可能卡住，先让外面知道是从什么时候开始等的。
        encodingSince.append(now)
        publish()
        last = frame
        guard let encoder = isReplacing ? startSession(wanted, at: now) : encoder else {
            encodingSince.removeLast()
            return
        }
        if action != .nothing { isRecoveryInFlight = true }
        if !isRepeat { unsentChange += frame.changedShare }
        // 恢复用的帧要从更早的画面算起，按整屏都变了估计。
        let changed = action == .nothing ? min(1, unsentChange) : 1
        let minQuantizer = tolerant && changed > 0 ? ChangeQuality.minQuantizer(changedPixels: changed * Double(frame.width * frame.height), bitsPerSecond: rate.bitsPerSecond) : nil
        let request = VideoEncoder.Request(recovery: action == .nothing ? .none : action == .keyFrame ? .keyFrame : .refreshReference, confirmedReferences: confirmed, minQuantizer: minQuantizer)
        confirmed = []
        encoder.encode(frame, request: request) { [weak self] output in
            guard let self else { return }
            queue.async { self.finish(output, of: frame, isRepeat: isRepeat, isRecovery: action != .nothing, isCoarse: minQuantizer != nil, startedAt: now) }
        }
    }

    private func startSession(_ wanted: EncoderSettings, at now: UInt64) -> (any VideoEncoding)? {
        if encoder?.settings == wanted { rotation?.renewed(at: now) } else { rotation = EncoderRotation(maxFrames: wanted.maxFramesPerSession) }
        encoder = nil
        do {
            encoder = try makeEncoder(wanted, rate.bitsPerSecond)
        } catch {
            isLastUnsent = true
            failed(error as? VideoError ?? VideoError(action: String(localized: "创建编码器"), status: -1), at: now)
            return nil
        }
        appliedBitRate = rate.bitsPerSecond
        needsNewSession = false
        epoch &+= 1
        nextID = FrameID(0)
        need = .nothing
        recovery = RecoveryPlanner()
        ledger.reset()
        confirmed = []
        history.removeAll()
        paced.discardPending()
        refinement = StillPictureRefinement()
        unsentChange = 1
        counts.sessions += 1
        (counts.width, counts.height) = (wanted.width, wanted.height)
        return encoder
    }

    private func failed(_ error: VideoError, at now: UInt64) {
        failures += 1
        needsNewSession = true
        retryAt = now + min(5_000_000, 100_000 << UInt64(min(failures, 6)))
        if failures == 3 { onProblem(error) }
        wake(after: retryAt - now)
    }

    private func finish(_ output: VideoEncoder.Output, of frame: VideoFrame, isRepeat: Bool, isRecovery: Bool, isCoarse: Bool, startedAt: UInt64) {
        // 说好每帧只报一次，但报错和回调是系统的两条路。万一多报一次，不能让整个进程跟着崩。
        if !encodingSince.isEmpty { encodingSince.removeFirst() }
        if isRecovery { isRecoveryInFlight = false }
        guard !isStopped.load(ordering: .relaxed) else { return }
        let now = LinkClock.now(), elapsed = now &- startedAt
        switch output {
        case .frame(let video):
            failures = 0
            isLastUnsent = isLastWaiting
            unsentChange = 0
            governor.frameEncoded()
            counts.encodeMicroseconds = elapsed
            counts.frames += 1
            if isRepeat { counts.repeats += 1 }
            if isCoarse { counts.coarse += 1 }
            if video.isKeyFrame { counts.keyFrames += 1 } else if video.isRecoveryPoint { counts.refreshes += 1 }
            send(video, capturedAt: frame.capturedAt, at: now)
            refinement.sent(bytes: video.bytes.count, isRepeat: isRepeat, isCoarse: isCoarse, isRecovery: isRecovery)
        case .skipped:
            // 码控说这会儿没有额度。如果画面正好停在这一帧，不补发对方就永远看不到它。
            counts.skipped += 1
            isLastUnsent = true
        case .failed(let error):
            isLastUnsent = true
            failed(error, at: now)
        }
        isLastWaiting = false
        if rotation?.record(encodeTime: elapsed, at: now) == true { needsNewSession = true }
        publish()
        pump()
    }

    private func send(_ video: EncodedVideo, capturedAt: UInt64, at now: UInt64) {
        let id = nextID, epoch = epoch
        let outgoing = OutgoingFrame(epoch: epoch, id: id, isRecoveryPoint: video.isRecoveryPoint, isKeyFrame: video.isKeyFrame, capturedAt: capturedAt, bytes: video.bytes)
        guard let burst = FramePacketizer.packetize(outgoing, expectedLoss: rate.expectedLoss) else {
            return failed(VideoError(action: String(localized: "切分画面"), status: OSStatus(video.bytes.count)), at: now)
        }
        nextID = id.next
        counts.bytes += video.bytes.count
        rate.frameEncoded(bytes: video.bytes.count)
        if let token = video.referenceToken { ledger.record(token: token, for: id) }
        if video.isRecoveryPoint { recovery.sending(recoveryPoint: id) }
        history.remember(burst, for: id)
        // 对方看到这一帧时，这边的数字应该已经算上它了。
        publish()
        paced.enqueue(burst) { [weak self] in
            guard let self else { return }
            let sentAt = LinkClock.now()
            announced.withLock { $0 = (epoch, id, sentAt) }
            link.send(.ping(sentAt: sentAt, latestFrame: id, epoch: epoch))
            queue.async {
                if video.isRecoveryPoint, epoch == self.epoch { self.recovery.sent(recoveryPoint: id, at: sentAt) }
                self.pump()
            }
        }
    }
}

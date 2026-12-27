/// 主控端向被控端要什么来恢复画面。会随每次反馈重复发送，直到恢复为止。
public enum RecoveryNeed: Equatable, Sendable {
    case nothing
    /// 从这一帧起断档，给一帧只依赖已确认画面的就行。
    case refresh(since: FrameID)
    /// 解码器已经坏掉，或者还没有任何画面，只有关键帧能救。
    case keyFrame(since: FrameID)
}

/// 决定哪些帧能喂给解码器。
///
/// 断档后只放行可恢复帧：把解不开的帧喂进去，解码器会一直报 -12909，
/// 之后连参考帧刷新都救不回来，只剩关键帧（2026-12-25 实测）。
public struct RecoveryGate: Sendable {
    public private(set) var need: RecoveryNeed = .keyFrame(since: FrameID(0))

    public init() {}

    public mutating func frameLost(_ frame: FrameID) {
        // 已经在等恢复时保留最早的断档位置，被控端靠它判断补发的那帧算不算数。
        if need == .nothing { need = .refresh(since: frame) }
    }

    /// 解码器拒绝了一帧。它的内部状态已经不可信。
    public mutating func decoderFailed(at frame: FrameID) { need = .keyFrame(since: frame) }

    public mutating func admit(_ header: VideoPacketHeader) -> Bool {
        switch need {
        case .nothing:
            return true
        case .refresh:
            guard header.isRecoveryPoint else { return false }
        case .keyFrame:
            guard header.isKeyFrame else { return false }
        }
        need = .nothing
        return true
    }
}

/// 被控端：同一处断档只补发一次，补发的帧自己也丢了才再发。
///
/// 对方在补发的帧到齐之前会一直说「还要」。窄线路上一张关键帧要走半秒多，只按往返时间估计它到没到，
/// 会一张接一张地补，越补越堵（实测 2 Mbps 的线路因此两秒多才出第一张画面）。所以等对方回了这帧之后的探测包才算到。
public struct RecoveryPlanner: Sendable {
    public enum Action: Equatable, Sendable { case nothing, refreshReference, keyFrame }

    private struct Sent {
        var frame: FrameID
        /// 整帧发完的时刻，nil 表示还在发。
        var sentAt: UInt64?
        /// 知道这帧已经走完全程的时刻，中间丢没丢包另说。
        var arrivedAt: UInt64?
    }

    /// 这么久都没有回音，那就是断过网，不再等。
    private static let longest: UInt64 = 1_000_000

    private var last: Sent?
    private var refreshesWithoutSuccess = 0

    public init() {}

    /// - Parameter roundTrip: 要算上在路上排队的时间。
    public mutating func plan(for need: RecoveryNeed, at now: UInt64, roundTrip: UInt64) -> Action {
        let since: FrameID, wantsKey: Bool
        switch need {
        case .nothing:
            refreshesWithoutSuccess = 0
            return .nothing
        case .refresh(let frame): (since, wantsKey) = (frame, false)
        case .keyFrame(let frame): (since, wantsKey) = (frame, true)
        }
        if let last, !since.isNewer(than: last.frame), isUnderway(last, at: now, roundTrip: roundTrip) { return .nothing }
        if wantsKey || refreshesWithoutSuccess >= 3 { return .keyFrame }
        refreshesWithoutSuccess += 1
        return .refreshReference
    }

    private func isUnderway(_ sent: Sent, at now: UInt64, roundTrip: UInt64) -> Bool {
        guard let sentAt = sent.sentAt else { return true }
        // 到了之后还要留出解码、重发一次、再告诉我们的时间。
        if let arrivedAt = sent.arrivedAt { return now &- arrivedAt < roundTrip + 30_000 }
        return now &- sentAt < Self.longest
    }

    public mutating func sending(recoveryPoint frame: FrameID) { last = Sent(frame: frame) }

    /// 整帧都发完了。
    public mutating func sent(recoveryPoint frame: FrameID, at now: UInt64) {
        guard last?.frame == frame else { return }
        last?.sentAt = now
    }

    /// 对方回了 `sentAt` 时发出的探测包，在它之前发的都已经走完了。
    public mutating func answered(pingSentAt: UInt64, at now: UInt64) {
        guard let sentAt = last?.sentAt, pingSentAt >= sentAt, last?.arrivedAt == nil else { return }
        last?.arrivedAt = now
    }

    /// 对方还在要这帧缺的包，说明没放弃它，重新留出时间。
    public mutating func resending(recoveryPoint frame: FrameID, at now: UInt64) {
        guard last?.frame == frame, last?.arrivedAt != nil else { return }
        last?.arrivedAt = now
    }
}

/// 主控端确认已成功解码的帧：最新一帧，加上它之前 64 帧的位图。
public struct DecodedFrames: Equatable, Sendable {
    public private(set) var latest: FrameID
    /// 第 i 位对应 latest 往前第 i+1 帧。
    public private(set) var earlier: UInt64

    public init(latest: FrameID, earlier: UInt64 = 0) {
        self.latest = latest
        self.earlier = earlier
    }

    public mutating func insert(_ frame: FrameID) {
        let step = frame.distance(from: latest)
        if step > 0 {
            earlier = step > 64 ? 0 : (step == 64 ? 0 : earlier << UInt64(step)) | (1 << UInt64(step - 1))
            latest = frame
        } else if step < 0, step >= -64 {
            earlier |= 1 << UInt64(-step - 1)
        }
    }

    public func contains(_ frame: FrameID) -> Bool {
        let back = latest.distance(from: frame)
        if back == 0 { return true }
        return back > 0 && back <= 64 && earlier & (1 << UInt64(back - 1)) != 0
    }
}

/// 被控端：记住每个长期参考帧的令牌，只有对方**解码成功**后才告诉编码器可以引用。
/// 收到就确认是错的：收到但解不开的帧会被当成参考，刷新出来的帧照样解不开（2026-12-25 实测）。
public struct ReferenceLedger: Sendable {
    private var waiting: [(frame: FrameID, token: Int64)] = []

    public init() {}

    public mutating func record(token: Int64, for frame: FrameID) {
        waiting.append((frame, token))
        if waiting.count > 128 { waiting.removeFirst(waiting.count - 128) }
    }

    /// 返回这次新确认的令牌。
    public mutating func confirm(_ decoded: DecodedFrames) -> [Int64] {
        let confirmed = waiting.filter { decoded.contains($0.frame) }.map(\.token)
        waiting.removeAll { decoded.contains($0.frame) || decoded.latest.distance(from: $0.frame) > 64 }
        return confirmed
    }

    public mutating func reset() { waiting.removeAll() }
}

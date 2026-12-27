/// 收齐的一帧。
public struct AssembledFrame: Sendable {
    public var header: VideoPacketHeader
    public var bytes: [UInt8]
    public var firstPacketAt: UInt64
    public var completedAt: UInt64
    /// 靠冗余补回来的包数。
    public var repairedShards: Int

    public var id: FrameID { header.frame }
}

/// 请对方重发的包。
public struct ResendRequest: Equatable, Sendable {
    public var frame: FrameID
    /// 空表示整帧一个包都没收到。
    public var shards: [UInt16]

    public init(frame: FrameID, shards: [UInt16]) {
        self.frame = frame
        self.shards = shards
    }
}

/// 把乱序、重复、有丢失的包拼回按顺序的帧。时间单位都是微秒，由调用方传入。
///
/// 冗余补不齐时先请对方重发，超过 `patience` 还没到才宣布丢失。
public struct FrameAssembler {
    public enum Event: Sendable {
        /// 画面换代了。之前的解码状态全部作废，从新一代的关键帧开始。
        case restarted(epoch: UInt8)
        case frame(AssembledFrame)
        /// 从这一帧起出现断档，等不到了。
        case lost(FrameID)
    }

    public struct Counters: Equatable, Sendable {
        public var packets = 0, duplicates = 0, late = 0, malformed = 0
        public var frames = 0, lostFrames = 0, repairedShards = 0
    }

    /// 发现断档后还愿意等多久。
    public var patience: Patience
    public private(set) var counters = Counters()

    public private(set) var epoch: UInt8?
    /// 换代后还没告诉调用方。
    private var hasRestarted = false
    private var next: FrameID?
    private var announced: FrameID?
    private var partial: [FrameID: PartialFrame] = [:]
    private var ready: [FrameID: AssembledFrame] = [:]
    private var gapSince: UInt64?
    private var newestSeen: FrameID?
    private var chases: [FrameID: Chase] = [:]

    private struct Chase {
        var noticedAt: UInt64
        var askedAt: UInt64?
    }

    private static let maxPending = 64
    /// 同时缺这么多帧就是断过网了。全部重发比补一帧新画面贵得多，还会堵住新画面。
    private static let hopelessFrames = 6
    /// 刚发现缺包时先等一下，可能只是乱序。
    private static let reorderGrace: UInt64 = 2_000

    public struct Patience: Equatable, Sendable {
        public var frame: UInt64
        /// 大帧丢了，换来的是另一个同样大的帧，不如多等一次重发。
        public var largeFrame: UInt64

        public init(frame: UInt64, largeFrame: UInt64) {
            self.frame = frame
            self.largeFrame = largeFrame
        }

        /// 局域网等不起太久；外出时至少要容得下一次重发的来回，路上在排队的话重发的包也得跟着排。
        public init(roundTrip: UInt64, queueDelay: UInt64 = 0, isLocal: Bool) {
            if isLocal {
                self.init(frame: 35_000, largeFrame: min(60_000, max(40_000, roundTrip * 4 + 30_000)))
            } else {
                let both = roundTrip * 5 / 2 + 30_000 + queueDelay
                self.init(frame: both, largeFrame: both)
            }
        }
    }

    private static let largeFrameShards = 80
    /// 包一直在到，也最多等这么多倍的 `patience`。
    private static let longestWait: UInt64 = 4

    public init(patience: Patience = Patience(roundTrip: 5_000, isLocal: true)) { self.patience = patience }

    /// 有断档时要密集地调用 `tick` 和 `resendRequests`。
    public var isWaiting: Bool { gapSince != nil }

    public mutating func accept(_ packet: UnsafeRawBufferPointer, at now: UInt64) -> [Event] {
        guard let header = VideoPacketHeader(packet) else {
            counters.malformed += 1
            return []
        }
        counters.packets += 1
        guard enter(epoch: header.epoch) else {
            counters.late += 1
            return []
        }
        if let next, next.isNewer(than: header.frame) {
            counters.late += 1
            return []
        }
        guard ready[header.frame] == nil else {
            counters.duplicates += 1
            return []
        }
        if newestSeen.map({ header.frame.isNewer(than: $0) }) ?? true { newestSeen = header.frame }
        if partial[header.frame] == nil {
            guard let fresh = PartialFrame(header: header, at: now) else {
                counters.malformed += 1
                return []
            }
            partial[header.frame] = fresh
            dropOldestIfCrowded()
        }
        let shard = UnsafeRawBufferPointer(rebasing: packet[VideoPacketHeader.size...])
        switch partial[header.frame]?.insert(shard, header: header, at: now) {
        case .duplicate: counters.duplicates += 1
        case .mismatch: counters.malformed += 1
        case .complete:
            if let done = partial.removeValue(forKey: header.frame)?.finish(at: now) {
                counters.repairedShards += done.repairedShards
                ready[header.frame] = done
            }
        case .stored, nil: break
        }
        return drain(at: now)
    }

    /// 被控端每发完一帧就告知编号。画面静止时没有后续帧，不靠它就发现不了最后一帧丢了。
    public mutating func announce(latest frame: FrameID, epoch: UInt8, at now: UInt64) -> [Event] {
        guard enter(epoch: epoch) else { return [] }
        if announced.map({ frame.isNewer(than: $0) }) ?? true { announced = frame }
        return drain(at: now)
    }

    /// 没有新包到达时也要定期调用，让等待超时生效。
    public mutating func tick(at now: UInt64) -> [Event] { drain(at: now) }

    /// 现在该请对方重发哪些包。只问已经发完的帧，还在路上的不算缺。
    public mutating func resendRequests(at now: UInt64, roundTrip: UInt64) -> [ResendRequest] {
        guard var frame = next, let newest = newestKnownFrame(), !isHopeless(from: frame) else { return [] }
        var requests: [ResendRequest] = []
        // 编号正好差半圈时谁也不比谁新，不能只看有没有越过最新的那帧，那样要数二十亿帧。
        while newest.distance(from: frame) >= 0, requests.count < 32 {
            defer { frame = frame.next }
            guard ready[frame] == nil, isFullySent(frame) else { continue }
            var chase = chases[frame] ?? Chase(noticedAt: now, askedAt: nil)
            defer { chases[frame] = chase }
            guard now &- chase.noticedAt >= Self.reorderGrace else { continue }
            if let asked = chase.askedAt, now &- asked < roundTrip * 5 / 4 + 4_000 { continue }
            chase.askedAt = now
            requests.append(ResendRequest(frame: frame, shards: partial[frame]?.wantedShards() ?? []))
        }
        return requests
    }

    private func isHopeless(from wanted: FrameID) -> Bool {
        guard let newest = newestKnownFrame() else { return false }
        return newest.distance(from: wanted) + 1 - ready.count > Self.hopelessFrames
    }

    private func isFullySent(_ frame: FrameID) -> Bool {
        if let announced, !frame.isNewer(than: announced) { return true }
        return newestSeen.map { $0.isNewer(than: frame) } ?? false
    }

    private func newestKnownFrame() -> FrameID? {
        guard let newestSeen, let announced else { return newestSeen ?? announced }
        return announced.isNewer(than: newestSeen) ? announced : newestSeen
    }

    /// 切换到更新的编码器世代。旧世代的包返回 false。
    private mutating func enter(epoch new: UInt8) -> Bool {
        if let epoch {
            if epoch == new { return true }
            guard Int8(bitPattern: new &- epoch) > 0 else { return false }
        }
        epoch = new
        hasRestarted = true
        // 每一代都从 0 号关键帧开始，所以它丢了也发现得了；不然画面会一直停着，谁也不知道缺了东西。
        next = FrameID(0)
        announced = nil
        newestSeen = nil
        gapSince = nil
        chases.removeAll()
        partial.removeAll()
        ready.removeAll()
        return true
    }

    private mutating func drain(at now: UInt64) -> [Event] {
        var events: [Event] = []
        if hasRestarted, let epoch {
            hasRestarted = false
            events.append(.restarted(epoch: epoch))
        }
        while let wanted = next {
            if let frame = ready.removeValue(forKey: wanted) {
                counters.frames += 1
                events.append(.frame(frame))
                advance(to: wanted.next)
                continue
            }
            // 后面已有完整的可恢复帧：它不依赖断档的部分，直接跳过去。
            if let jump = oldestReadyRecoveryPoint() {
                reportLoss(from: wanted, to: jump, into: &events)
                continue
            }
            guard let known = nextKnownFrame(after: wanted) else {
                gapSince = nil
                return events
            }
            // 收包线程和定时器各自先看表、再抢锁，时间可能倒退几微秒，不能算成已经等了很久。
            let since = min(now, gapSince ?? now)
            gapSince = since
            let limit = isHopeless(from: wanted) ? 0 : (partial[wanted]?.totalShards ?? 0) > Self.largeFrameShards ? patience.largeFrame : patience.frame
            // 缺的包还在陆续到就接着等：窄线路上补一张大画面要走很久，这时放弃等于从头再来。
            let quietSince = min(now, max(since, partial[wanted]?.lastArrival ?? since))
            guard now &- quietSince >= limit || now &- since >= limit * Self.longestWait else { return events }
            reportLoss(from: wanted, to: known, into: &events)
        }
        return events
    }

    private mutating func reportLoss(from first: FrameID, to resume: FrameID, into events: inout [Event]) {
        counters.lostFrames += max(1, resume.distance(from: first))
        events.append(.lost(first))
        advance(to: resume)
    }

    private mutating func advance(to frame: FrameID) {
        next = frame
        gapSince = nil
        if !partial.isEmpty { partial = partial.filter { !frame.isNewer(than: $0.key) } }
        if !ready.isEmpty { ready = ready.filter { !frame.isNewer(than: $0.key) } }
        if !chases.isEmpty { chases = chases.filter { !frame.isNewer(than: $0.key) } }
    }

    private func oldestReadyRecoveryPoint() -> FrameID? {
        guard !ready.isEmpty else { return nil }
        return ready.values.filter(\.header.isRecoveryPoint).map(\.id).min { $1.isNewer(than: $0) }
    }

    /// 「wanted 早就该到了」的证据：出现了比它新的帧，或者对方声明已经发到它之后。
    private func nextKnownFrame(after wanted: FrameID) -> FrameID? {
        var candidates = Array(ready.keys) + Array(partial.keys)
        if let announced, !wanted.isNewer(than: announced) { candidates.append(announced.next) }
        return candidates.filter { $0.isNewer(than: wanted) }.min { $1.isNewer(than: $0) }
    }

    private mutating func dropOldestIfCrowded() {
        while partial.count > Self.maxPending, let oldest = partial.keys.min(by: { $1.isNewer(than: $0) }) {
            partial.removeValue(forKey: oldest)
        }
    }
}

/// 还没收齐的一帧。
private struct PartialFrame {
    enum Insertion { case stored, duplicate, mismatch, complete }

    private let header: VideoPacketHeader
    private let layout: ShardLayout
    private let startedAt: UInt64
    private(set) var lastArrival: UInt64
    private var storage: [UInt8]
    private var present: [Bool]
    /// 每个纠错块还差几个包才能还原。
    private var shortfall: [Int]
    private var openBlocks: Int

    var totalShards: Int { layout.totalShards }

    init?(header: VideoPacketHeader, at now: UInt64) {
        guard let layout = header.layout else { return nil }
        self.header = header
        self.layout = layout
        startedAt = now
        lastArrival = now
        storage = [UInt8](repeating: 0, count: layout.totalShards * layout.shardSize)
        present = [Bool](repeating: false, count: layout.totalShards)
        shortfall = (0..<layout.blocks).map { layout.dataShards(inBlock: $0).count }
        openBlocks = layout.blocks
    }

    mutating func insert(_ shard: UnsafeRawBufferPointer, header other: VideoPacketHeader, at now: UInt64) -> Insertion {
        var expected = header
        expected.shard = other.shard
        guard expected == other, shard.count == layout.shardSize else { return .mismatch }
        let index = Int(other.shard)
        guard !present[index] else { return .duplicate }
        present[index] = true
        lastArrival = now
        let size = layout.shardSize
        storage.withUnsafeMutableBytes { ($0.baseAddress! + index * size).copyMemory(from: shard.baseAddress!, byteCount: size) }
        let block = (index < layout.dataShards ? index : index - layout.dataShards) % layout.blocks
        shortfall[block] -= 1
        if shortfall[block] == 0 { openBlocks -= 1 }
        return openBlocks == 0 ? .complete : .stored
    }

    /// 每个纠错块缺几个就要几个，优先要数据包。
    func wantedShards() -> [UInt16] {
        (0..<layout.blocks).flatMap { block -> [UInt16] in
            guard shortfall[block] > 0 else { return [] }
            let all = layout.dataShards(inBlock: block) + layout.parityShards(inBlock: block).map { layout.dataShards + $0 }
            return all.filter { !present[$0] }.prefix(shortfall[block]).map { UInt16($0) }
        }
    }

    consuming func finish(at now: UInt64) -> AssembledFrame? {
        var repaired = 0
        let size = layout.shardSize, layout = layout, present = present
        let ok = storage.withUnsafeMutableBytes { raw -> Bool in
            let base = raw.baseAddress!
            for block in 0..<layout.blocks {
                let columns = layout.dataShards(inBlock: block)
                let missing = columns.indices.filter { !present[columns[$0]] }
                guard !missing.isEmpty else { continue }
                let parity = layout.parityShards(inBlock: block).enumerated().compactMap { row, shard -> (Int, UnsafeMutableRawPointer)? in
                    let position = layout.dataShards + shard
                    return present[position] ? (row, base + position * size) : nil
                }
                guard ErasureCode.repair(missing: missing, dataCount: columns.count, shardSize: size,
                                         data: { base + columns[$0] * size }, parity: parity) else { return false }
                repaired += missing.count
            }
            return true
        }
        guard ok else { return nil }
        storage.removeLast(storage.count - layout.frameBytes)
        return AssembledFrame(header: header, bytes: storage, firstPacketAt: startedAt, completedAt: now, repairedShards: repaired)
    }
}

/// 决定每一刻该放哪一帧声音。收包和取帧的时刻都由调用方传入，单位微秒，必须来自同一个时钟。
///
/// 每个包的「到达偏移」是到达时刻减去编号乘 10 ms，它的起伏就是网络抖动，两台 Mac 不用对时。
/// 取帧的时刻也这样减，得到「播放偏移」。两者之差就是一帧在这里等了多久，也就是缓冲。
public struct AudioJitterBuffer: Sendable {
    public enum Step: Equatable, Sendable {
        /// 放下一帧，空数组是静音。`missing` 是它前面缺了几帧，要先告诉解码器，否则接上的那一下可能很响。
        case play([UInt8], missing: Int)
        /// 没有可放的：重复刚才的声音并淡出，淡完就是静音。
        case conceal
        /// 积压太多：这些帧都要经过解码器，但声音从第一帧直接过渡到最后一帧。
        case skip([[UInt8]])
    }

    public struct Counters: Equatable, Sendable {
        public var concealed = 0, skipped = 0
        /// 补偿也撑不住、真的安静下来的次数。
        public var interruptions = 0
    }

    /// 补偿到第几帧完全淡出。再重复下去只是嗡嗡声。
    public static let concealableFrames = 6

    private static let frame = 10_000
    /// 丢掉的帧最晚要等到后两个包才补得回来。缓冲比这还短，冗余就白带了。
    private static let redundancyDelay = 20_000
    private static let margin = 8_000
    private static let maxTarget = 120_000
    /// 积压比目标多出这么多才跳过，再少就靠变速慢慢追。
    private static let backlogLimit = 60_000
    /// 迟到得比这还久，缓冲开到顶、补偿撑到底也会断，不值得为它抬高延迟。
    private static let hopelessDelay = maxTarget + concealableFrames * frame
    /// 还不了解网络时先按这么大的抖动准备。
    private static let unknownJitter = 40_000
    private static let memory = 30_000_000
    /// 出声时漏掉不到 100 ms 的声音，发送端不补静音，编号就比采集时刻少走这么多。
    private static let maxMismatch = 150_000
    private static let maxStoredFrames = 100
    private static let maxSpeedChange = 0.004

    public private(set) var counters = Counters()
    /// 建议的播放速度，1 是原速。
    public private(set) var speed = 1.0

    /// 收到了还没放的帧。
    private var frames: [Int: [UInt8]] = [:]
    /// 同一帧会随三个包来三次，只有头一次算到达。
    private var arrived = ReplayWindow()
    private var newest: (position: Int, offset: Int, capturedAt: UInt64)?
    /// 断网时攒下的包正一口气涌来，每个都比前一个少晚一大截。
    private var isCatchingUp = false
    /// 每秒一组最早和最晚的到达偏移，保留 30 秒。
    private var arrivals: [(second: Int, earliest: Int, latest: Int)] = []
    /// 到这个时刻才算了解这个网络，nil 表示还没收到过包。
    private var familiarAt: Int?
    private var target = (value: 0, at: 0)

    /// 下一个要放的位置。
    private var next = 0
    private var hasStarted = false
    private var isWaiting = true
    /// 一共取过几次，每次 10 ms。
    private var pulls = 0
    /// 取帧时刻减去取过的时长。声卡一次要一批，同一批里越靠后的取得越早，所以看最近的最小值。
    private var cadence = RecentMinimum()
    /// 上一个有声音的帧之后缺了几帧。
    private var missing = 0
    private var concealedInARow = 0
    /// 刚才放的是静音，或者还没放过声音。
    private var isSilent = true

    public init() {}

    /// 一帧准时到达后至少要在这里等多久，微秒。
    public var buffered: Int { isWaiting ? 0 : max(0, target.value + excess) }

    var storedFrames: Int { frames.count }

    // MARK: 收包

    public mutating func receive(_ packet: AudioPacket, at now: UInt64) {
        let now = Int(truncatingIfNeeded: now), latest = locate(packet)
        if familiarAt == nil { familiarAt = now + Self.memory }
        if let newest, !isWaiting, latest > newest.position, latest < next {
            // 静音时没有包也照样往前走。走过了头就退回来等它。
            next = newest.position + 1
            isWaiting = true
        }
        for (age, bytes) in packet.frames.enumerated() {
            let position = latest - age
            guard arrived.accept(UInt64(position)) else { continue }
            noteArrival(offset: now - position * Self.frame, at: now)
            if position >= next { frames[position] = bytes }
        }
        if latest > newest?.position ?? 0 {
            let offset = now - latest * Self.frame
            isCatchingUp = newest.map { offset < $0.offset - Self.frame / 2 } ?? false
            newest = (latest, offset, packet.capturedAt)
        }
        while frames.count > Self.maxStoredFrames, let oldest = frames.keys.min() { frames[oldest] = nil }
    }

    /// 把会回绕的编号展开成一直往上走的位置。
    private mutating func locate(_ packet: AudioPacket) -> Int {
        if let newest {
            let step = FrameID(packet.sequence).distance(from: FrameID(UInt32(truncatingIfNeeded: newest.position)))
            // 编号和采集时刻对不上，说明对方重新开了流，可能整机重启过、时钟也从头走。一下跳出 30 秒以上，旧数据也都没用了。
            let mismatch = Int(truncatingIfNeeded: packet.capturedAt &- newest.capturedAt) &- step * Self.frame
            if mismatch.magnitude <= Self.maxMismatch, step <= Self.memory / Self.frame { return newest.position + step }
            self.newest = nil
            frames = [:]
            arrived = ReplayWindow()
            forgetTimeline()
            next = 0
            hasStarted = false
            isWaiting = true
            missing += 1
        }
        return 1 << 32 + Int(packet.sequence)
    }

    private mutating func noteArrival(offset: Int, at now: Int) {
        let second = now / 1_000_000
        if let last = arrivals.last, last.second == second {
            arrivals[arrivals.count - 1] = (second, min(last.earliest, offset), max(last.latest, offset))
        } else {
            arrivals.append((second, offset, offset))
            arrivals.removeAll { $0.second + Self.memory / 1_000_000 <= second }
        }
    }

    private mutating func forgetTimeline() {
        arrivals = []
        familiarAt = nil
    }

    private var earliest: Int? { arrivals.map(\.earliest).min() }

    // MARK: 取帧

    /// 声卡需要下一个 10 ms 时调用。
    public mutating func next(at now: UInt64) -> Step {
        let now = Int(truncatingIfNeeded: now)
        cadence.note(now - pulls * Self.frame, at: now)
        defer { pulls += 1 }
        updateTarget(at: now)
        // 这里正缺着，又积压得太多：没有声音可以过渡，和断流后一样，从此刻该放的那一帧接上。
        if frames[next] == nil, !isSilent, excess > Self.backlogLimit { isWaiting = true }
        if isWaiting, !begin(at: now) { return conceal() }
        if isNextSilent {
            // 静音里多一帧少一帧没人听得见，直接对齐目标，不用慢慢变速。宁可多一点，声音再响起时才不会一上来就缺。
            if excess < 0 { return .play([], missing: 0) }
            dropSilence()
        } else if excess > Self.backlogLimit, let step = skipBacklog() {
            return step
        }
        speed = 1 + Self.maxSpeedChange * max(-1, min(1, Double(excess) / Double(Self.frame)))
        return take()
    }

    private var isNextSilent: Bool { frames[next].map(\.isEmpty) ?? isSilent }

    /// 从 `next` 放起的话，缓冲会比目标多出多少，负数表示不够。
    private var excess: Int { excess(from: next) }

    private func excess(from position: Int) -> Int {
        guard let cadence = cadence.value, let earliest else { return 0 }
        return cadence + (pulls - position) * Self.frame - earliest - target.value
    }

    private mutating func updateTarget(at now: Int) {
        var jitter = Self.redundancyDelay
        // 断过网的那一秒，还有网络忽然变快之前，到达偏移都显得特别晚，那不是平时的抖动。
        if let earliest { jitter = arrivals.map { $0.latest - earliest }.filter { $0 <= Self.hopelessDelay }.reduce(jitter, max) }
        if now < familiarAt ?? .max { jitter = max(jitter, Self.unknownJitter) }
        let wanted = min(jitter + Self.margin, Self.maxTarget)
        // 正在出声时目标只能慢慢降：变速一秒只追得回 4 ms，降得更快就成了跳过。
        let slowest = isWaiting || isNextSilent ? 0 : target.value - (now - target.at) * 4 / 1_000
        target = (max(wanted, slowest), now)
    }

    /// 起播，或者断流后接上：等缓冲够了，从此刻该放的那一帧开始。
    private mutating func begin(at now: Int) -> Bool {
        guard let newest, let first = frames.keys.min() else { return false }
        if let earliest, newest.offset - earliest > target.value {
            // 这时接上的话，放的是旧声音，还得一路跳着追。
            guard !isCatchingUp else { return false }
            // 连最新的一帧都来得太晚，说明整条时间线往后移了：对方暂停过，或者换了更慢的网络。不重来就永远追不上。
            forgetTimeline()
            familiarAt = now + Self.memory
            noteArrival(offset: newest.offset, at: now)
            updateTarget(at: now)
        }
        // 只差不到半帧就不再等，否则要白白多补偿一帧。
        let excess = excess(from: first)
        guard excess >= -Self.frame / 2 else { return false }
        // 早该放完的不再放，否则这段延迟会一直留着。
        let due = first + max(0, excess / Self.frame), start = frames.keys.filter { $0 >= due }.min()
        if hasStarted { counters.skipped += frames.count { $0.key < start ?? .max && !$0.value.isEmpty } }
        frames = frames.filter { $0.key >= start ?? .max }
        guard let start else { return false }
        if hasStarted, !isSilent { missing += start - next }
        next = start
        hasStarted = true
        isWaiting = false
        return true
    }

    private mutating func take() -> Step {
        if let bytes = frames.removeValue(forKey: next) {
            next += 1
            concealedInARow = 0
            isSilent = bytes.isEmpty
            // 静音不经过解码器，前面缺的帧数留给下一个有声音的帧。
            guard !bytes.isEmpty else { return .play([], missing: 0) }
            defer { missing = 0 }
            return .play(bytes, missing: missing)
        }
        if isSilent {
            next += 1
            return .play([], missing: 0)
        }
        if frames.isEmpty {
            // 后面什么都没有：停在这里等，来了接着放，不丢内容。
            isWaiting = true
        } else {
            next += 1
            missing += 1
        }
        return conceal()
    }

    private mutating func conceal() -> Step {
        speed = 1
        if !isSilent, concealedInARow < Self.concealableFrames {
            concealedInARow += 1
            counters.concealed += 1
            if concealedInARow == Self.concealableFrames { counters.interruptions += 1 }
        }
        return .conceal
    }

    private mutating func dropSilence() {
        while excess > Self.frame, isNextSilent {
            if frames.removeValue(forKey: next) != nil {
                isSilent = true
                next += 1
            } else {
                next += min(excess / Self.frame, (frames.keys.min() ?? .max) - next)
            }
        }
    }

    private mutating func skipBacklog() -> Step? {
        let count = excess / Self.frame
        guard missing == 0, count < frames.count else { return nil }
        let passed = (next...next + count).compactMap { frames[$0] }
        guard passed.count == count + 1, !passed.contains([]) else { return nil }
        next += count + 1
        frames = frames.filter { $0.key >= next }
        counters.skipped += count
        speed = 1
        return .skip(passed)
    }
}

/// 最近半秒到一秒里的最小值。
private struct RecentMinimum {
    private var current = Int.max, previous = Int.max
    private var since: Int?

    var value: Int? { min(current, previous) == .max ? nil : min(current, previous) }

    mutating func note(_ value: Int, at now: Int) {
        let age = since.map { now - $0 } ?? .max
        // 隔了很久才又来，前面的都过时了。
        if age >= 500_000 { (previous, current, since) = (age < 1_000_000 ? current : .max, .max, now) }
        current = min(current, value)
    }
}

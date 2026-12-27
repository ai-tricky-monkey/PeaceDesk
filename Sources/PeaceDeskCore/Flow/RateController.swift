/// 被控端根据主控端的回报决定码率，并估计切包时该按多大的丢包率配冗余。
///
/// 以排队延迟为主、丢包为辅：Wi-Fi 和手机网络的随机丢包不代表拥塞，见丢就降会让外出时的画面毫无必要地变糊
/// （系统 QUIC 正是这样垮掉的）。但只看排队会漏掉「只丢不排」的限速器，所以持续丢得很多时也要降。
///
/// Wi-Fi 还会一阵一阵地变慢，看着和排队一样。每次都当成堵了，码率会一路掉到底，线路其实宽得很。
/// 所以降了以后要看线路是不是真的变窄了：没有就退回去，并记住它平时会抖多高。
public struct RateController: Sendable {
    public struct Limits: Equatable, Sendable {
        public var floor: Int
        public var start: Int
        public var ceiling: Int
        public init(floor: Int, start: Int, ceiling: Int) {
            self.floor = floor
            self.start = start
            self.ceiling = ceiling
        }
        /// 同一局域网。
        public static let local = Limits(floor: 8_000_000, start: 50_000_000, ceiling: 80_000_000)
        /// 外出。起步要低：走中继时对方只替每个客户端排 32 个包。
        public static let away = Limits(floor: 1_000_000, start: 5_000_000, ceiling: 20_000_000)

        /// 几路画面走同一条线路时，每路照自己那一份来。都照整条线路来的话，先开的会把后开的挤到只剩几兆，还一直丢包。
        public func scaled(by share: Double) -> Limits {
            Limits(floor: Int(Double(floor) * share), start: Int(Double(start) * share), ceiling: Int(Double(ceiling) * share))
        }
    }

    public private(set) var limits: Limits
    public private(set) var bitsPerSecond: Int
    public private(set) var smoothedLoss = 0.0
    /// 最近十来秒里丢了几成。画面没动时一份回报只有五六个包，丢一个就占两成，照每份回报的比例去平均会高得离谱。
    public var recentLoss: Double { recentPackets == 0 ? 0 : recentLost / recentPackets }
    /// 拿来判断线路装不装得下。眼下和最近十来秒都丢得多才算：只看眼下，打字时丢一个包就像丢了两成；只看十来秒，断过一次网要等很久才肯涨。
    private var steadyLoss: Double { min(smoothedLoss, recentLoss) }
    /// 切包时按这个比例配冗余。
    public private(set) var expectedLoss = 0.0
    /// 画面几乎没动，发得这么少，收到多少都说明不了线路有多宽。
    public private(set) var isIdle = false

    private var lastDecrease: UInt64?
    /// 上次降过之后又涨过。没涨过就还是同一次拥塞。
    private var hasGrown = true
    private var lastUpdate: UInt64?
    private var previous = FlowReport(received: 0, lost: 0, queueDelay: 0, deliveredBitsPerSecond: 0)
    /// 上次拥塞时的码率。靠近它时放慢上探。
    private var knownCeiling: Double?
    private var hasCongested = false
    /// 上次画面在动时堵住，量到线路有多宽。
    private var measured: (at: UInt64, bitsPerSecond: Double)?
    private var recentPeak = 0.0
    private var recentPackets = 0.0, recentLost = 0.0
    /// 上次回报以后编出来的量，比特。
    private var encodedBits = 0.0
    /// 最近一秒的每次回报：和前一次之间编了多少比特，当时编得多快。
    private var recentEncoding: [(at: UInt64, bits: Double, bitsPerSecond: Double)] = []
    /// 这一阵第一次降之前的样子。`sending` 是那时实际在发多快。
    private var beforeDecrease: (at: UInt64, bitsPerSecond: Double, sending: Double, knownCeiling: Double?, hasCongested: Bool, measured: (at: UInt64, bitsPerSecond: Double)?)?
    /// 从那以后收到过的最快速度、见过的最长排队。
    private var fastest = 0.0, longestQueue = 0.0
    /// 这条线路平时会抖多高，微秒。只从证明过不是我们堵的那些里学。
    private var jitter = 0.0

    public init(limits: Limits) {
        self.limits = limits
        bitsPerSecond = limits.start
        if limits != .local { expectedLoss = Self.quietLoss }
    }

    /// 编出了一帧。只有知道编出来多少，才分得清「线路窄，收得慢」和「画面没动，没什么可发」。
    public mutating func frameEncoded(bytes: Int) { encodedBits += Double(bytes) * 8 }

    public mutating func update(_ report: FlowReport, at now: UInt64, roundTrip: UInt64) {
        let elapsed = min(1, Double(now &- (lastUpdate ?? now)) / 1_000_000)
        lastUpdate = now
        // 只看最近四分之一秒。拖着更早的尾巴，滚动刚停、只剩打字的时候还会当成在大量发送。
        let encoded = recentEncoding.reduce(encodedBits) { $1.at &+ 250_000 > now ? $0 + $1.bits : $0 } * 4
        recentEncoding.append((now, encodedBits, encoded))
        recentEncoding.removeAll { $0.at &+ 1_000_000 < now }
        encodedBits = 0
        guard report.received > 0 || report.lost > 0 else { return }
        // 断网一秒后的头一份回报会显示几乎全丢。那是断网，不是这条链路平时就这么差，不能一份回报就把估计拉满。
        smoothedLoss += (min(report.lossRatio, 0.3) - smoothedLoss) * 0.2
        let packets = Double(report.received) + Double(report.lost), kept = 1 - elapsed / 10
        (recentPackets, recentLost) = (recentPackets * kept + packets, recentLost * kept + packets * min(report.lossRatio, 0.3))
        // 往返很短时重发一次只多几毫秒，不必一直背着冗余；往返长时冗余能省掉一整个来回。
        expectedLoss = roundTrip < 15_000 && smoothedLoss < 0.005 ? 0 : max(Self.quietLoss, smoothedLoss * 1.5)

        let delivered = Double(report.deliveredBitsPerSecond), current = Double(bitsPerSecond)
        // 编出来的够到目标的一半，就是目标已经管着它了，不算没动。
        // 不到 1 Mbps 的算没动：打字就是这么多，拿它当线路的宽度，码率会一路跌到底，再从头猛涨。
        isIdle = encoded < current * 0.5 && max(encoded, delivered) < max(1_000_000, max(current, knownCeiling ?? 0) * 0.1)
        recentPeak = max(delivered, recentPeak * (1 - 0.1 * elapsed))
        let before = previous
        previous = report
        // 丢掉很多，收到的速度却没变：线路就这么宽，多发的都被扔了。时断时续的线路收到的速度会忽高忽低。
        // 一份回报里丢了一大半就不等第二份了：对方正要求重发，照原来的速度补，又会丢掉一半。
        let isFlooded = report.lossRatio > 0.5 && report.lost >= 40 && delivered < Double(bitsPerSecond) * 0.5
        // 画面没动时一份回报才几个包，接连两份各丢一个就够这个比例了，发得这么少也谈不上多发。
        let isFull = !isIdle && (isFlooded || min(report.lossRatio, before.lossRatio) > 0.25) && abs(delivered - Double(before.deliveredBitsPerSecond)) < delivered * 0.2
        let queue = Double(report.queueDelay)
        let isQueueing = isFull || queue > max(80_000, jitter) || (queue > max(40_000, jitter) && report.queueDelay > before.queueDelay)
        // 十几秒才滚动一次时，忘得快的话，下一次抖动又会当成堵，码率就回不去了。刚量到过线路窄才忘得快些，免得真堵了还当是抖。
        jitter = max(0, jitter - (recentWidth(at: now) == nil ? 500 : 2_000) * elapsed)
        (fastest, longestQueue) = (max(fastest, delivered), max(longestQueue, queue))

        if queue < 15_000, let old = beforeDecrease {
            beforeDecrease = nil
            // 真排着的队，收到的速度就是线路的宽度，不会比发的快。攒着的包一下子全到了，说明线路宽得很，刚才只是抖了一下。
            if now &- old.at < 1_000_000, steadyLoss < 0.06, fastest >= old.sending * 1.5, old.bitsPerSecond > current {
                jitter = min(200_000, max(jitter, longestQueue * 1.25))
                // 退回去，但先别往上冲：窄线路上堵着时也会抖，一冲又堵。
                (knownCeiling, hasCongested, measured) = (max(old.knownCeiling ?? 0, old.bitsPerSecond), old.hasCongested, old.measured)
                return apply(old.bitsPerSecond)
            }
        }
        if isQueueing || steadyLoss > 0.1 {
            // 降完要等一个来回才看得到效果，期间不重复降。只有丢包、没有排队时更谨慎，每秒最多降一次；画面没动时降了也看不到效果，一样。
            if let lastDecrease, now &- lastDecrease < (isQueueing && !isIdle ? roundTrip + 150_000 : 1_000_000) { return }
            let isDeep = report.queueDelay > 200_000
            // 队列正在变短，说明降得够了，等它排空。这时还满着，是先前编好的大帧没发完；接着降会跌到带宽的一半，十几秒都爬不回来。
            if isQueueing, Double(before.queueDelay) - Double(report.queueDelay) > elapsed * (isDeep ? 250_000 : 50_000) { return }
            lastDecrease = now
            if beforeDecrease == nil {
                // 编好的大帧还在慢慢发时，编得少不等于发得少。
                let sending = max(delivered, min(current, recentEncoding.map(\.bitsPerSecond).max() ?? current))
                beforeDecrease = (now, current, sending, knownCeiling, hasCongested, measured)
                (fastest, longestQueue) = (delivered, queue)
            }
            hasCongested = true
            // 只丢不排时，「实际收到」可能是断断续续造成的，不代表带宽，每次最多降三成。又排队又大量丢包，那就是带宽真的变窄了。
            let least = current * (!isQueueing ? 0.7 : report.lossRatio > 0.25 ? 0.2 : 0.4)
            // 画面不到 0.7 Mbps，加上冗余和声音也填不满 1 Mbps，队就不是我们排的。降得再狠也排不快，只会让接着的滚动糊上几秒。
            let isOthers = isIdle && isQueueing && max(encoded, delivered) < 700_000
            let base = isOthers || delivered == 0 ? current : min(current, max(delivered, least))
            if isIdle {
                // 没量出宽度，先当线路还是刚才那么宽：多半只是抖了一下，抖完要能马上回去。真变窄了，画面一动就会量出来。
                knownCeiling = max(knownCeiling ?? 0, current)
            } else {
                // 同一次拥塞里，后几次量到的偏低：那时我们自己已经发得少了。
                let width = hasGrown ? base : max(knownCeiling ?? 0, base)
                (knownCeiling, measured) = (width, (now, width))
            }
            hasGrown = false
            // 队列越长，降得越狠，好让积压排空。
            apply(base * (isDeep && !isOthers ? 0.6 : 0.85))
        } else if report.queueDelay < 15_000, steadyLoss < 0.06 {
            // 画面没动时实际发送远低于目标，此时的「不拥堵」说明不了什么，不往上涨。
            guard current < max(Double(limits.start), recentPeak * 2) else { return }
            if let ceiling = knownCeiling, current <= ceiling * 0.85 {
                // 刚才还跑得到这么快，排空之后很快回去。
                apply(min(ceiling * 0.86, current * (1 + elapsed)))
            } else {
                // 目标连一半都没用到，不堵说明不了线路宽。还照常试探的话，打几秒字就爬过了头，一滚动又把窄线路堵死。
                let nearCeiling = encoded < current * 0.5 ? 0.005 : 0.03
                apply(current * (1 + (knownCeiling != nil ? nearCeiling : hasCongested ? 0.25 : 0.6) * elapsed))
            }
            if Double(bitsPerSecond) > current { hasGrown = true }
            if let ceiling = knownCeiling, Double(bitsPerSecond) > ceiling * 1.1 { knownCeiling = nil }
        }
    }

    /// 最近一分钟里堵过，量到线路只有这么宽。再久就不算数了，线路可能早就好了。
    public func recentWidth(at now: UInt64) -> Double? { measured.flatMap { now &- $0.at < 60_000_000 ? $0.bitsPerSecond : nil } }

    /// 换了编码方式，上下限跟着换。量到过的线路宽度还算数，不从头来。
    ///
    /// 换成更宽的一组时，第一张是整屏的关键帧，照没量过的码率编有两三 MB，弱一点的线路当场就堵死。所以堵过的线路从下限起步，十几秒爬回去。
    public mutating func changeLimits(to new: Limits) {
        let isWider = new.floor > limits.floor
        limits = new
        apply(Double(!isWider ? bitsPerSecond : hasCongested ? new.floor : new.start))
    }

    /// 这一路分到的变成了原来的 `ratio` 倍。线路还是那条，码率和量到过的宽度跟着变，不从头来：窗口一换到前面就从下限爬的话，要糊上十几秒。
    public mutating func changeShare(by ratio: Double, limits new: Limits) {
        limits = new
        knownCeiling = knownCeiling.map { $0 * ratio }
        measured = measured.map { ($0.at, $0.bitsPerSecond * ratio) }
        // 拿份额变之前的速度来比，说明不了线路有没有变窄。
        beforeDecrease = nil
        apply(Double(bitsPerSecond) * ratio)
    }

    /// 换网络后重新起步。
    public mutating func reset(limits: Limits) { self = RateController(limits: limits) }

    /// 眼下没丢包也按这个比例防着，每帧多带一个包。
    private static let quietLoss = 0.002

    private mutating func apply(_ value: Double) {
        bitsPerSecond = min(limits.ceiling, max(limits.floor, Int(value)))
    }
}

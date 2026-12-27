/// 一边看画面一边传文件时，文件最多传多快：网络有富余就慢慢加，画面和键鼠一受影响就马上让。
///
/// 只看画面那条通道量到的往返和丢包。文件走 TCP，自己跑得再顺，也可能已经把路由器里的队排长了，按下的键要跟在后面等。
public struct FileSpeedWhileWatching: Sendable {
    /// 一批从每秒多少字节起步，一直没事时每秒加到几倍。
    public struct Ramp: Equatable, Sendable {
        public let start: Int, growth: Double

        /// 不知道线路有多宽，只能慢慢来。私有网络常要挤过一条很窄的上行，一下翻倍，按键就要多等几百毫秒。
        public static let careful = Ramp(start: 1_000_000, growth: 1.25)
        /// 同一个网络多半很宽。不知道有多宽时才这样，碰到过头就也慢慢来。
        public static let sameNetwork = Ramp(start: 8_000_000, growth: 2)
    }

    public static let slowest = 128 * 1_024

    /// 两台 Mac 在不在同一个网络里。
    public let isLocal: Bool
    /// 刚开始看的时候，可能正有文件在满速传，量不出平时的往返。先从慢的来，看过一眼空着的线路再放开。
    public private(set) var bytesPerSecond = Ramp.careful.start

    private var ramp: Ramp
    /// 最近半分钟的往返，毫秒。里面最低的那次就是平时的样子；只记这么久，换了更远的线路才不会一直当成堵。
    private var roundTrips: [(at: ContinuousClock.Instant, milliseconds: Double)] = []
    /// 最近几秒平均丢了几成。画面不动时一秒只有几十个包，丢一个就是百分之三，不能当真。
    private var recentLoss = 0.0
    /// 线路有多宽：上次把队排长的时候，实际传了多快。
    private var width: Double?
    /// 已经让了，在等队排空。
    private var isYielding = false
    /// 上次让过路以后，稳稳传着时最快有多快。
    private var steady: (bytesPerSecond: Double, at: ContinuousClock.Instant)?

    public init(isLocal: Bool) {
        self.isLocal = isLocal
        ramp = isLocal ? .sameNetwork : .careful
    }

    /// 每秒一次。
    /// - Parameters:
    ///   - roundTrip: 毫秒。还没量到是 0。
    ///   - loss: 这一秒丢了几成，0 到 1。
    ///   - used: 这一秒文件实际传了多少字节。
    public mutating func update(roundTrip: Double, loss: Double, used: Int, at now: ContinuousClock.Instant) {
        guard roundTrip > 0, roundTrip.isFinite else { return }
        roundTrips.append((now, roundTrip))
        roundTrips.removeAll { now - $0.at > .seconds(30) }
        let delay = roundTrip - (roundTrips.map(\.milliseconds).min() ?? roundTrip)
        recentLoss += ((loss.isFinite ? min(max(loss, 0), 1) : 0) - recentLoss) * 0.2
        let isCrowded = delay > 15 || recentLoss > 0.02
        guard used > 0 else {
            // 隔得久了，线路可能早就不是那样了。
            if let steady, now - steady.at > .seconds(600) { self.steady = nil }
            // 画面自己都挤着的时候，不能一上来就抢。
            let start = isCrowded ? Ramp.careful.start : nextStart
            bytesPerSecond = max(Self.slowest, min(start, almostFull ?? start))
            ramp = isLocal && width == nil ? .sameNetwork : .careful
            isYielding = false
            return
        }

        // 减的是实际传的速度，不是准许的速度：准许得比线路宽，减完可能还是比线路宽，等于没让。
        let actual = Double(min(used, bytesPerSecond))
        // 同一个网络的往返一向很稳，多等 15 毫秒就是文件把队排长了。才传这么一点还排着的不算，那是画面自己挤的。
        let isPushing = isLocal && actual > Double(Ramp.careful.start)
        if ramp == .sameNetwork, isCrowded || recentLoss > 0.005 {
            ramp = .careful
            // 只丢了一两个包，这一批不再翻倍就行。排起队来或者丢得多了，是放得太开，不等排到 40 毫秒就减。
            if isCrowded, isPushing {
                // 这一秒实际传的就是线路的宽度，等下一秒再量就窄了：那时传得少是因为让了。打个折，是因为文件一下冲上来，把画面的那份也挤掉了一些。
                (width, isYielding) = (actual * 0.85, true)
                return slowDown(to: actual / 2)
            }
        }
        if delay > 40 || (delay > 15 && (width != nil || isPushing)) {
            // 刚让过的，传得少是因为让了，看不出线路有多宽。
            if !isYielding { width = actual }
            if delay > 40 { slowDown(to: actual / 2) } else if !isYielding { slowDown(to: actual * 0.8) }
            isYielding = true
        } else if recentLoss > 0.02 {
            // 只丢不排，多半是无线信号不好，同样看不出线路有多宽。
            slowDown(to: actual / 2)
        } else if delay <= 15 {
            isYielding = false
            // 准许这么快都没用满，再放宽也看不出装不装得下。
            if recentLoss < 0.005, actual >= Double(bytesPerSecond) / 2 {
                // 传得快过就算。几 MB 的一下就完了，看不出还能不能那么快。
                steady = (max(actual, steady?.bytesPerSecond ?? 0), now)
                speedUp()
            }
        }
    }

    /// 下一批从每秒多少字节起步。
    private var nextStart: Int {
        // 同一个网络也有窄的：碰到过头的，从线路宽度的一半起。
        let usual = isLocal ? min(Double(Ramp.sameNetwork.start), (width ?? .infinity) / 2) : 0
        // 上次稳稳传着时的一半：从头爬太慢，照那时最快的灌又太猛。
        return max(Ramp.careful.start, Int(max(usual, (steady?.bytesPerSecond ?? 0) / 2)))
    }

    /// 离线路的宽度只差一点。
    private var almostFull: Int? { width.map { Int($0 * 0.9) } }

    private mutating func slowDown(to speed: Double) {
        bytesPerSecond = max(Self.slowest, Int(speed))
        // 已经为它让过了，同一阵丢包不能再算一遍。
        recentLoss = 0
        // 以前再快也不作数了。
        steady = steady.map { (min($0.bytesPerSecond, speed), $0.at) }
    }

    /// 快到线路的宽度时只一点点试：照样大步加的话，每隔几秒就要把队排长一次，按键跟着慢。
    private mutating func speedUp() {
        // 过了上次的宽度也没事，线路变宽了。
        if let width, Double(bytesPerSecond) > width * 1.1 { self.width = nil }
        let faster = Int(Double(bytesPerSecond) * ramp.growth)
        guard let almostFull else { return bytesPerSecond = faster }
        bytesPerSecond = bytesPerSecond < almostFull ? min(almostFull, faster) : bytesPerSecond + bytesPerSecond / 200
    }
}

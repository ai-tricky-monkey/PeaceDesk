import XCTest
@testable import PeaceDeskShare

final class FileSpeedWhileWatchingTests: XCTestCase {
    private var speed = FileSpeedWhileWatching(isLocal: false), now = ContinuousClock.now

    /// 过一秒，返回新的限速。平时往返 20 毫秒；不说 `used` 就是把限速用满了。
    @discardableResult
    private func pass(roundTrip: Double = 20, loss: Double = 0, used: Int? = nil) -> Int {
        now += .seconds(1)
        speed.update(roundTrip: roundTrip, loss: loss, used: used ?? speed.bytesPerSecond, at: now)
        return speed.bytesPerSecond
    }

    func testAddsAQuarterEverySecondWhileNothingSuffers() {
        XCTAssertEqual(speed.bytesPerSecond, 1_000_000)
        XCTAssertEqual(pass(), 1_250_000)
        XCTAssertEqual(pass(roundTrip: 35), 1_562_500, "比平时多 15 毫秒还不算受影响")
        XCTAssertEqual(pass(roundTrip: 36), 1_562_500, "多一点就先不加")
        XCTAssertEqual(pass(roundTrip: 60), 1_562_500)
    }

    func testHalvesAsSoonAsKeysHaveToWait() {
        pass()
        XCTAssertEqual(pass(roundTrip: 61), 625_000)
        for _ in 0..<20 { pass(roundTrip: 300) }
        XCTAssertEqual(speed.bytesPerSecond, 128 * 1_024, "再堵也留一点，不能停住")
    }

    /// 准许每秒 1 MB，线路只过得去 800 KB：减到 500 KB 队才排得空，照准许的数减半就还差一截。
    func testHalvesWhatIsReallyBeingSent() {
        pass()
        pass(roundTrip: 90, used: 800_000)
        XCTAssertEqual(speed.bytesPerSecond, 400_000)
    }

    func testLossSlowsItDownButASingleLostPacketDoesNot() {
        for _ in 0..<10 { pass() }
        // 画面不动时一秒只有三十来个包，丢一个就是 3%。
        let before = speed.bytesPerSecond
        XCTAssertGreaterThanOrEqual(pass(loss: 0.03), before)
        for _ in 0..<5 { XCTAssertGreaterThanOrEqual(pass(), before) }
        let high = speed.bytesPerSecond
        for _ in 0..<3 { pass(loss: 0.1) }
        XCTAssertLessThanOrEqual(speed.bytesPerSecond, high / 2)
    }

    /// 换了更远的网络，往返一直比原来高。开始会当成堵，过半分钟就该认出来这是新的平时。
    func testUsualIsTheRecentLow() {
        pass()
        for _ in 0..<30 { pass(roundTrip: 120) }
        XCTAssertEqual(speed.bytesPerSecond, 128 * 1_024)
        for _ in 0..<5 { pass(roundTrip: 120) }
        XCTAssertGreaterThan(speed.bytesPerSecond, 300_000)
    }

    /// 限到这么快都没用满，再放宽也不知道线路装不装得下。
    func testDoesNotAllowASpeedNobodyHasTried() {
        XCTAssertEqual(pass(used: 400_000), 1_000_000)
        XCTAssertEqual(pass(used: 500_000), 1_250_000)
    }

    /// 顶到头一次就记住线路有多宽，下次快到的时候一点点试。照样每秒加四分之一的话，每隔几秒按键就要慢一次。
    func testApproachesTheWidthOfTheLineCarefully() {
        for _ in 0..<5 { pass() }
        pass(roundTrip: 90, used: 2_500_000)
        pass(roundTrip: 90, used: 1_500_000)
        for _ in 0..<10 { pass() }
        XCTAssertEqual(Double(speed.bytesPerSecond), 2_250_000, accuracy: 100_000, "传得慢是因为让了，不能当成线路窄了")
        let near = speed.bytesPerSecond
        XCTAssertLessThan(pass(), near + near / 100)
        // 又开始排队，还没到要减半的程度，也先退一点。
        XCTAssertEqual(Double(pass(roundTrip: 40)), Double(near) * 0.8, accuracy: 50_000)
        // 线路变宽了：一直没事，就重新大步加。
        for _ in 0..<60 { pass() }
        XCTAssertGreaterThan(speed.bytesPerSecond, 10_000_000)
    }

    /// 一批传完，下一批从上次稳稳传着时的一半起，不用再从头爬；也不能一上来就按那时最快的灌。知道线路窄就从窄的来。
    func testTheNextBatchStartsFromHalfOfWhatWentWell() {
        for (isLocal, start) in [(false, 1_000_000), (true, 8_000_000)] {
            speed = FileSpeedWhileWatching(isLocal: isLocal)
            pass(used: 0)
            pass()
            XCTAssertEqual(pass(used: 0), start, "一半比起点还低，就从起点来")
            for _ in 0..<8 { pass() }
            let steady = speed.bytesPerSecond
            pass()
            XCTAssertEqual(pass(used: 0), steady / 2)
            XCTAssertEqual(pass(used: 0), steady / 2, "一直没传也不变")
        }
    }

    /// 中间传几个几 MB 的，一下就完了，看不出还能不能那么快。不能因此一批比一批慢。
    func testSmallBatchesDoNotWearTheStartDown() {
        for _ in 0..<10 { pass() }
        let start = pass(used: 0)
        for _ in 0..<5 {
            pass(used: start / 4 * 3)
            XCTAssertEqual(pass(used: 0), start)
        }
    }

    /// 刚让过路，或者隔了十分钟，线路就可能不是那样了：以前再快也不作数。知道线路窄，就从窄的来。
    func testForgetsWhatWentWellOnceTheLineHasChanged() {
        for _ in 0..<10 { pass() }
        let start = pass(used: 0)
        now += .seconds(590)
        XCTAssertEqual(pass(used: 0), start)
        now += .seconds(10)
        XCTAssertEqual(pass(used: 0), 1_000_000)

        for _ in 0..<10 { pass() }
        pass(roundTrip: 200, used: 1_600_000)
        XCTAssertEqual(pass(used: 0), 1_000_000)
        pass(roundTrip: 200, used: 300_000)
        XCTAssertEqual(pass(used: 0), 270_000)
        XCTAssertGreaterThan(pass(used: 270_000), 270_000)
    }

    func testNonsenseNeitherCrashesNorEscapesTheLimits() {
        for isLocal in [false, true] {
            speed = FileSpeedWhileWatching(isLocal: isLocal)
            for value in [0, -1, .nan, .infinity, -.infinity, .leastNonzeroMagnitude, .greatestFiniteMagnitude, 20] as [Double] {
                for loss in [.nan, .infinity, -3, 7, 0] as [Double] {
                    for used in [Int.min, -1, 0, .max] { pass(roundTrip: value, loss: loss, used: used) }
                }
            }
            XCTAssertGreaterThanOrEqual(speed.bytesPerSecond, 128 * 1_024)
            XCTAssertLessThan(speed.bytesPerSecond, 1 << 50)
        }
    }

    // MARK: 同一个网络

    /// 每秒 8 MB 起，没碰到过头就每秒翻倍：几百兆的线路几秒就能用满。
    func testDoublesOnTheSameNetworkUntilTheLineIsFull() {
        speed = FileSpeedWhileWatching(isLocal: true)
        XCTAssertEqual(speed.bytesPerSecond, 1_000_000, "还没看过一眼空着的线路")
        XCTAssertEqual(pass(used: 0), 8_000_000)
        XCTAssertEqual(pass(), 16_000_000)
        XCTAssertEqual(pass(roundTrip: 35), 32_000_000, "比平时多 15 毫秒还不算受影响")
        // 翻倍常常一下就过了头，刚看出来就减半，不等按键多等到 40 毫秒。
        XCTAssertEqual(pass(roundTrip: 36, used: 20_000_000), 10_000_000)
        XCTAssertEqual(pass(roundTrip: 36), 10_000_000, "队正在排空")
        XCTAssertEqual(pass(), 12_500_000, "知道有多宽了，以后每秒只加四分之一")
        for _ in 0..<10 { pass() }
        XCTAssertEqual(Double(speed.bytesPerSecond), 16_000_000, accuracy: 1_000_000, "快到头就一点点试。传得慢的那一秒是因为让了，不能当成线路窄了")
        now += .seconds(600)
        XCTAssertEqual(pass(used: 0), 8_000_000, "离头还远，照旧从这里起")
        XCTAssertEqual(pass(), 10_000_000)
    }

    /// 同一个网络也有窄的。碰到过头以后，每一批都从线路宽度的一半左右起，不然几 MB 的传一次，按键就慢一次。
    func testStartsBelowTheWidthOnceItIsKnown() {
        speed = FileSpeedWhileWatching(isLocal: true)
        pass(used: 0)
        XCTAssertEqual(pass(roundTrip: 100, used: 6_000_000), 3_000_000)
        for _ in 0..<3 { XCTAssertEqual(Double(pass(used: 0)), 2_500_000, accuracy: 500_000) }
        now += .seconds(600)
        XCTAssertEqual(Double(pass(used: 0)), 2_500_000, accuracy: 500_000)
    }

    /// 同一个网络的往返一向很稳，多等 15 毫秒就是排起了队，记不记得线路多宽都要让。
    /// 五十兆、一百兆的线路排满了也只多等二三十毫秒，要等到 40 毫秒才让的话，按键就一直慢着。
    func testAlwaysYieldsAt15MillisecondsOnTheSameNetwork() {
        speed = FileSpeedWhileWatching(isLocal: true)
        pass(used: 0)
        pass(roundTrip: 40, used: 6_000_000)
        // 一直没事，过了上次的宽度，那个宽度就不作数了。
        for _ in 0..<60 { pass() }
        let before = speed.bytesPerSecond
        XCTAssertGreaterThan(before, 10_000_000)
        XCTAssertEqual(Double(pass(roundTrip: 36)), Double(before) * 0.8, accuracy: 1)
    }

    /// 丢一两个包看不出什么，只是这一批不再翻倍；丢得多了才减。
    func testLossOnTheSameNetworkEndsTheDoubling() {
        speed = FileSpeedWhileWatching(isLocal: true)
        pass(used: 0)
        XCTAssertEqual(pass(loss: 0.03), 8_000_000)
        XCTAssertEqual(pass(), 10_000_000)
        XCTAssertEqual(pass(used: 0), 8_000_000)
        XCTAssertEqual(pass(), 16_000_000, "没碰到过头，下一批照样翻倍")

        speed = FileSpeedWhileWatching(isLocal: true)
        pass(used: 0)
        pass()
        XCTAssertEqual(pass(loss: 0.2), 8_000_000)
        // 队排得多长，要到下一秒才量得到：这一秒传得少是因为让了，不能拿它当线路的宽度。
        XCTAssertEqual(pass(roundTrip: 36), 8_000_000)
        for _ in 0..<10 { pass() }
        XCTAssertEqual(Double(speed.bytesPerSecond), 13_000_000, accuracy: 1_000_000)
    }

    /// 没传文件时画面就挤着，不是文件挤的：这时开始传要慢慢来，好了照旧。
    func testStartsSlowlyWhileThePictureIsAlreadyCrowded() {
        speed = FileSpeedWhileWatching(isLocal: true)
        XCTAssertEqual(pass(used: 0), 8_000_000)
        XCTAssertEqual(pass(roundTrip: 60, used: 0), 1_000_000)
        XCTAssertEqual(pass(loss: 0.03, used: 0), 8_000_000, "丢一个包不算挤")
        pass(roundTrip: 60, used: 0)
        XCTAssertEqual(pass(roundTrip: 40), 1_000_000, "还是画面自己挤的，不能当成线路只有这么宽")
        XCTAssertEqual(pass(), 1_250_000)
        for _ in 0..<8 { pass() }
        XCTAssertGreaterThan(speed.bytesPerSecond, 7_000_000)
    }

    // MARK: 算出来的线路

    /// 在算出来的线路上跑一分钟：文件和按键在同一个 256 KB 的缓冲里排队，往返 40 毫秒。
    /// 按键从按下到送达，九成五要在 80 毫秒以内，同时线路不能闲着。
    ///
    /// 第一次顶到头总要排一两秒的队，才知道线路有多宽。运气差的时候，光这一下就占到一分钟的百分之五，所以整分钟的只看中间那次。
    func testKeysStayQuickOnOrdinaryLines() {
        for (megabits, share) in [(10.0, 0.8), (20, 0.8), (100, 0.7)] {
            let runs = (1...9).map { simulate(megabits: megabits, seed: $0) }
            XCTAssertLessThan(runs.map(\.wholeMinute).sorted()[4], 80, "\(megabits) Mbps")
            for (index, run) in runs.enumerated() {
                XCTAssertLessThan(run.afterTenSeconds, 80, "\(megabits) Mbps，第 \(index) 次")
                XCTAssertGreaterThan(run.used, share, "\(megabits) Mbps，第 \(index) 次")
            }
        }
    }

    /// 100 MB 一批，隔两秒再来一批，往返 4 毫秒。以前每批都从 1 MB/s 慢慢爬，按键的 P95 是 2、21.6、27.8 毫秒：快了几倍，按键不能跟着慢。
    func testFastOnTheSameNetworkWithoutSlowingTheKeys() {
        for (megabits, slowest) in [(1_000.0, 3.0), (100, 21), (20, 27)] {
            let runs = (1...9).map { simulate(megabits: megabits, roundTrip: 0.004, isLocal: true, batch: 100_000_000, seed: $0) }
            XCTAssertLessThan(runs.map(\.duringBatches).sorted()[4], slowest, "\(megabits) Mbps")
            guard megabits == 1_000 else { continue }
            for run in runs {
                XCTAssertLessThan(run.batches.compactMap(\.seconds).max() ?? .infinity, 5)
                XCTAssertGreaterThan(run.batches[1].start, 8_000_000)
            }
        }
    }

    private struct Run {
        /// 按键的 P95，毫秒。
        var wholeMinute, afterTenSeconds, duringBatches: Double
        /// 线路用掉了几成。
        var used: Double
        /// 每一批从每秒多少字节起步，传了几秒。没传完就是空的。
        var batches: [(start: Int, begins: Double, seconds: Double?)]
    }

    /// - Parameter batch: 一批多少字节。不写就是一批传不完的，从头传到尾。
    private func simulate(megabits: Double, roundTrip: Double = 0.04, isLocal: Bool = false, batch: Int = .max, seed: UInt64) -> Run {
        let line = megabits * 125_000, seconds = 60.0, start = ContinuousClock.now
        var speed = FileSpeedWhileWatching(isLocal: isLocal), random = seed &* 0x9E37_79B9_7F4A_7C15 | 1
        func chance() -> Double {
            random ^= random << 13
            random ^= random >> 7
            random ^= random << 17
            return Double(random >> 11) / Double(1 << 53)
        }
        var freeAt = 0.0, passed = 0, total = 0, pings: [(answered: Double, milliseconds: Double)] = [], keys: [(at: Double, milliseconds: Double)] = []
        /// 进瓶颈排队，返回什么时候出来；排不下就丢了。
        func enter(_ bytes: Double, at now: Double) -> Double? {
            let begins = max(now, freeAt)
            guard (begins - now) * line + bytes <= 262_144 else { return nil }
            freeAt = begins + bytes / line
            return freeAt
        }
        var (piece, ping, key, second) = (batch == .max ? 0 : 2.5, chance() * 0.2, 0.05, 1.0), unsent = 0, batches: [(start: Int, begins: Double, seconds: Double?)] = []
        while true {
            let now = min(piece, ping, key, second)
            guard now < seconds else { break }
            if now == piece {
                if unsent <= 0 {
                    unsent = batch
                    batches.append((speed.bytesPerSecond, now, nil))
                }
                let size = TransferThrottle(bytesPerSecond: speed.bytesPerSecond).pieceSize
                var left = size
                while left > 0 {
                    let packet = min(left, 1_448)
                    if enter(Double(packet), at: now) != nil { passed += packet }
                    left -= packet
                }
                piece += Double(size) / Double(speed.bytesPerSecond)
                unsent -= size
                if unsent <= 0 {
                    batches[batches.count - 1].seconds = piece - batches[batches.count - 1].begins
                    piece += 2
                }
            } else if now == ping {
                if let out = enter(100, at: now) { pings.append((out + roundTrip, (out - now + roundTrip) * 1_000)) }
                ping += 0.2
            } else if now == key {
                keys.append((now, enter(100, at: now).map { ($0 - now + roundTrip / 2) * 1_000 } ?? 300))
                key -= log(1 - chance()) / 10
            } else {
                speed.update(roundTrip: pings.filter { $0.answered <= now }.suffix(5).map(\.milliseconds).min() ?? 0, loss: 0, used: passed, at: start + .seconds(now))
                (total, passed) = (total + passed, 0)
                second += 1
            }
        }
        func p95(_ keys: [(at: Double, milliseconds: Double)]) -> Double { keys.map(\.milliseconds).sorted()[keys.count * 95 / 100] }
        return Run(wholeMinute: p95(keys), afterTenSeconds: p95(keys.filter { $0.at >= 10 }),
                   duringBatches: p95(keys.filter { key in batches.contains { ($0.begins...$0.begins + ($0.seconds ?? .infinity)).contains(key.at) } }),
                   used: Double(total) / seconds / line, batches: batches)
    }
}

import XCTest
@testable import PeaceDeskCore

final class FlowTests: XCTestCase {
    /// 一段固定带宽的链路：发得比带宽快就排队，队列超过上限就丢。
    private struct Link {
        var capacity: Double
        var randomLoss = 0.0
        var queuedBits = 0.0
        var maxQueueSeconds = 0.5
        /// 和我们发多少无关的延迟，例如 Wi-Fi 被干扰。微秒。
        var extraDelay: UInt32 = 0

        mutating func step(sending rate: Double, seconds: Double) -> FlowReport {
            let offered = rate * seconds, room = capacity * maxQueueSeconds + capacity * seconds - queuedBits
            let accepted = min(offered, max(0, room))
            queuedBits = max(0, queuedBits + accepted - capacity * seconds)
            let delivered = min(accepted, capacity * seconds) * (1 - randomLoss)
            let packets = offered / 9_600, lost = (offered - accepted) / 9_600 + accepted / 9_600 * randomLoss
            return FlowReport(received: UInt32(packets - lost), lost: UInt32(lost.rounded()),
                              queueDelay: UInt32(queuedBits / capacity * 1_000_000) + extraDelay, deliveredBitsPerSecond: UInt32(delivered / seconds))
        }
    }

    /// - Parameter need: 这段画面最多编得出多快。画面变化少时，编出来的远比码率允许的少。
    private func run(_ controller: inout RateController, _ link: inout Link, need: Double = .infinity, seconds: Double, from start: Double,
                     each: (Double, FlowReport) -> Void = { _, _ in }) {
        for i in 0..<Int((seconds / 0.05).rounded()) {
            let now = start + Double(i) * 0.05, encoding = min(need, Double(controller.bitsPerSecond))
            controller.frameEncoded(bytes: Int(encoding * 0.05 / 8))
            let report = link.step(sending: encoding * 1.15, seconds: 0.05)
            controller.update(report, at: UInt64(now * 1_000_000), roundTrip: 40_000)
            each(now, report)
        }
    }

    /// A3：带宽从 20 Mbps 掉到 5 Mbps，3 秒内排队回到 150 ms 以下。
    func testBandwidthDropDrainsTheQueueWithinThreeSeconds() {
        var controller = RateController(limits: .away), link = Link(capacity: 20_000_000)
        run(&controller, &link, seconds: 20, from: 0)
        XCTAssertGreaterThan(controller.bitsPerSecond, 13_000_000, "20 Mbps 的链路要能用起来")
        link.capacity = 5_000_000
        var settled: Double?
        run(&controller, &link, seconds: 10, from: 20) { now, report in
            if report.queueDelay > 150_000 { settled = nil } else if settled == nil { settled = now - 20 }
        }
        XCTAssertLessThan(settled ?? 99, 3)
        XCTAssertLessThan(controller.bitsPerSecond, 5_500_000)
        XCTAssertGreaterThan(controller.bitsPerSecond, 3_000_000, "也不能一直趴在地板上")
    }

    /// 比起步码率还窄的线路，例如走中继或信号差的手机热点。降过头再慢慢爬，会有十几秒只用到一半带宽，画面又糊又卡。
    func testNarrowLinkIsFoundQuicklyAndUsedWell() {
        for capacity in [2_000_000.0, 3_000_000] {
            var controller = RateController(limits: .away), link = Link(capacity: capacity), lowest = Int.max
            run(&controller, &link, seconds: 3, from: 0)
            for i in 0..<200 {
                run(&controller, &link, seconds: 0.05, from: 3 + Double(i) * 0.05) { _, report in XCTAssertLessThan(report.queueDelay, 150_000) }
                lowest = min(lowest, controller.bitsPerSecond)
            }
            XCTAssertGreaterThan(Double(lowest), capacity * 0.65, "\(capacity)")
        }
    }

    /// 头一张画面有 160 KB，发完之前队列一直是满的。那是自己的积压，不是线路又变窄了：接着降会跌到带宽的一半，
    /// 十几秒都爬不回来（实测 2 Mbps 的线路 1.2 秒里连降 5 次，跌到 1 Mbps）。
    func testOwnBacklogIsNotTakenForANarrowerLink() {
        for capacity in [2_000_000.0, 3_000_000] {
            var controller = RateController(limits: .away), pace = PaceController(isLocal: false, targetBitsPerSecond: controller.bitsPerSecond)
            var link = Link(capacity: capacity, maxQueueSeconds: 0.2), backlog = 160_000.0 * 8, lowest = Int.max, lost = 0
            for i in 0..<60 {
                if backlog < pace.bitsPerSecond * 0.025 { backlog += Double(controller.bitsPerSecond) * 0.05 }
                let sending = min(backlog / 0.05, pace.bitsPerSecond), now = UInt64(i) * 50_000
                backlog -= sending * 0.05
                let report = link.step(sending: sending, seconds: 0.05)
                controller.update(report, at: now, roundTrip: 40_000)
                pace.update(report, targetBitsPerSecond: controller.bitsPerSecond, at: now)
                lowest = min(lowest, controller.bitsPerSecond)
                if i > 10 { lost += Int(report.lost) }
            }
            XCTAssertGreaterThan(Double(lowest), capacity * 0.75, "\(capacity)")
            XCTAssertEqual(lost, 0, "积压要慢慢发，不能把缓冲塞满再重发")
        }
    }

    /// 缓冲很浅的线路突然变窄：排队还看不出来，已经连着丢掉一大半。每次只降三成的话要丢上半秒，画面跟着停一秒多。
    func testSteadyDeliveryUnderHeavyLossMeansANarrowerLink() {
        var controller = RateController(limits: .away)
        for i in 0..<200 as Range<UInt64> { controller.update(FlowReport(received: 100, lost: 0, queueDelay: 0, deliveredBitsPerSecond: 18_000_000), at: i * 50_000, roundTrip: 40_000) }
        XCTAssertEqual(controller.bitsPerSecond, 20_000_000)
        var narrow = controller
        for i in 0..<2 as Range<UInt64> { narrow.update(FlowReport(received: 29, lost: 40, queueDelay: 0, deliveredBitsPerSecond: 5_000_000), at: 10_000_000 + i * 50_000, roundTrip: 40_000) }
        XCTAssertEqual(narrow.bitsPerSecond, 4_250_000)
        // 时断时续的线路收到的速度忽高忽低，不能一下子降到底。
        controller.update(FlowReport(received: 5, lost: 30, queueDelay: 0, deliveredBitsPerSecond: 1_000_000), at: 10_000_000, roundTrip: 40_000)
        controller.update(FlowReport(received: 40, lost: 20, queueDelay: 0, deliveredBitsPerSecond: 7_000_000), at: 10_050_000, roundTrip: 40_000)
        XCTAssertGreaterThan(controller.bitsPerSecond, 11_000_000)
    }

    /// 一整屏的变化撞上刚变窄的线路：一份回报里就丢了一大半，收到的速度却和上一份一样。等第二份才降的话，
    /// 重发的包又照原来的速度冲进去，再丢一半（实测画面因此停过 1.2 秒）。
    func testOneFloodedReportIsEnoughToSlowDown() {
        var controller = RateController(limits: .away)
        for i in 0..<200 as Range<UInt64> { controller.update(FlowReport(received: 100, lost: 0, queueDelay: 0, deliveredBitsPerSecond: 18_000_000), at: i * 50_000, roundTrip: 40_000) }
        controller.update(FlowReport(received: 26, lost: 0, queueDelay: 0, deliveredBitsPerSecond: 4_950_000), at: 10_000_000, roundTrip: 40_000)
        XCTAssertEqual(controller.bitsPerSecond, 20_000_000, "只是画面变化少，不能降")
        var narrow = controller, faded = controller
        narrow.update(FlowReport(received: 36, lost: 106, queueDelay: 0, deliveredBitsPerSecond: 5_150_000), at: 10_050_000, roundTrip: 40_000)
        XCTAssertLessThan(narrow.bitsPerSecond, 5_000_000)
        // 信号断了一下：收到的速度跟着掉，那不是线路变窄。
        faded.update(FlowReport(received: 9, lost: 60, queueDelay: 0, deliveredBitsPerSecond: 1_700_000), at: 10_050_000, roundTrip: 40_000)
        XCTAssertEqual(faded.bitsPerSecond, 20_000_000)
    }

    /// 连着两次变窄：第二次要重新量，不能总想回到第一次那么快。
    func testFollowsASecondBandwidthDrop() {
        var controller = RateController(limits: .away), link = Link(capacity: 20_000_000)
        run(&controller, &link, seconds: 20, from: 0)
        link.capacity = 6_000_000
        run(&controller, &link, seconds: 5, from: 20)
        link.capacity = 2_000_000
        run(&controller, &link, seconds: 5, from: 25)
        var queues: [UInt32] = []
        run(&controller, &link, seconds: 10, from: 30) { _, report in queues.append(report.queueDelay) }
        XCTAssertLessThan(queues.max() ?? .max, 200_000)
        XCTAssertGreaterThan(controller.bitsPerSecond, 1_200_000)
        XCTAssertLessThan(controller.bitsPerSecond, 2_300_000)
    }

    func testRandomLossAloneDoesNotCollapseTheBitrate() {
        var controller = RateController(limits: .away), link = Link(capacity: 50_000_000, randomLoss: 0.05)
        run(&controller, &link, seconds: 10, from: 0)
        XCTAssertGreaterThanOrEqual(controller.bitsPerSecond, 10_000_000)
        XCTAssertEqual(controller.expectedLoss, 0.075, accuracy: 0.02)
    }

    /// 限速器只丢不排：排队延迟始终为 0，只看排队就永远降不下来。
    func testPolicerThatDropsWithoutQueueingIsRespected() {
        var controller = RateController(limits: .away)
        for i in 0..<400 as Range<UInt64> {
            let sent = Double(controller.bitsPerSecond), passed = min(sent, 5_000_000)
            let packets = sent * 0.05 / 9_600, kept = packets * passed / sent
            controller.update(FlowReport(received: UInt32(kept), lost: UInt32((packets - kept).rounded()), queueDelay: 0, deliveredBitsPerSecond: UInt32(passed)),
                              at: i * 50_000, roundTrip: 40_000)
        }
        XCTAssertLessThan(controller.bitsPerSecond, 6_000_000)
        XCTAssertGreaterThan(controller.bitsPerSecond, 3_000_000)
    }

    /// 断网一秒后的第一份回报：几乎全丢，实际收到接近 0。当成拥塞的话码率会一步跌到底，恢复后画面糊上十几秒。
    func testOutageIsNotMistakenForCongestion() {
        var controller = RateController(limits: .away)
        for i in 0..<100 as Range<UInt64> { controller.update(FlowReport(received: 40, lost: 0, queueDelay: 0, deliveredBitsPerSecond: 8_000_000), at: i * 50_000, roundTrip: 40_000) }
        let before = controller.bitsPerSecond
        controller.update(FlowReport(received: 2, lost: 260, queueDelay: 0, deliveredBitsPerSecond: 20_000), at: 6_000_000, roundTrip: 40_000)
        XCTAssertEqual(controller.bitsPerSecond, before)
        for i in 0..<40 as Range<UInt64> { controller.update(FlowReport(received: 40, lost: 0, queueDelay: 0, deliveredBitsPerSecond: 8_000_000), at: 6_050_000 + i * 50_000, roundTrip: 40_000) }
        XCTAssertGreaterThanOrEqual(controller.bitsPerSecond, before)
    }

    /// 一次拥塞只降一次，等效果出来再说；每次回报都降会一路跌到地板。
    func testOneCongestionEpisodeCausesOneDecrease() {
        var controller = RateController(limits: .away)
        for i in 0..<3 as Range<UInt64> {
            controller.update(FlowReport(received: 40, lost: 0, queueDelay: 90_000 + UInt32(i), deliveredBitsPerSecond: 5_000_000), at: i * 50_000, roundTrip: 40_000)
        }
        XCTAssertEqual(controller.bitsPerSecond, 4_250_000)
    }

    /// 画面停着时一秒只发几个包，收到得慢不代表线路窄。网络抖了半秒就按收到的速度来定的话，20 Mbps 会掉到 2 Mbps，
    /// 十一二秒才爬得回来，人接着一滚动就是糊的（假网络里实测）。
    func testDelaySpikeOnAStillPictureIsForgottenAtOnce() {
        for limits in [RateController.Limits.away, .local] {
            var controller = RateController(limits: limits), link = Link(capacity: 200_000_000)
            run(&controller, &link, seconds: 15, from: 0)
            run(&controller, &link, need: 200_000, seconds: 5, from: 15)
            XCTAssertEqual(controller.bitsPerSecond, limits.ceiling)
            link.extraDelay = 120_000
            run(&controller, &link, need: 200_000, seconds: 0.6, from: 20)
            link.extraDelay = 0
            run(&controller, &link, seconds: 1, from: 20.6)
            XCTAssertGreaterThan(Double(controller.bitsPerSecond), Double(limits.ceiling) * 0.8)
        }
    }

    /// 抖到一半画面动了，编出来的一下子多起来。这时再降还是同一次抖动，不能把已经压低的码率当成线路的宽度记下来。
    func testPictureThatStartsMovingDuringADelaySpikeStillGetsItsBitrateBack() {
        var controller = RateController(limits: .away), link = Link(capacity: 200_000_000)
        run(&controller, &link, seconds: 15, from: 0)
        run(&controller, &link, need: 200_000, seconds: 5, from: 15)
        link.extraDelay = 120_000
        run(&controller, &link, need: 200_000, seconds: 0.3, from: 20)
        run(&controller, &link, seconds: 0.3, from: 20.3)
        link.extraDelay = 0
        run(&controller, &link, seconds: 1.5, from: 20.6)
        XCTAssertGreaterThan(controller.bitsPerSecond, 16_000_000)
    }

    /// 反过来：画面只要 1.8 Mbps，线路却变得比这还窄。码率要一直降到管得住发送为止，不能当成抖了一下、老想着涨回去。
    func testLightPictureOnANarrowerLinkIsStillSlowedDown() {
        var controller = RateController(limits: .away), link = Link(capacity: 200_000_000)
        run(&controller, &link, seconds: 15, from: 0)
        run(&controller, &link, need: 1_800_000, seconds: 3, from: 15)
        XCTAssertEqual(controller.bitsPerSecond, 20_000_000)
        link.capacity = 1_500_000
        run(&controller, &link, need: 1_800_000, seconds: 3, from: 18)
        run(&controller, &link, need: 1_800_000, seconds: 10, from: 21) { _, report in XCTAssertLessThan(report.queueDelay, 150_000) }
        XCTAssertLessThan(controller.bitsPerSecond, 1_500_000)
    }

    /// 画面停着时抖了一下，线路也真的变窄了：接着一滚动就要量出新的宽度，不能总想回到原来那么快。
    func testLinkThatNarrowedDuringAStillPictureIsMeasuredWhenItMovesAgain() {
        var controller = RateController(limits: .away), link = Link(capacity: 200_000_000)
        run(&controller, &link, seconds: 15, from: 0)
        link.capacity = 5_000_000
        link.extraDelay = 120_000
        run(&controller, &link, need: 200_000, seconds: 0.6, from: 15)
        link.extraDelay = 0
        run(&controller, &link, need: 200_000, seconds: 2, from: 15.6)
        run(&controller, &link, seconds: 3, from: 17.6)
        run(&controller, &link, seconds: 10, from: 20.6) { _, report in XCTAssertLessThan(report.queueDelay, 150_000) }
        XCTAssertGreaterThan(controller.bitsPerSecond, 3_000_000)
        XCTAssertLessThan(controller.bitsPerSecond, 5_500_000)
    }

    /// 按包走的线路，用真的统计来回报。先发的先到：有一阵变慢，后面的就都攒着，恢复时一下子全到。
    private struct PacketLink {
        var capacity: Double
        /// 某一刻发出的包在路上多花多久，秒。
        var delay: (Double) -> Double = { _ in 0 }
        /// 随机丢几成。
        var loss = 0.0
        private var random = SeededRandom(1)
        private var monitor = FlowMonitor(), counter: UInt64 = 0
        private var onTheWay: [(sent: Double, arrival: Double, bytes: Int)] = [], busyUntil = 0.0, lastArrival = 0.0

        init(capacity: Double, delay: @escaping (Double) -> Double = { _ in 0 }) { (self.capacity, self.delay) = (capacity, delay) }

        mutating func send(bytes: Int, at now: Double) {
            for offset in stride(from: 0, to: bytes, by: 1_200) {
                let size = min(1_200, bytes - offset)
                busyUntil = max(busyUntil, now) + Double(size) * 8 / capacity
                lastArrival = max(lastArrival, busyUntil + delay(busyUntil))
                onTheWay.append((now, lastArrival, size))
            }
        }

        mutating func report(at now: Double) -> FlowReport {
            let arrived = onTheWay.prefix { $0.arrival <= now }
            for packet in arrived {
                defer { counter += 1 }
                if random.chance(loss) { continue }
                monitor.received(counter: counter, sentAt: UInt32(packet.sent * 1_000_000), bytes: packet.bytes, at: UInt64(packet.arrival * 1_000_000))
            }
            onTheWay.removeFirst(arrived.count)
            return monitor.report(at: UInt64(now * 1_000_000))
        }
    }

    /// 每秒 60 张、每 50 ms 回报一次。
    ///
    /// - Parameter each: 时间、回报和当时的码率。
    private func run(_ controller: inout RateController, _ link: inout PacketLink, need: (Double) -> Double = { _ in .infinity }, seconds: Double, from start: Double,
                     each: (Double, FlowReport, Int) -> Void = { _, _, _ in }) {
        for i in 1...Int(seconds * 60) {
            let now = start + Double(i) / 60, bytes = Int(min(need(now), Double(controller.bitsPerSecond)) / 60 / 8)
            controller.frameEncoded(bytes: bytes)
            link.send(bytes: bytes, at: now)
            guard i % 3 == 0 else { continue }
            let report = link.report(at: now)
            controller.update(report, at: UInt64(now * 1_000_000), roundTrip: 40_000)
            each(now, report, controller.bitsPerSecond)
        }
    }

    /// 每 10 秒滚 2 秒，其余时间打字。
    private func scrollingNowAndThen(typing: Double = 150_000) -> (Double) -> Double { { $0.truncatingRemainder(dividingBy: 10) < 2 ? .infinity : typing } }

    /// 每秒有四分之一的时间，所有包都多花 `delay` 秒，人多的 Wi-Fi 就这样。
    private func shakyLink(_ capacity: Double, by delay: Double) -> PacketLink {
        PacketLink(capacity: capacity) { $0.truncatingRemainder(dividingBy: 1) < 0.25 ? delay : 0 }
    }

    /// 线路有 100 Mbps，只是一直在抖。每次都当成堵了，码率会一路掉到 1 Mbps，画面又小又卡。
    func testJitterOnAWideLinkIsNotTakenForCongestion() {
        for delay in [0.05, 0.09, 0.15] {
            var controller = RateController(limits: .away), link = shakyLink(100_000_000, by: delay), lowest = Int.max
            run(&controller, &link, need: scrollingNowAndThen(), seconds: 30, from: 0)
            run(&controller, &link, need: scrollingNowAndThen(), seconds: 60, from: 30) { _, _, rate in lowest = min(lowest, rate) }
            XCTAssertGreaterThan(lowest, 8_000_000, "\(delay)")
            XCTAssertNil(controller.recentWidth(at: 90_000_000), "没真堵过，量到的不算数")
        }
    }

    /// 线路很宽，只是随机丢 5%。打字时一份回报只有五六个包，丢一个就占两成。照这样算，抖一下降了退不回去，码率一路掉到底。
    func testRandomLossOnAWideLinkIsNotTakenForCongestion() {
        for delay in [0, 0.05, 0.09] {
            var controller = RateController(limits: .away), link = shakyLink(50_000_000, by: delay), lowest = Int.max
            link.loss = 0.05
            run(&controller, &link, need: scrollingNowAndThen(), seconds: 30, from: 0)
            run(&controller, &link, need: scrollingNowAndThen(), seconds: 120, from: 30) { _, _, rate in lowest = min(lowest, rate) }
            XCTAssertGreaterThan(lowest, 8_000_000, "\(delay)")
        }
    }

    /// 打字时一份回报只有五个包，隔一份丢一个，眼下就一直像丢了一成，其实最近十来秒的包只丢了百分之一二。
    /// 抖一下降了，照样要马上退回去；抖得久了退不回去，照样要很快涨回来。
    func testLosingAPacketWhileTypingDoesNotKeepTheBitrateDown() {
        var controller = RateController(limits: .away), now: UInt64 = 0
        func report(_ count: Int, received: UInt32, queueDelay: UInt32 = 0, sending: UInt32) {
            for i in 0..<count {
                now += 50_000
                controller.frameEncoded(bytes: Int(sending) / 160)
                let lost: UInt32 = received == 5 && i % 2 == 0 ? 1 : 0
                controller.update(FlowReport(received: received - lost, lost: lost, queueDelay: queueDelay, deliveredBitsPerSecond: sending), at: now, roundTrip: 40_000)
            }
        }
        report(200, received: 100, sending: 20_000_000)
        report(240, received: 5, sending: 150_000)
        XCTAssertGreaterThan(controller.smoothedLoss, 0.06)
        XCTAssertEqual(controller.bitsPerSecond, 20_000_000)
        report(5, received: 5, queueDelay: 90_000, sending: 150_000)
        XCTAssertLessThan(controller.bitsPerSecond, 20_000_000)
        report(1, received: 25, sending: 750_000)
        XCTAssertEqual(controller.bitsPerSecond, 20_000_000)

        report(100, received: 100, sending: 20_000_000)
        report(40, received: 5, sending: 150_000)
        report(40, received: 5, queueDelay: 180_000, sending: 150_000)
        XCTAssertLessThan(controller.bitsPerSecond, 15_000_000)
        report(40, received: 5, sending: 150_000)
        XCTAssertGreaterThan(controller.bitsPerSecond, 16_000_000)
    }

    /// 线路窄过一阵，后来宽了，但一直在抖，又难得滚动一次。抖多高记不到下一次滚动的话，码率一直回不去，画面就一直缩着。
    func testAJitteryLinkThatGotWiderIsNoticedWithLittleToSend() {
        let need: (Double) -> Double = { $0.truncatingRemainder(dividingBy: 10) < 1 ? .infinity : 150_000 }
        for delay in [0.09, 0.15] {
            var controller = RateController(limits: .away), link = PacketLink(capacity: 1_500_000), lowest = Int.max
            run(&controller, &link, need: need, seconds: 120, from: 0)
            link.capacity = 100_000_000
            link.delay = shakyLink(100_000_000, by: delay).delay
            run(&controller, &link, need: need, seconds: 90, from: 120)
            run(&controller, &link, need: need, seconds: 60, from: 210) { _, _, rate in lowest = min(lowest, rate) }
            XCTAssertGreaterThan(lowest, 6_000_000, "\(delay)")
        }
    }

    /// 同样这么抖，但线路只有 3 Mbps，滚动时真的会堵。也当成抖动退回去、接着往上冲，就会一直堵着。
    func testCongestionOnANarrowJitteryLinkIsStillRespected() {
        for (delay, typing) in [(0.09, 150_000.0), (0.15, 150_000), (0.09, 400_000), (0.15, 400_000)] {
            var controller = RateController(limits: .away), link = shakyLink(3_000_000, by: delay), highest = 0, longest: UInt32 = 0
            run(&controller, &link, need: scrollingNowAndThen(typing: typing), seconds: 30, from: 0)
            run(&controller, &link, need: scrollingNowAndThen(typing: typing), seconds: 60, from: 30) { _, report, rate in
                highest = max(highest, rate)
                longest = max(longest, report.queueDelay)
            }
            XCTAssertLessThan(highest, 4_500_000, "\(delay) \(typing)")
            XCTAssertLessThan(longest, 450_000, "\(delay) \(typing)")
        }
    }

    /// 打字时几乎不发数据，不堵说明不了线路宽。码率照样往上爬的话，几秒就爬过了头，每次滚动都把窄线路堵死。
    func testTypingDoesNotClimbPastTheMeasuredWidth() {
        for capacity in [1_500_000.0, 3_000_000] {
            var controller = RateController(limits: .away), link = PacketLink(capacity: capacity), longest: UInt32 = 0
            run(&controller, &link, need: scrollingNowAndThen(), seconds: 30, from: 0)
            run(&controller, &link, need: scrollingNowAndThen(), seconds: 60, from: 30) { _, report, _ in longest = max(longest, report.queueDelay) }
            XCTAssertLessThan(longest, 160_000, "\(capacity)")
            link.capacity = 100_000_000
            run(&controller, &link, need: { _ in 150_000 }, seconds: 90, from: 90)
            XCTAssertGreaterThanOrEqual(controller.bitsPerSecond, 5_000_000, "量到过的宽度也不能一直算数，一分钟以后要重新试")
        }
    }

    /// 堵的时候才量得到线路多宽，而且只在一分钟里算数：线路可能早就好了。
    func testMeasuredWidthCountsForAMinute() {
        var controller = RateController(limits: .away), link = Link(capacity: 12_000_000)
        run(&controller, &link, need: 150_000, seconds: 5, from: 0)
        XCTAssertNil(controller.recentWidth(at: 5_000_000), "没堵过就不知道")
        run(&controller, &link, seconds: 10, from: 5)
        XCTAssertEqual(controller.recentWidth(at: 15_000_000) ?? 0, 12_000_000, accuracy: 1_500_000)
        run(&controller, &link, need: 150_000, seconds: 65, from: 15)
        XCTAssertNil(controller.recentWidth(at: 80_000_000))
    }

    /// 打字时一份回报只有五六个包，十几秒丢一个。照每份回报的比例去平均，丢一个就像丢了几成，等不满半分钟的干净，画面就再也回不到清晰。
    func testAnOccasionalLostPacketDoesNotKeepThePictureEconomical() {
        var controller = RateController(limits: .away), planner = StreamShapePlanner(isLocal: true)
        func run(_ reports: Range<UInt64>, losingEvery interval: UInt64) {
            for i in reports {
                let lost: UInt32 = i % interval == 0 ? 1 : 0
                controller.update(FlowReport(received: 6 - lost, lost: lost, queueDelay: 0, deliveredBitsPerSecond: 400_000), at: i * 50_000, roundTrip: 4_000)
                _ = planner.update(bitsPerSecond: controller.bitsPerSecond, isIdle: true, roundTrip: 4_000, loss: controller.smoothedLoss, recentLoss: controller.recentLoss, at: i * 50_000)
            }
        }
        run(0..<100, losingEvery: 3)
        XCTAssertTrue(planner.shape.toleratesLoss)
        run(100..<1_700, losingEvery: 300)
        XCTAssertFalse(planner.shape.toleratesLoss)
        run(1_700..<3_000, losingEvery: 300)
        XCTAssertFalse(planner.shape.toleratesLoss, "换回清晰以后，偶尔丢一个也不能又换走")
        run(3_000..<4_200, losingEvery: 10)
        XCTAssertTrue(planner.shape.toleratesLoss, "一直丢百分之一以上还是要用省流")
        run(4_200..<8_000, losingEvery: 10)
        XCTAssertTrue(planner.shape.toleratesLoss)
    }

    /// 码率、节奏和画面大小放在一起跑，跟真的发送端一样。换一次大小就多一张整屏的关键帧。
    private struct Stream {
        var rate: RateController, pace: PaceController, planner: StreamShapePlanner, link: Link
        let isLocal: Bool
        private(set) var shape: StreamShape, report = FlowReport(received: 0, lost: 0, queueDelay: 0, deliveredBitsPerSecond: 0)
        private var backlog = 0.0

        init(isLocal: Bool, link: Link) {
            (self.isLocal, self.link) = (isLocal, link)
            rate = RateController(limits: isLocal ? .local : .away)
            pace = PaceController(isLocal: isLocal, targetBitsPerSecond: rate.bitsPerSecond)
            planner = StreamShapePlanner(isLocal: isLocal)
            shape = planner.shape
        }

        /// - Parameter need: 画面在动，最多编得出多快。
        mutating func step(need: Double, at now: Double) {
            let bits = min(need, Double(rate.bitsPerSecond)) * 0.05
            rate.frameEncoded(bytes: Int(bits / 8))
            let sending = min((backlog + bits) / 0.05, pace.bitsPerSecond), micros = UInt64(now * 1_000_000)
            backlog += bits - sending * 0.05
            report = link.step(sending: sending, seconds: 0.05)
            let roundTrip = (isLocal ? 4_000 : 40_000) + UInt64(report.queueDelay)
            rate.update(report, at: micros, roundTrip: roundTrip)
            let new = planner.update(bitsPerSecond: rate.bitsPerSecond, isIdle: rate.isIdle, roundTrip: roundTrip, loss: rate.smoothedLoss, recentLoss: rate.recentLoss, recentWidth: rate.recentWidth(at: micros), at: micros)
            let limits: RateController.Limits = isLocal && !new.toleratesLoss ? .local : .away
            if limits != rate.limits {
                rate.changeLimits(to: limits)
                pace = PaceController(isLocal: limits == .local, targetBitsPerSecond: rate.bitsPerSecond)
            }
            pace.update(report, targetBitsPerSecond: rate.bitsPerSecond, at: micros)
            guard new != shape else { return }
            let width = Double(new.maxWidth ?? 3_456), keyFrame = 60_000 * width * width / (1_920 * 1_920)
            shape = new
            rate.frameEncoded(bytes: Int(keyFrame))
            backlog = keyFrame * 8
        }
    }

    /// 同一局域网，但 Wi-Fi 弱到只剩 5 Mbps。换成省流以后还按局域网的下限 8 Mbps 发，线路一直是满的，一滚动画面就停住。
    func testWeakLocalLinkIsNotKeptOverloadedByTheLocalFloor() {
        for capacity in [3_000_000.0, 5_000_000, 7_000_000] {
            var stream = Stream(isLocal: true, link: Link(capacity: 100_000_000, maxQueueSeconds: 0.3))
            for i in 0..<200 { stream.step(need: .infinity, at: Double(i) * 0.05) }
            stream.link.capacity = capacity
            for i in 200..<400 { stream.step(need: .infinity, at: Double(i) * 0.05) }
            XCTAssertTrue(stream.shape.toleratesLoss)
            for i in 400..<800 {
                stream.step(need: .infinity, at: Double(i) * 0.05)
                XCTAssertLessThan(stream.report.queueDelay, 150_000, "\(capacity)")
            }
            XCTAssertLessThan(Double(stream.rate.bitsPerSecond), capacity * 1.1)
        }
    }

    /// 换成清晰的第一张是整屏的关键帧。照没量过的 50 Mbps 来编有两三 MB，20 Mbps 的线路当场就堵死。
    func testSharpPictureStartsLowOnALinkThatHasBeenCongested() {
        var controller = RateController(limits: .away)
        controller.changeLimits(to: .local)
        XCTAssertEqual(controller.bitsPerSecond, 50_000_000, "没堵过的线路照常起步")
        var link = Link(capacity: 20_000_000)
        run(&controller, &link, seconds: 5, from: 0)
        let measured = controller.bitsPerSecond
        controller.changeLimits(to: .away)
        XCTAssertEqual(controller.bitsPerSecond, min(measured, 20_000_000), "量到过的还算数")
        controller.changeLimits(to: .local)
        XCTAssertEqual(controller.bitsPerSecond, 8_000_000)
        link.capacity = 200_000_000
        link.queuedBits = 0
        run(&controller, &link, seconds: 20, from: 5)
        XCTAssertGreaterThan(controller.bitsPerSecond, 50_000_000, "线路好了要爬得回去")
    }

    /// 两个窗口之间来回切换：线路还是那条，码率照比例变。当成换了一条线路的话，堵过的会掉到下限，切到前面的窗口要糊上十几秒。
    func testChangingTheShareScalesTheRateInsteadOfStartingOver() {
        let front = RateController.Limits.local.scaled(by: 0.7), back = RateController.Limits.local.scaled(by: 0.3)
        XCTAssertEqual(back, .init(floor: 2_400_000, start: 15_000_000, ceiling: 24_000_000))
        // 这条线路一共 30 Mbps，后面的窗口分到 9 Mbps。
        var controller = RateController(limits: back), link = Link(capacity: 9_000_000)
        run(&controller, &link, seconds: 20, from: 0)
        let measured = controller.bitsPerSecond
        XCTAssertGreaterThan(measured, 5_500_000)
        controller.changeShare(by: 7 / 3, limits: front)
        XCTAssertEqual(Double(controller.bitsPerSecond), Double(measured) * 7 / 3, accuracy: 2)
        (link.capacity, link.queuedBits) = (21_000_000, 0)
        run(&controller, &link, seconds: 20, from: 20) { _, report in XCTAssertLessThan(report.queueDelay, 150_000) }
        XCTAssertGreaterThan(controller.bitsPerSecond, 13_000_000, "切到前面以后，分到的要用得起来")
        let before = controller.bitsPerSecond
        controller.changeShare(by: 3 / 7, limits: back)
        XCTAssertEqual(Double(controller.bitsPerSecond), Double(before) * 3 / 7, accuracy: 2)
        controller.changeShare(by: 1 / 0.3, limits: .local)
        XCTAssertLessThanOrEqual(controller.bitsPerSecond, 80_000_000)
    }

    /// 份额变了，但还没超过新的上下限时才照比例，超过的夹到边上。
    func testTheRateStaysInsideTheLimitsOfItsShare() {
        var controller = RateController(limits: .local)
        for i in 0..<400 as Range<UInt64> { controller.update(FlowReport(received: 300, lost: 0, queueDelay: 0, deliveredBitsPerSecond: 80_000_000), at: i * 50_000, roundTrip: 3_000) }
        XCTAssertEqual(controller.bitsPerSecond, 80_000_000)
        controller.changeShare(by: 0.1, limits: RateController.Limits.local.scaled(by: 0.1))
        XCTAssertEqual(controller.bitsPerSecond, 8_000_000)
        controller.changeShare(by: 10, limits: .local)
        XCTAssertEqual(controller.bitsPerSecond, 80_000_000)
    }

    /// 画面没动，只是所有包都慢了一阵，或者偶尔丢一两个。这说明不了线路窄，画面不能跟着缩小，不然字要糊上二十来秒。
    func testStillPictureIsNotShrunkByDelayOrRandomLoss() {
        var stream = Stream(isLocal: false, link: Link(capacity: 100_000_000))
        for i in 0..<300 { stream.step(need: .infinity, at: Double(i) * 0.05) }
        for i in 300..<500 { stream.step(need: 200_000, at: Double(i) * 0.05) }
        stream.link.extraDelay = 120_000
        for i in 500..<600 {
            stream.step(need: 200_000, at: Double(i) * 0.05)
            XCTAssertEqual(stream.shape.maxWidth, 2_560)
        }
        XCTAssertTrue(stream.rate.isIdle)
        var controller = RateController(limits: .away), planner = StreamShapePlanner(isLocal: false), random = SeededRandom(7), link = Link(capacity: 50_000_000)
        run(&controller, &link, seconds: 15, from: 0)
        for i in 300..<6_300 as Range<UInt64> {
            let lost: UInt32 = random.chance(0.05) ? 1 : 0
            controller.update(FlowReport(received: 2 - lost, lost: lost, queueDelay: 0, deliveredBitsPerSecond: 190_000), at: i * 50_000, roundTrip: 40_000)
            let shape = planner.update(bitsPerSecond: controller.bitsPerSecond, isIdle: controller.isIdle, roundTrip: 40_000, loss: controller.smoothedLoss, recentLoss: controller.recentLoss, at: i * 50_000)
            guard shape.maxWidth == 2_560 else { return XCTFail("第 \(i / 20) 秒缩小了") }
        }
    }

    func testStaysInsideTheLimits() {
        var controller = RateController(limits: .away), link = Link(capacity: 500_000)
        run(&controller, &link, seconds: 20, from: 0)
        XCTAssertEqual(controller.bitsPerSecond, 1_000_000)
        link.capacity = 500_000_000
        run(&controller, &link, seconds: 120, from: 20)
        XCTAssertEqual(controller.bitsPerSecond, 20_000_000)
    }

    /// 静止画面几乎不发数据，不能据此把码率推到顶，否则一动起来就把链路灌满。
    func testIdleScreenDoesNotInflateTheTarget() {
        var controller = RateController(limits: .away)
        for i in 0..<2_000 as Range<UInt64> {
            controller.update(FlowReport(received: 2, lost: 0, queueDelay: 0, deliveredBitsPerSecond: 100_000), at: i * 50_000, roundTrip: 40_000)
        }
        XCTAssertEqual(controller.bitsPerSecond, RateController.Limits.away.start)
    }

    func testRedundancyIsOnlyCarriedWhenResendingIsSlow() {
        func expectedLoss(_ lossPercent: UInt32, roundTrip: UInt64) -> Double {
            var controller = RateController(limits: .local)
            for i in 0..<100 as Range<UInt64> {
                controller.update(FlowReport(received: 100 - lossPercent, lost: lossPercent, queueDelay: 0, deliveredBitsPerSecond: 8_000_000), at: i * 50_000, roundTrip: roundTrip)
            }
            return controller.expectedLoss
        }
        XCTAssertEqual(expectedLoss(0, roundTrip: 3_000), 0, "局域网靠重发，不背冗余")
        XCTAssertGreaterThan(expectedLoss(0, roundTrip: 40_000), 0, "外出时没丢包也要防着")
        XCTAssertGreaterThan(expectedLoss(2, roundTrip: 3_000), 0.02)
        XCTAssertGreaterThan(RateController(limits: .away).expectedLoss, 0, "外出的第一帧就该带冗余")
    }

    /// 回报是对方送来的。配过对的一方报来再离谱的数字，被控端也不能崩：人在外面时崩一次就断线了。
    func testAbsurdReportsNeverCrashTheSender() {
        var random = SeededRandom(7)
        let extremes: [UInt32] = [0, 1, 19, 20, 40_001, 80_001, 200_001, 1 << 31, .max - 1, .max]
        func number() -> UInt32 { random.chance(0.7) ? extremes.randomElement(using: &random)! : .random(in: 0 ... .max, using: &random) }
        for isLocal in [true, false] {
            var rate = RateController(limits: isLocal ? .local : .away), pace = PaceController(isLocal: isLocal, targetBitsPerSecond: rate.bitsPerSecond)
            for i in 1...20_000 as ClosedRange<UInt64> {
                let report = FlowReport(received: number(), lost: number(), queueDelay: number(), deliveredBitsPerSecond: number()), now = i * 50_000
                rate.frameEncoded(bytes: Int(number() >> 8))
                rate.update(report, at: now, roundTrip: UInt64(number()))
                pace.update(report, targetBitsPerSecond: rate.bitsPerSecond, at: now)
                XCTAssertTrue((rate.limits.floor...rate.limits.ceiling).contains(rate.bitsPerSecond))
                XCTAssertTrue((1_000_000...600_000_000).contains(pace.bitsPerSecond))
            }
        }
    }

    /// 时刻和编号也是对方送来的，两边都要用它们对时。
    func testAbsurdTimesAndCountersNeverCrashEitherSide() {
        var random = SeededRandom(8), monitor = FlowMonitor(), sync = ClockSync(), now: UInt64 = 1_000_000_000
        let extremes: [UInt64] = [0, 1, 3 << 61, (1 << 63) - 1, 1 << 63, .max - 1, .max]
        func number() -> UInt64 { random.chance(0.7) ? extremes.randomElement(using: &random)! : .random(in: 0 ... .max, using: &random) }
        for _ in 0..<5_000 {
            now += .random(in: 0...50_000, using: &random)
            monitor.received(counter: number(), sentAt: UInt32(truncatingIfNeeded: number()), bytes: 1_192, at: now)
            XCTAssertEqual(monitor.report(at: now).received, 1)
            let there = number()
            sync.record(sent: random.chance(0.5) ? now - 10_000 : number(), remoteReceived: there, remoteSent: there &+ 500, received: now)
            _ = sync.local(fromRemote: number())
            XCTAssertLessThanOrEqual(sync.roundTrip ?? 0, now)
        }
    }

    /// 定时回报和解码线程临时插的回报各自先看表、再抢同一把锁，后抢到的那个看的表可能更早。倒退几微秒不能让主控端崩掉。
    func testReportsReadingTheClockInTheWrongOrderDoNotCrash() {
        var monitor = FlowMonitor()
        _ = monitor.report(at: 100_000)
        _ = monitor.report(at: 99_990)
        monitor.received(counter: 1, sentAt: 0, bytes: 1_200, at: 100_000)
        XCTAssertEqual(Double(monitor.report(at: 110_000).deliveredBitsPerSecond), 960_000, accuracy: 1_000)
    }

    func testMonitorCountsLossAndQueueingAcrossUnrelatedClocks() {
        var monitor = FlowMonitor()
        // 两台机器开机时间不同，时钟差会绕过 32 位边界
        let skew: UInt64 = 0xFFFF_F000
        func send(_ counter: UInt64, at time: UInt64, delay: UInt64) {
            monitor.received(counter: counter, sentAt: UInt32(truncatingIfNeeded: time), bytes: 1_000, at: time + skew + delay)
        }
        for i in 0..<10 as Range<UInt64> { send(i, at: i * 1_000, delay: 5_000) }
        _ = monitor.report(at: skew + 50_000)
        for i in 10..<20 as Range<UInt64> where i != 12 && i != 15 { send(i, at: i * 1_000 + 40_000, delay: 35_000) }
        let report = monitor.report(at: skew + 100_000)
        XCTAssertEqual(report.queueDelay, 0, "一次变慢可能只是 Wi-Fi 走神")
        for round in 1...4 as ClosedRange<UInt64> {
            send(19 + round, at: 40_000 + round * 50_000, delay: 35_000)
            let later = monitor.report(at: skew + 100_000 + round * 50_000)
            XCTAssertEqual(later.queueDelay, round >= 3 ? 30_000 : 0, "持续 200 ms 都慢才算排队")
        }
        XCTAssertEqual(report.received, 8)
        XCTAssertEqual(report.lost, 2)
        XCTAssertEqual(report.deliveredBitsPerSecond, 8 * 8_000 * 20)
    }

    /// 出事时会临时插一份回报，这时才隔了几毫秒、几个包，速度不能差出好几成：码率要按它来降。
    func testReportInsertedEarlyStillMeasuresTheRealSpeed() {
        var monitor = FlowMonitor(), counter: UInt64 = 0
        _ = monitor.report(at: 0)
        func receive(_ count: Int, at now: UInt64) {
            for _ in 0..<count {
                monitor.received(counter: counter, sentAt: 0, bytes: 1_200, at: now)
                counter += 1
            }
        }
        receive(26, at: 40_000)
        XCTAssertEqual(Double(monitor.report(at: 50_000).deliveredBitsPerSecond), 4_992_000, accuracy: 1)
        receive(5, at: 52_000)
        XCTAssertEqual(Double(monitor.report(at: 55_000).deliveredBitsPerSecond), 5_410_000, accuracy: 10_000)
    }

    func testReorderedPacketsAreNotLoss() {
        var monitor = FlowMonitor()
        for counter in [0, 2, 1, 4, 3] as [UInt64] { monitor.received(counter: counter, sentAt: 0, bytes: 1, at: 0) }
        XCTAssertEqual(monitor.report(at: 1).lost, 0)
    }

    func testPacerSpreadsABurstAtTheConfiguredRate() {
        var pacer = PacketPacer(bitsPerSecond: 80_000_000, burstBytes: 16_000), now: UInt64 = 0, sent = 0
        while now < 100_000 {
            if let wait = pacer.take(1_200, at: now) { now += wait } else { sent += 1_200 }
        }
        XCTAssertEqual(Double(sent), 16_000 + 80_000_000 / 8 * 0.1, accuracy: 5_000)
    }

    func testClockSyncPrefersTheShortestRoundTrip() {
        var sync = ClockSync()
        XCTAssertNil(sync.local(fromRemote: 5))
        // 真实偏移 1_000_000。第一次去程排了 60 ms 的队，算出来的偏移会偏大。
        sync.record(sent: 0, remoteReceived: 1_070_000, remoteSent: 1_070_100, received: 80_100)
        sync.record(sent: 100_000, remoteReceived: 1_110_000, remoteSent: 1_110_500, received: 120_500)
        XCTAssertEqual(sync.offset, 1_000_000)
        XCTAssertEqual(sync.roundTrip, 20_000)
        XCTAssertEqual(sync.local(fromRemote: 1_500_000), 500_000)
    }

    func testClockSyncWorksWhenTheRemoteClockIsBehind() {
        var sync = ClockSync()
        sync.record(sent: 9_000_000, remoteReceived: 1_010_000, remoteSent: 1_010_000, received: 9_020_000)
        XCTAssertEqual(sync.offset, -8_000_000)
        XCTAssertEqual(sync.local(fromRemote: 1_010_000), 9_010_000)
    }
}

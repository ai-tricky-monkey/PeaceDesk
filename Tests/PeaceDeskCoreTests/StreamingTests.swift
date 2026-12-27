import XCTest
@testable import PeaceDeskCore

final class StreamingTests: XCTestCase {
    // MARK: 限帧

    /// 模拟采集：每来一帧就问一次，不放行就留着，到点再送。返回送出去的时刻。
    private func throttled(_ arrivals: [UInt64], framesPerSecond: Int) -> [UInt64] {
        var throttle = FrameThrottle(framesPerSecond: framesPerSecond), sent: [UInt64] = [], wake: UInt64?
        for time in arrivals {
            if let due = wake, due < time, throttle.take(at: due) == nil { sent.append(due); wake = nil }
            wake = throttle.take(at: time).map { time + $0 }
            if wake == nil { sent.append(time) }
        }
        if let wake, throttle.take(at: wake) == nil { sent.append(wake) }
        return sent
    }

    func testThrottleKeepsTheTargetRateDespiteJitter() {
        var random = SeededRandom(1)
        let jittery = (0..<600 as Range<UInt64>).map { $0 * 16_667 + 5_000 + UInt64.random(in: 0...6_000, using: &random) }
        XCTAssertGreaterThan(throttled(jittery, framesPerSecond: 60).count, 590, "时刻稍有抖动不能隔一帧丢一帧")
        let fast = (0..<1_200 as Range<UInt64>).map { $0 * 8_333 }
        XCTAssertEqual(Double(throttled(fast, framesPerSecond: 60).count), 600, accuracy: 6)
        XCTAssertEqual(throttled(fast, framesPerSecond: 120).count, 1_200)
    }

    /// 动画的最后一帧如果被限掉又没补上，画面会一直停在倒数第二帧。
    func testLastFrameIsSentEvenWhenItArrivedTooEarly() {
        let sent = throttled([0, 8_000], framesPerSecond: 60)
        XCTAssertEqual(sent.count, 2)
        XCTAssertLessThan(sent[1], 21_000)
    }

    // MARK: 静止补画质

    func testStillPictureIsRefinedForAtLeastHalfASecond() {
        var refinement = StillPictureRefinement()
        refinement.sent(bytes: 150_000, isRepeat: false)
        for index in 0..<29 {
            refinement.sent(bytes: 100, isRepeat: true)
            XCTAssertFalse(refinement.isSharp, "第 \(index) 次：低延迟码控开头几帧都很小，不代表已经清楚")
        }
        refinement.sent(bytes: 100, isRepeat: true)
        XCTAssertTrue(refinement.isSharp)
    }

    func testRefinementStopsEvenIfFramesStayLarge() {
        var refinement = StillPictureRefinement()
        refinement.sent(bytes: 150_000, isRepeat: false)
        for _ in 0..<90 { refinement.sent(bytes: 9_000, isRepeat: true) }
        XCTAssertTrue(refinement.isSharp)
    }

    /// 编辑器里的光标一秒闪两次。每闪一下都重补半秒，等于一直满负荷编码。
    func testBlinkingCursorDoesNotRestartRefinement() {
        var refinement = StillPictureRefinement()
        refinement.sent(bytes: 150_000, isRepeat: false)
        for _ in 0..<40 { refinement.sent(bytes: 100, isRepeat: true) }
        refinement.sent(bytes: 600, isRepeat: false)
        XCTAssertTrue(refinement.isSharp)
        refinement.sent(bytes: 50_000, isRepeat: false)
        XCTAssertFalse(refinement.isSharp, "大幅变化要重新补")
    }

    /// 压低过画质的滚动画面每帧可能只有一两 KB，和光标闪烁一样小，但停下来之后必须补清楚。
    func testCoarsePicturesAreRefinedHoweverSmallTheyWere() {
        var refinement = StillPictureRefinement()
        for _ in 0..<60 { refinement.sent(bytes: 1_000, isRepeat: false, isCoarse: true) }
        XCTAssertFalse(refinement.isSharp)
        for _ in 0..<30 { refinement.sent(bytes: 100, isRepeat: true) }
        XCTAssertTrue(refinement.isSharp)
    }

    /// 静止画面重发时也会变糊：断档后补的帧照着更早的画面编，没编出来的帧重来时压低了画质。几百字节就能糊回去，之前补过的都不算数。
    func testRepeatThatMakesThePictureWorseStartsRefinementOver() {
        for (isCoarse, isRecovery) in [(true, false), (false, true)] {
            var refinement = StillPictureRefinement()
            for _ in 0..<40 { refinement.sent(bytes: 100, isRepeat: true) }
            XCTAssertTrue(refinement.isSharp)
            refinement.sent(bytes: 400, isRepeat: true, isCoarse: isCoarse, isRecovery: isRecovery)
            for _ in 0..<29 { refinement.sent(bytes: 100, isRepeat: true) }
            XCTAssertFalse(refinement.isSharp)
            refinement.sent(bytes: 100, isRepeat: true)
            XCTAssertTrue(refinement.isSharp, "补完照样停下来")
        }
    }

    // MARK: 大面积变化时压低画质

    /// 打字这类小改动要一次到位；整屏换内容时带宽越窄压得越狠，但不能糊到认不出字。
    func testOnlyLargeChangesAreMadeCoarse() {
        let screen = 2_560.0 * 1_656
        XCTAssertNil(ChangeQuality.minQuantizer(changedPixels: screen * 0.01, bitsPerSecond: 5_000_000))
        XCTAssertNil(ChangeQuality.minQuantizer(changedPixels: 0, bitsPerSecond: 1_000_000))
        let limits = [40, 20, 10, 5, 2].map { ChangeQuality.minQuantizer(changedPixels: screen, bitsPerSecond: $0 * 1_000_000) ?? 0 }
        XCTAssertEqual(limits, limits.sorted())
        XCTAssertLessThanOrEqual(limits[1], 32, "20 Mbps 时滚动的文字要看得清")
        XCTAssertEqual(limits.last, 38)
    }

    // MARK: 换编码会话

    private func feed(_ rotation: inout EncoderRotation, milliseconds: Double, seconds: Double, from start: UInt64) -> UInt64? {
        for index in 0..<Int(seconds * 60) {
            let now = start + UInt64(index) * 16_667
            if rotation.record(encodeTime: UInt64(milliseconds * 1_000), at: now) { return now }
        }
        return nil
    }

    func testSlowEncoderIsReplacedAndGivenUpOnWhenItDoesNotHelp() throws {
        var rotation = EncoderRotation(maxFrames: .max)
        XCTAssertNil(feed(&rotation, milliseconds: 8, seconds: 20, from: 0))
        XCTAssertNil(feed(&rotation, milliseconds: 11, seconds: 20, from: 20_000_000), "慢一点不值得换")
        var now = try XCTUnwrap(feed(&rotation, milliseconds: 20, seconds: 20, from: 40_000_000))
        XCTAssertLessThan(now, 45_000_000)
        var renewals = 1
        rotation.renewed(at: now)
        while let next = feed(&rotation, milliseconds: 20, seconds: 60, from: now) {
            XCTAssertGreaterThanOrEqual(next - now, 10_000_000, "两次之间至少隔 10 秒")
            now = next
            rotation.renewed(at: now)
            renewals += 1
        }
        XCTAssertEqual(renewals, 3, "换了几次都没用就不再换")
    }

    func testSessionIsReplacedOnceItHasEncodedAsManyFramesAsAllowed() {
        var rotation = EncoderRotation(maxFrames: 1_000)
        for _ in 1...2 {
            for index in 1..<1_000 as Range<UInt64> { XCTAssertFalse(rotation.record(encodeTime: 8_000, at: index * 8_333)) }
            XCTAssertTrue(rotation.record(encodeTime: 8_000, at: 8_333_000))
            rotation.renewed(at: 0)
        }
    }

    // MARK: 高刷新率

    func testFrameRateFallsBackWhenTheEncoderCannotKeepUp() {
        var governor = FrameRateGovernor(target: 120), now: UInt64 = 0
        func run(seconds: Int, encoding ratio: Double) {
            for index in 0..<seconds * governor.framesPerSecond {
                now += 1_000_000 / UInt64(governor.framesPerSecond)
                governor.frameDue(at: now)
                if Double(index % 100) < ratio * 100 { governor.frameEncoded() }
            }
        }
        run(seconds: 10, encoding: 0.98)
        XCTAssertEqual(governor.framesPerSecond, 120)
        run(seconds: 4, encoding: 0.8)
        XCTAssertEqual(governor.framesPerSecond, 60)
        run(seconds: 50, encoding: 1)
        XCTAssertEqual(governor.framesPerSecond, 60)
        run(seconds: 15, encoding: 1)
        XCTAssertEqual(governor.framesPerSecond, 120, "过一阵再试一次")
    }

    func testSixtyFramesPerSecondIsNeverReduced() {
        var governor = FrameRateGovernor(target: 60)
        for index in 0..<600 as Range<UInt64> { governor.frameDue(at: index * 16_667) }
        XCTAssertEqual(governor.framesPerSecond, 60)
    }

    // MARK: 发送节奏

    func testLocalPaceBacksOffOnLossAndRecoversSlowly() {
        var pace = PaceController(isLocal: true, targetBitsPerSecond: 50_000_000)
        let start = pace.bitsPerSecond, clean = FlowReport(received: 100, lost: 0, queueDelay: 0, deliveredBitsPerSecond: 50_000_000)
        let lossy = FlowReport(received: 90, lost: 10, queueDelay: 0, deliveredBitsPerSecond: 45_000_000)
        pace.update(lossy, targetBitsPerSecond: 50_000_000, at: 0)
        let cut = pace.bitsPerSecond
        XCTAssertLessThan(cut, start)
        pace.update(lossy, targetBitsPerSecond: 50_000_000, at: 50_000)
        XCTAssertEqual(pace.bitsPerSecond, cut, "同一次突发只降一次")
        for index in 1..<100 as Range<UInt64> { pace.update(clean, targetBitsPerSecond: 50_000_000, at: index * 50_000) }
        XCTAssertEqual(pace.bitsPerSecond, cut, "先稳住 5 秒")
        for index in 100..<700 as Range<UInt64> { pace.update(clean, targetBitsPerSecond: 50_000_000, at: index * 50_000) }
        XCTAssertGreaterThan(pace.bitsPerSecond, cut * 2)
    }

    func testAwayPaceFollowsTheTargetAndKeepsBurstsSmall() {
        var pace = PaceController(isLocal: false, targetBitsPerSecond: 5_000_000)
        XCTAssertLessThanOrEqual(pace.burstBytes, 32 * 1_200)
        pace.update(FlowReport(received: 1, lost: 0, queueDelay: 0, deliveredBitsPerSecond: 0), targetBitsPerSecond: 10_000_000, at: 0)
        XCTAssertEqual(pace.bitsPerSecond, 16_000_000)
        pace.update(FlowReport(received: 40, lost: 0, queueDelay: 60_000, deliveredBitsPerSecond: 8_000_000), targetBitsPerSecond: 7_000_000, at: 50_000)
        XCTAssertEqual(pace.bitsPerSecond, 7_000_000, "路上已经在排队，不能再赶")
    }

    /// 两路加起来不能比一路时发得更猛，不然刚开第二个窗口就把 Wi-Fi 的缓冲塞满。来回切换窗口时，量出来的节奏也不能丢。
    func testPaceIsSplitBetweenPicturesAndKeptWhenTheyChangePlaces() {
        for isLocal in [true, false] {
            let alone = PaceController(isLocal: isLocal, targetBitsPerSecond: 10_000_000)
            var front = PaceController(isLocal: isLocal, targetBitsPerSecond: 7_000_000, share: 0.7), back = PaceController(isLocal: isLocal, targetBitsPerSecond: 3_000_000, share: 0.3)
            XCTAssertEqual(front.bitsPerSecond + back.bitsPerSecond, alone.bitsPerSecond, accuracy: 1)
            XCTAssertEqual(front.burstBytes + back.burstBytes, alone.burstBytes, accuracy: 1)
            front.changeShare(to: 0.3, targetBitsPerSecond: 3_000_000)
            back.changeShare(to: 0.7, targetBitsPerSecond: 7_000_000)
            XCTAssertEqual(front.bitsPerSecond + back.bitsPerSecond, alone.bitsPerSecond, accuracy: 1)
            XCTAssertEqual(back.burstBytes, alone.burstBytes * 0.7, accuracy: 1)
        }
        var pace = PaceController(isLocal: true, targetBitsPerSecond: 35_000_000, share: 0.7)
        pace.update(FlowReport(received: 90, lost: 10, queueDelay: 0, deliveredBitsPerSecond: 30_000_000), targetBitsPerSecond: 35_000_000, at: 0)
        let cut = pace.bitsPerSecond
        pace.changeShare(to: 0.3, targetBitsPerSecond: 15_000_000)
        XCTAssertEqual(pace.bitsPerSecond, cut * 3 / 7, accuracy: 1)
    }

    // MARK: 画面的样子

    private func run(_ planner: inout StreamShapePlanner, seconds: Double, from start: Double, bitsPerSecond: Int = 50_000_000, roundTrip: UInt64 = 3_000, loss: Double = 0, width: Double? = nil) -> StreamShape {
        for index in 0..<Int(seconds * 20) {
            _ = planner.update(bitsPerSecond: bitsPerSecond, isIdle: false, roundTrip: roundTrip, loss: loss, recentLoss: loss, recentWidth: width, at: UInt64((start + Double(index) * 0.05) * 1_000_000))
        }
        return planner.shape
    }

    func testLossyNetworkSwitchesToTheTolerantEncoderAndBack() {
        var planner = StreamShapePlanner(isLocal: true)
        XCTAssertFalse(run(&planner, seconds: 10, from: 0).toleratesLoss)
        XCTAssertFalse(run(&planner, seconds: 1, from: 10, loss: 0.02).toleratesLoss, "一阵就过去的丢包不值得换编码器")
        XCTAssertFalse(run(&planner, seconds: 5, from: 11).toleratesLoss)
        XCTAssertTrue(run(&planner, seconds: 3, from: 16, loss: 0.02).toleratesLoss)
        XCTAssertTrue(run(&planner, seconds: 25, from: 19).toleratesLoss)
        XCTAssertFalse(run(&planner, seconds: 10, from: 44).toleratesLoss)
        XCTAssertTrue(run(&planner, seconds: 3, from: 54, roundTrip: 40_000).toleratesLoss)
        XCTAssertTrue(StreamShapePlanner(isLocal: false).shape.toleratesLoss, "外出一开始就用抗丢包的")
    }

    /// 清晰的一帧有一百多 KB，在百兆线路上要走十几毫秒，紧跟着量的来回时间里就有它。画面一直在动，就被当成线路变差换成省流，过半分钟又换回来，一直循环。
    func testOwnFramesOnAHundredMegabitLinkDoNotEndTheSharpPicture() {
        var planner = StreamShapePlanner(isLocal: true)
        XCTAssertFalse(run(&planner, seconds: 60, from: 0, roundTrip: 14_000).toleratesLoss)
        XCTAssertFalse(run(&planner, seconds: 60, from: 60, roundTrip: 33_000).toleratesLoss, "三十帧的内容，一帧可以走三十几毫秒")
        XCTAssertTrue(run(&planner, seconds: 3, from: 120, roundTrip: 40_000).toleratesLoss, "再慢就不是自己的画面造成的")
        XCTAssertTrue(run(&planner, seconds: 200, from: 123, roundTrip: 14_000).toleratesLoss, "省流的一帧很小，这时还有十几毫秒就是线路远")
        XCTAssertFalse(run(&planner, seconds: 40, from: 323).toleratesLoss)
    }

    /// 弱 Wi-Fi 上打字时线路看着很干净，满半分钟就换回清晰，那张两三 MB 的关键帧又把线路堵死两三秒，再换成省流，一直循环。
    func testEachFailedReturnToSharpDoublesTheWait() {
        var planner = StreamShapePlanner(isLocal: true), now = 0.0
        func bad() {
            _ = run(&planner, seconds: 3, from: now, loss: 0.02)
            XCTAssertTrue(planner.shape.toleratesLoss)
            now += 3
        }
        /// 从变好算起，过了多少秒才换回清晰。
        func wait() -> Double {
            let start = now
            while planner.shape.toleratesLoss, now < start + 1_000 { _ = run(&planner, seconds: 1, from: now); now += 1 }
            return now - start
        }
        var waits: [Double] = []
        for _ in 0..<6 { bad(); waits.append(wait()) }
        for (wait, expected) in zip(waits, [30.0, 60, 120, 120, 120, 120]) { XCTAssertEqual(wait, expected, accuracy: 7, "\(waits)") }
        _ = run(&planner, seconds: 150, from: now)
        now += 150
        bad()
        XCTAssertEqual(wait(), 30, accuracy: 7, "站稳过两分钟，就不再记着以前的失败")
    }

    /// 刚堵过，量到线路只有十几兆，撑不起清晰。明知会卡还去换，弱一点的 Wi-Fi 就会每一两分钟自己卡一次。
    func testSharpPictureWaitsWhileTheLinkIsKnownToBeTooNarrow() {
        var planner = StreamShapePlanner(isLocal: true)
        XCTAssertFalse(run(&planner, seconds: 60, from: 0, width: 12_000_000).toleratesLoss, "没卡就不用换走")
        XCTAssertTrue(run(&planner, seconds: 3, from: 60, roundTrip: 60_000).toleratesLoss)
        XCTAssertTrue(run(&planner, seconds: 120, from: 63, width: 12_000_000).toleratesLoss)
        XCTAssertFalse(run(&planner, seconds: 40, from: 183, width: 40_000_000).toleratesLoss)
    }

    /// 窄线路上打字发得少，码率自己就爬上去了。画面一放大，那张关键帧又把线路堵住、缩回去，一直循环。
    func testEachFailedGrowthDoublesTheWait() {
        var planner = StreamShapePlanner(isLocal: false), now = 0.0
        let away: UInt64 = 40_000
        func shrink() {
            XCTAssertEqual(run(&planner, seconds: 3, from: now, bitsPerSecond: 1_200_000, roundTrip: away).maxWidth, 1_600)
            now += 3
        }
        /// 从码率够了算起，过了多少秒才放大。
        func wait() -> Double {
            let start = now
            while planner.shape.maxWidth == 1_600, now < start + 1_000 { _ = run(&planner, seconds: 1, from: now, bitsPerSecond: 3_500_000, roundTrip: away); now += 1 }
            return now - start
        }
        var waits: [Double] = []
        for _ in 0..<7 { shrink(); waits.append(wait()) }
        for (wait, expected) in zip(waits, [10.0, 20, 40, 80, 120, 120, 120]) { XCTAssertEqual(wait, expected, accuracy: 2, "\(waits)") }
        _ = run(&planner, seconds: 150, from: now, bitsPerSecond: 3_500_000, roundTrip: away)
        now += 150
        shrink()
        XCTAssertEqual(wait(), 10, accuracy: 2, "站稳过两分钟，就不再记着以前的失败")
    }

    func testPictureShrinksWhenTheBitrateIsTooLowAndGrowsBackCautiously() {
        var planner = StreamShapePlanner(isLocal: false)
        let away: UInt64 = 40_000
        XCTAssertEqual(run(&planner, seconds: 5, from: 0, bitsPerSecond: 5_000_000, roundTrip: away).maxWidth, 2_560)
        XCTAssertEqual(run(&planner, seconds: 3, from: 5, bitsPerSecond: 3_000_000, roundTrip: away).maxWidth, 1_920)
        let smallest = run(&planner, seconds: 5, from: 8, bitsPerSecond: 1_200_000, roundTrip: away)
        XCTAssertEqual(smallest.maxWidth, 1_600)
        XCTAssertEqual(smallest.maxFramesPerSecond, 30)
        XCTAssertEqual(run(&planner, seconds: 30, from: 13, bitsPerSecond: 2_500_000, roundTrip: away).maxWidth, 1_600, "刚过线就放大会来回跳")
        XCTAssertEqual(run(&planner, seconds: 11, from: 43, bitsPerSecond: 3_500_000, roundTrip: away).maxWidth, 1_920)
        XCTAssertEqual(run(&planner, seconds: 11, from: 54, bitsPerSecond: 8_000_000, roundTrip: away).maxWidth, 2_560)
        var local = StreamShapePlanner(isLocal: true)
        XCTAssertNil(run(&local, seconds: 5, from: 0).maxWidth, "局域网用原始像素")
    }

    /// 编码器编不动清晰画质时，人只能选省流。以前网络好满 30 秒就自己换回去，画面又没了。
    func testAHandPickedTolerantEncoderStaysHoweverGoodTheNetworkIs() {
        let economical = StreamShape(toleratesLoss: true, maxWidth: 2_560)
        var planner = StreamShapePlanner(isLocal: false)
        planner.staysTolerant = true
        XCTAssertEqual(run(&planner, seconds: 120, from: 0), economical)
        planner.staysTolerant = false
        XCTAssertEqual(run(&planner, seconds: 31, from: 120), StreamShape(toleratesLoss: false), "改回自动，网络好就换成清晰")
        planner.staysTolerant = true
        XCTAssertEqual(run(&planner, seconds: 0.05, from: 151), economical, "已经自己换成清晰了，这时再选也算数")
    }

    /// 换一次尺寸就要发一张关键帧，2 Mbps 上要停三四百毫秒，不能分两级各停一次。
    func testVeryNarrowLinkGoesStraightToTheRightSize() {
        var planner = StreamShapePlanner(isLocal: false), widths: [Int?] = []
        for index in 0..<100 as Range<UInt64> {
            let width = planner.update(bitsPerSecond: 1_600_000, isIdle: false, roundTrip: 40_000, loss: 0, recentLoss: 0, at: index * 50_000).maxWidth
            if width != widths.last { widths.append(width) }
            if index == 11 { XCTAssertEqual(width, 1_600, "差得这么远，半秒就该让步") }
        }
        XCTAssertEqual(widths, [2_560, 1_600])
    }
}

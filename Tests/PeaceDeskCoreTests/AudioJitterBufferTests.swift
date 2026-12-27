import XCTest
@testable import PeaceDeskCore

final class AudioJitterBufferTests: XCTestCase {
    // MARK: 丢包、乱序、抖动

    func testEveryFrameIsPlayedOnceInOrderDespiteReorderingAndDuplicates() {
        var random = SeededRandom(1)
        let playback = Playback(playing: Stream(0..<3_000) { _ in
            let delay = UInt64.random(in: 2_000...32_000, using: &random)
            return random.chance(0.2) ? [delay, delay + 15_000] : [delay]
        })
        playback.assertUnbroken(0..<3_000)
    }

    func testLosingTwoPacketsInARowIsInaudible() {
        let playback = Playback(playing: Stream(0..<2_000) { (50..<52).contains($0 % 100) ? [] : [3_000] })
        playback.assertUnbroken(0..<2_000)
    }

    /// 每个包带前两帧，所以连丢三个包只有第一帧救不回来，补偿也只该有这一帧。
    func testLosingThreePacketsInARowConcealsExactlyOneFrame() {
        let playback = Playback(playing: Stream(0..<6_000) { (50..<53).contains($0 % 100) ? [] : [3_000] })
        XCTAssertEqual(playback.buffer.counters, .init(concealed: 60, skipped: 0, interruptions: 0))
        XCTAssertEqual(playback.frames, [0...49] + (0..<59).map { $0 * 100 + 51...$0 * 100 + 149 } + [5_951...5_999])
        for (index, step) in playback.heard.enumerated() where step.missing > 0 {
            XCTAssertEqual(step.missing, 1, "要告诉解码器前面缺了一帧")
            XCTAssertEqual(playback.heard[index - 1].sound, .gap)
        }
        XCTAssertEqual(playback.heard.filter { $0.missing > 0 }.count, 60)
    }

    func testRandomLossNeverBreaksTheSound() {
        var random = SeededRandom(2)
        let playback = Playback(playing: Stream(0..<30_000) { _ in random.chance(0.05) ? [] : [UInt64.random(in: 2_000...6_000, using: &random)] })
        XCTAssertEqual(playback.buffer.counters.interruptions, 0)
        XCTAssertEqual(playback.buffer.counters.skipped, 0)
        XCTAssertLessThan(playback.buffer.counters.concealed, 15, "三个包全丢的概率约万分之一")
    }

    func testFortyMillisecondsOfJitterCausesNoGap() {
        var random = SeededRandom(3)
        let playback = Playback(playing: Stream(0..<6_000) { _ in [UInt64.random(in: 0...40_000, using: &random)] })
        playback.assertUnbroken(0..<6_000)
    }

    /// 隔空投送让 Wi-Fi 每 524 ms 离开信道约 90 ms，期间的包攒到最后一起到。头一次躲不开，之后不该再断。
    func testRegularWiFiStallsAreAbsorbedAfterTheFirstOnes() {
        let playback = Playback(playing: Stream(0..<6_000) { frame in
            let phase = UInt64(frame) * 10_000 % 524_000
            return [2_000 + (phase < 90_000 ? 90_000 - phase : 0)]
        })
        XCTAssertEqual(playback.heard.filter { $0.sound == .gap && $0.at > 1_500_000 }.count, 0)
        XCTAssertEqual(playback.buffer.counters.interruptions, 0)
    }

    /// 每秒卡死 200 ms，等它不值得，断就断了；但不能因此看不见平时的抖动，让其余时间也跟着断。
    func testHopelessStallsDoNotHideOrdinaryJitter() {
        var random = SeededRandom(8)
        let playback = Playback(playing: Stream(0..<6_000) { frame in
            let phase = UInt64(frame % 100)
            return [phase < 20 ? 200_000 - phase * 10_000 : .random(in: 0...40_000, using: &random)]
        })
        let gaps = playback.heard.filter { $0.sound == .gap && $0.at > 35_000_000 && (400_000..<1_000_000).contains($0.at % 1_000_000) }
        XCTAssertEqual(gaps.count, 0)
    }

    /// 有的声卡一次要 85 ms 的数据，八九帧在同一刻取走，最后一帧等于提前了 80 ms。
    func testLargeDeviceBuffersDoNotStarveTheEndOfEachBatch() {
        for blockSize in [128.0, 1_024, 4_096] {
            var playback = Playback(blockSize: blockSize)
            playback.run(until: 1_000_000)
            playback.feed(Stream(0..<3_000, startingAt: 1_000_000) { _ in [3_000] })
            playback.run()
            playback.assertUnbroken(0..<3_000)
        }
    }

    // MARK: 延迟

    /// 每帧随三个包来三次，网络还可能重复送。只有头一次说明网络快慢，否则延迟会白白变大。
    func testLateCopiesDoNotRaiseTheDelay() throws {
        let playback = Playback(playing: Stream(0..<6_000) { $0 < 5_980 ? [3_000, 103_000] : [3_000] })
        playback.assertUnbroken(0..<6_000)
        XCTAssertLessThan(try XCTUnwrap(playback.delays(after: 50_000_000).max()), 60_000)
    }

    func testPlaybackStartsSoonAndNeverWaitsMuchLongerThan120Milliseconds() throws {
        let calm = Playback(playing: Stream(0..<100) { _ in [3_000] })
        XCTAssertLessThan(try XCTUnwrap(calm.time(of: 0)), 80_000)
        // 网络再差，恢复时的等待也有上限（再加声卡一次取数的间隔）。
        var random = SeededRandom(4), rough = Playback(playing: Stream(0..<3_000) { _ in [UInt64.random(in: 0...400_000, using: &random)] })
        rough.run(until: 40_000_000)
        rough.feed(Stream(4_000..<4_400) { _ in [0] })
        rough.run()
        XCTAssertLessThan(try XCTUnwrap(rough.time(of: 4_000)), 40_000_000 + 131_000)
    }

    /// 起播时留了余量，网络一直很稳就该慢慢收回来，而且只靠变速，不丢内容。
    func testQuietNetworkSettlesToALowDelayWithoutDroppingAnything() throws {
        let playback = Playback(playing: Stream(0..<6_000) { _ in [3_000] })
        playback.assertUnbroken(0..<6_000)
        let delays = playback.delays(after: 50_000_000)
        XCTAssertLessThan(try XCTUnwrap(delays.max()), 60_000)
        XCTAssertGreaterThan(try XCTUnwrap(delays.min()), 28_000, "再低就等不到后两个包里的备份了")
    }

    /// 网络差过一阵，缓冲撑到了顶；好了以后也只能靠变速慢慢收，不能一下跳过去。
    func testDelayRaisedByARoughPatchIsReturnedWithoutSkipping() throws {
        let playback = Playback(playing: Stream(0..<9_000) { $0 < 200 ? [UInt64($0 % 12) * 10_000] : [1_000] })
        XCTAssertGreaterThan(try XCTUnwrap(playback.delays(after: 25_000_000, before: 30_000_000).min()), 100_000)
        XCTAssertLessThan(try XCTUnwrap(playback.delays(after: 80_000_000).max()), 60_000)
        XCTAssertEqual(playback.buffer.counters.skipped, 0)
    }

    /// 切到更快的线路（不再绕 VPN），每个包都早到了 400 ms：延迟要马上降下来，不能等上半分钟。
    func testDelayFallsAtOnceWhenEveryPacketSuddenlyTakesLessTime() throws {
        let playback = Playback(playing: Stream(0..<2_000) { [$0 < 500 ? 403_000 : 3_000] })
        XCTAssertLessThan(try XCTUnwrap(playback.delays(after: 6_000_000).max()), 80_000)
        XCTAssertEqual(playback.buffer.counters.interruptions, 0)
    }

    func testTwoHundredPartsPerMillionOfDriftForTenMinutes() throws {
        for rate in [0.9998, 1.0002] {
            var random = SeededRandom(5)
            let playback = Playback(playing: Stream(0..<60_000, rate: rate) { _ in [UInt64.random(in: 2_000...8_000, using: &random)] })
            playback.assertUnbroken(0..<60_000)
            let early = playback.delays(after: 60_000_000, before: 120_000_000), late = playback.delays(after: 540_000_000)
            XCTAssertEqual(try XCTUnwrap(late.max()), try XCTUnwrap(early.max()), accuracy: 6_000, "延迟不能越积越多，也不能越来越薄")
            XCTAssertLessThan(try XCTUnwrap(late.max()), 70_000)
            XCTAssertTrue(playback.speeds.allSatisfy { (0.996...1.004).contains($0) })
        }
    }

    /// 声卡停了半秒（换输出设备时会这样），积压要一次跳掉，跳的时候把经过的帧都交出来。
    func testBacklogAfterADeviceStallIsSkippedOnce() throws {
        var playback = Playback()
        playback.feed(Stream(0..<1_500) { _ in [3_000] })
        playback.run(until: 5_000_000)
        playback.freezeDevice(for: 500_000)
        playback.run()
        let skips = playback.heard.compactMap { if case .skip(let frames) = $0.sound { frames } else { nil } }
        XCTAssertEqual(skips.count, 1)
        let passed = try XCTUnwrap(skips.first)
        XCTAssertEqual(passed, Array(passed[0]..<passed[0] + passed.count), "解码器要一帧不落地经过")
        XCTAssertEqual(playback.buffer.counters, .init(concealed: 0, skipped: passed.count - 1, interruptions: 0))
        XCTAssertLessThan(try XCTUnwrap(playback.delays(after: 8_000_000).max()), 80_000)
    }

    /// 声音停了 10 秒再打开（用户按了停止，或者重建了输出），要马上放当下的，不放旧的，也不用先适应一阵。
    func testLongPauseOfTheDeviceResumesWithCurrentSoundAtOnce() throws {
        var playback = Playback()
        playback.feed(Stream(0..<2_000) { _ in [3_000] })
        playback.run(until: 5_000_000)
        playback.freezeDevice(for: 10_000_000)
        playback.run()
        XCTAssertLessThan(playback.timeOfFirstSound(after: 14_990_000), 15_030_000)
        XCTAssertLessThan(try XCTUnwrap(playback.delays(after: 14_990_000).max()), 100_000, "一帧旧的都不能漏出来")
        XCTAssertEqual(playback.frames.last?.upperBound, 1_999)
    }

    /// 多出来不到 60 ms 不能跳，只能靠变速追。
    func testSmallBacklogIsDrainedBySpeedAlone() {
        var playback = Playback()
        playback.feed(Stream(0..<3_000) { _ in [3_000] })
        playback.run(until: 5_000_000)
        playback.freezeDevice(for: 40_000)
        playback.run()
        playback.assertUnbroken(0..<3_000)
        XCTAssertEqual(playback.speeds.max() ?? 0, 1.004, accuracy: 0.0001)
    }

    // MARK: 中断和恢复

    /// 网络断 3 秒：编号照走，中间的全丢了。
    func testResumesAfterAThreeSecondNetworkOutage() {
        let playback = Playback(playing: Stream(0..<2_000) { (500..<800).contains($0) ? [] : [3_000] })
        // 800 号包里带着 799 和 798。
        playback.assertInterruptedOnce(expecting: [0...499, 798...1_999], resumedBy: 8_003_000)
        XCTAssertEqual(playback.heard.first { $0.sound == .frame(798) }?.missing, 298)
    }

    /// 对方暂停 3 秒：编号接着原来的数，但每帧都比原来晚了 3 秒。
    func testResumesAfterTheSenderPausesForThreeSeconds() {
        var playback = Playback(playing: Stream(0..<500) { _ in [3_000] })
        playback.run(until: 8_000_000)
        playback.feed(Stream(500..<1_700, startingAt: 8_000_000) { _ in [3_000] })
        playback.run()
        playback.assertInterruptedOnce(expecting: [0...1_699], resumedBy: 8_003_000)
    }

    /// 对方采集漏了不到 100 ms：编号没跳，后面的都晚了这么多。不能当成重开了流，把还没放的扔掉。
    func testShortCaptureGapLosesNothing() {
        for gap in [30_000, 90_000] as [UInt64] {
            var playback = Playback()
            playback.feed(Stream(0..<500) { _ in [3_000] })
            playback.feed(Stream(500..<1_000, startingAt: 5_000_000 + gap) { _ in [3_000] })
            playback.run()
            XCTAssertEqual(playback.frames, [0...999])
            XCTAssertEqual(playback.buffer.counters.skipped, 0)
        }
    }

    /// 切到更慢的线路（换了网络、改走 VPN），每个包都晚了 400 ms：断一次就该适应，不能一直等原来的速度。
    func testAdaptsWhenEveryPacketSuddenlyTakesLonger() throws {
        let playback = Playback(playing: Stream(0..<2_000) { [$0 < 500 ? 3_000 : 403_000] })
        playback.assertInterruptedOnce(expecting: [0...1_999], resumedBy: 5_403_000)
        XCTAssertLessThan(try XCTUnwrap(playback.delays(after: 6_000_000).max()), 403_000 + 80_000)
    }

    /// 断网时路由器攒下的包，恢复后隔 0.3 ms 一个涌来，要几十毫秒才来完。等它来完直接回到当下：
    /// 不从旧的开始放，不边放边跳，也不因为这一次把延迟抬高半分钟。
    func testStaleBurstAfterAnOutageIsNotReplayed() throws {
        for outage in [30, 100, 300] {
            for start in 3_401...3_408 {
                let playback = Playback(playing: Stream(0..<start + 1_000) { frame in
                    let late = frame - start, waiting = late < 0 ? 0 : outage * 10_000 + late * 300 - late * 10_000
                    return [3_000 + UInt64(max(0, waiting))]
                })
                XCTAssertEqual(playback.buffer.counters.interruptions, 1)
                XCTAssertEqual(playback.frames.count, 2, "\(playback.frames)")
                XCTAssertEqual(playback.frames.last?.upperBound, start + 999)
                XCTAssertLessThan(try XCTUnwrap(playback.delays(after: UInt64(start + outage) * 10_000).max()), 80_000)
            }
        }
    }

    /// 被控端重开声音采集后编号从 0 重来，重启过的话连时钟都从头走。不认的话会把新包全当成旧包丢掉，从此没有声音。
    func testRestartedSenderIsHeardAgain() {
        for (first, clock) in [(0, 77_000_000), (0, 0), (0, 40_000_000), (4_900, 0), (6_000, 0)] as [(UInt32, UInt64)] {
            var playback = Playback(playing: Stream(0..<5_000) { _ in [3_000] })
            playback.run(until: 50_400_000)
            playback.feed(Stream(0..<1_000, firstSequence: first, startingAt: 50_400_000, clock: clock) { _ in [3_000] })
            playback.run()
            playback.assertInterruptedOnce(expecting: [0...4_999, 0...999], resumedBy: 50_403_000)
        }
    }

    func testSequenceNumbersWrapAround() {
        func sounds(from first: UInt32) -> [Playback.Sound] {
            var random = SeededRandom(6)
            return Playback(playing: Stream(0..<2_000, firstSequence: first) { $0 < 1_990 && random.chance(0.1) ? [] : [UInt64.random(in: 0...30_000, using: &random)] }).heard.map(\.sound)
        }
        let wrapped = sounds(from: .max - 700)
        XCTAssertEqual(wrapped, sounds(from: 5_000))
        XCTAssertEqual(wrapped.last, .frame(1_999))
    }

    // MARK: 静音

    /// 静音时每 100 ms 才来一个包，中间的空档不是丢包；声音再响起时第一帧就要听得到。
    func testSparseSilenceIsNotMistakenForLoss() {
        let playback = Playback(playing: Stream(0..<3_000, isSilent: { (200..<1_500).contains($0) || (2_000..<2_605).contains($0) }) { _ in [3_000] })
        XCTAssertEqual(playback.buffer.counters, .init())
        XCTAssertEqual(playback.frames, [0...199, 1_500...1_999, 2_605...2_999])
    }

    /// 静音里增减几帧没人听得见，所以延迟应该马上回到目标，而不是花十几秒变速。
    func testSilenceIsUsedToReturnToTheTargetAtOnce() throws {
        // 开头 2 秒网络很差，缓冲被撑大；之后一直很稳。声音在第 35 秒停 1 秒。
        let playback = Playback(playing: Stream(0..<4_000, isSilent: { (3_500..<3_600).contains($0) }) { $0 < 200 ? [UInt64($0 % 9) * 10_000] : [1_000] })
        XCTAssertEqual(playback.buffer.counters.interruptions, 0)
        XCTAssertGreaterThan(try XCTUnwrap(playback.delays(after: 34_000_000, before: 35_000_000).max()), 65_000)
        XCTAssertLessThan(try XCTUnwrap(playback.delays(after: 36_000_000).max()), 60_000)
        XCTAssertEqual(playback.frames.last, 3_600...3_999)
    }

    /// 声音快结束时网络变差了：趁安静先把缓冲加够，声音再响起时才不会断。
    func testSilenceIsUsedToGetReadyForAWorseNetwork() {
        let playback = Playback(playing: Stream(0..<4_500, isSilent: { (3_500..<3_700).contains($0) }) { frame in
            let isRough = (3_450..<3_500).contains(frame) || (3_700..<4_490).contains(frame)
            return [isRough ? UInt64(frame % 9) * 10_000 : 1_000]
        })
        XCTAssertEqual(playback.heard.filter { $0.sound == .gap && $0.at > 36_000_000 }.count, 0)
        XCTAssertEqual(playback.frames.last, 3_700...4_499)
    }

    /// 声音的结尾丢了，接着是静音：静音不经过解码器，要等下一个有声音的帧再告诉它缺过。
    func testFramesLostBeforeSilenceAreReportedWithTheNextSound() {
        let playback = Playback(playing: Stream(0..<300, isSilent: { (100..<150).contains($0) }) { (95..<103).contains($0) ? [] : [3_000] })
        XCTAssertEqual(playback.frames, [0...94, 150...299])
        XCTAssertGreaterThanOrEqual(playback.heard.first { $0.sound == .frame(150) }?.missing ?? 0, 5)
        XCTAssertEqual(playback.heard.filter { $0.missing > 0 }.count, 1)
    }

    func testStreamThatStopsDuringSilenceAndLaterContinues() {
        var playback = Playback(playing: Stream(0..<300, isSilent: { $0 >= 200 }) { _ in [3_000] })
        playback.run(until: 20_000_000)
        playback.feed(Stream(300..<800, startingAt: 20_000_000) { _ in [3_000] })
        playback.run()
        XCTAssertEqual(playback.frames, [0...199, 300...799])
        XCTAssertEqual(playback.buffer.counters, .init(), "静音里断开没人听得出来")
    }

    /// 静音包晚了一秒一起到，略过它们不丢任何声音，状态里不该显示成跳帧。
    func testLateSilenceIsNotCountedAsSkippedSound() {
        let playback = Playback(playing: Stream(0..<1_000, isSilent: { (200..<600).contains($0) }) { [3_000 + ((400..<500).contains($0) ? UInt64(500 - $0) * 10_000 : 0)] })
        XCTAssertEqual(playback.buffer.counters, .init())
        XCTAssertEqual(playback.frames, [0...199, 600...999])
    }

    func testNothingIsCountedBeforeTheFirstSound() {
        var buffer = AudioJitterBuffer()
        for i in 0..<500 as Range<UInt64> { XCTAssertEqual(buffer.next(at: i * 10_000), .conceal) }
        XCTAssertEqual(buffer.counters, .init())
        XCTAssertEqual(buffer.speed, 1)
    }

    // MARK: 不可信的输入

    /// 没人取声音时（还没开始播放）也不能无限攒着，开始后从最近的声音放起。
    func testMemoryIsBoundedWhenNobodyListens() throws {
        var playback = Playback()
        playback.feed(Stream(0..<20_100) { _ in [3_000] })
        playback.freezeDevice(for: 200_000_000)
        playback.receivePending()
        XCTAssertLessThanOrEqual(playback.buffer.storedFrames, 100)
        playback.run()
        XCTAssertEqual(playback.frames.count, 1)
        XCTAssertGreaterThan(try XCTUnwrap(playback.frames.first).lowerBound, 19_980)
        XCTAssertEqual(playback.frames.last?.upperBound, 20_099)
    }

    func testHostileNumbersNeitherCrashNorHangNorPoisonALaterStream() {
        var random = SeededRandom(7), buffer = AudioJitterBuffer()
        for i in 0..<20_000 as Range<UInt64> {
            let sequence = random.chance(0.3) ? UInt32.random(in: 0...5_000, using: &random) : .random(in: 0...(.max), using: &random)
            let packet = AudioPacket(sequence: sequence, capturedAt: .random(in: 0...(i < 10_000 ? .max : 1_000_000), using: &random),
                                     frames: [random.bytes(4), [], random.chance(0.5) ? [] : random.bytes(4)])
            buffer.receive(packet, at: i * 500)
            if i % 20 == 0 { _ = buffer.next(at: i * 500) }
            XCTAssertLessThanOrEqual(buffer.storedFrames, 100)
        }
        // 编号每次都往前跳到头，时刻也编得对得上：再多也不能把内部的位置推到溢出。
        for i in 0..<450_000 as Range<UInt64> {
            buffer.receive(AudioPacket(sequence: UInt32(truncatingIfNeeded: i &* 0x7FFF_FFFF), capturedAt: i &* 0x7FFF_FFFF &* 10_000, frames: [[1]]), at: 10_000_000)
        }
        var playback = Playback(buffer: buffer)
        playback.freezeDevice(for: 10_000_000)
        playback.feed(Stream(0..<1_000, startingAt: 10_000_000) { _ in [3_000] })
        playback.run()
        XCTAssertEqual(playback.frames.last?.upperBound, 999)
        XCTAssertLessThan(playback.frames.last?.lowerBound ?? .max, 100)
    }
}

/// 一段假的声音流，每帧的内容就是它的号码。
private struct Stream {
    var arrivals: [(at: UInt64, packet: AudioPacket)] = []
    var sentAt: [Int: UInt64] = [:]

    /// - Parameters:
    ///   - rate: 对方的 10 ms 等于本机多少个 10 ms。
    ///   - clock: 对方的时钟比本机快多少。
    ///   - delays: 每个包在路上花的时间；空表示丢了，多个表示重复。
    init(_ frames: Range<Int>, firstSequence: UInt32? = nil, startingAt start: UInt64? = nil, rate: Double = 1, clock: UInt64 = 77_000_000,
         isSilent: (Int) -> Bool = { _ in false }, delays: (Int) -> [UInt64]) {
        let firstSequence = firstSequence ?? 5_000 + UInt32(frames.lowerBound), start = start ?? UInt64(frames.lowerBound) * 10_000
        for frame in frames {
            let index = frame - frames.lowerBound, time = start + UInt64(Double(index) * 10_000 * rate)
            sentAt[frame] = time
            // 和发送端一样：静音的头三帧照发，之后每 100 ms 一个小包。
            if isSilent(frame), isSilent(frame - 3), frame % 10 != 0 { continue }
            var payload = (0..<3).map { frame - $0 }.filter { $0 >= frames.lowerBound }.map { isSilent($0) ? [] : Self.payload($0) }
            while payload.count > 1, payload.last == [] { payload.removeLast() }
            let packet = AudioPacket(sequence: firstSequence &+ UInt32(index), capturedAt: clock + time, frames: payload)
            for delay in delays(frame) { arrivals.append((time + delay, packet)) }
        }
        arrivals.sort { $0.at < $1.at }
    }

    private static func payload(_ frame: Int) -> [UInt8] {
        var writer = ByteWriter()
        writer.put(UInt32(frame))
        return writer.bytes
    }
}

/// 一块假声卡，默认每 512 个采样点来要一次数据。时间全是算出来的，不真等。
private struct Playback {
    enum Sound: Equatable { case frame(Int), silence, gap, skip([Int]) }

    var buffer = AudioJitterBuffer()
    private(set) var heard: [(at: UInt64, sound: Sound, missing: Int)] = []
    private(set) var speeds: [Double] = []
    private var delays: [(at: UInt64, delay: Double)] = []
    private var pending: ArraySlice<(at: UInt64, packet: AudioPacket)> = []
    private var sentAt: [Int: UInt64] = [:]
    private let blockSize: Double
    private var queued = 0.0
    private var clock = 0.0

    init(buffer: AudioJitterBuffer = AudioJitterBuffer(), blockSize: Double = 512) {
        self.buffer = buffer
        self.blockSize = blockSize
    }

    init(playing stream: Stream) {
        self.init()
        feed(stream)
        run()
    }

    /// 放出来的帧，连号的合成一段。每段之间就是没放出来的或者重来的。
    var frames: [ClosedRange<Int>] {
        var runs: [ClosedRange<Int>] = []
        for case .frame(let frame) in heard.map(\.sound) {
            if let last = runs.last, last.upperBound + 1 == frame { runs[runs.count - 1] = last.lowerBound...frame } else { runs.append(frame...frame) }
        }
        return runs
    }

    func time(of frame: Int) -> UInt64? { heard.first { $0.sound == .frame(frame) }?.at }
    func timeOfFirstSound(after start: UInt64) -> UInt64 { heard.first { if case .frame = $0.sound { $0.at >= start } else { false } }?.at ?? .max }

    /// 从发出到放出来一共多久，微秒。
    func delays(after start: UInt64, before end: UInt64 = .max) -> [Double] { delays.filter { $0.at > start && $0.at < end }.map(\.delay) }

    mutating func feed(_ stream: Stream) {
        pending += stream.arrivals
        sentAt.merge(stream.sentAt) { $1 }
    }

    mutating func freezeDevice(for time: UInt64) { clock += Double(time) }

    mutating func receivePending() {
        while let next = pending.first, Double(next.at) <= clock {
            buffer.receive(next.packet, at: next.at)
            pending.removeFirst()
        }
    }

    /// 不给 `end` 就放到最后一帧为止。
    mutating func run(until end: UInt64? = nil) {
        while clock < end.map({ Double($0) }) ?? .infinity {
            receivePending()
            while queued < blockSize {
                if end == nil, pending.isEmpty, buffer.storedFrames == 0 { return }
                pull()
            }
            queued -= blockSize
            clock += blockSize / 0.048
        }
    }

    private mutating func pull() {
        let now = UInt64(clock)
        switch buffer.next(at: now) {
        case .play([], let missing): heard.append((now, .silence, missing))
        case .play(let bytes, let missing):
            let frame = Self.frame(bytes)
            heard.append((now, .frame(frame), missing))
            if let sent = sentAt[frame] { delays.append((now, clock + queued / 0.048 - Double(sent))) }
        case .conceal: heard.append((now, .gap, 0))
        case .skip(let frames): heard.append((now, .skip(frames.map(Self.frame)), 0))
        }
        speeds.append(buffer.speed)
        queued += 480 / buffer.speed
    }

    private static func frame(_ bytes: [UInt8]) -> Int {
        var reader = ByteReader(bytes)
        return Int((try? reader.get(UInt32.self)) ?? 0)
    }

    /// 每一帧都按顺序放了，没有补偿、跳过和断流。
    func assertUnbroken(_ expected: Range<Int>, line: UInt = #line) {
        XCTAssertEqual(buffer.counters, .init(), line: line)
        XCTAssertEqual(frames, [ClosedRange(expected)], line: line)
    }

    /// 只断了一次，断开前后一帧不少，恢复得也快。
    func assertInterruptedOnce(expecting expected: [ClosedRange<Int>], resumedBy resumed: UInt64, line: UInt = #line) {
        XCTAssertEqual(frames, expected, line: line)
        XCTAssertEqual(buffer.counters, .init(concealed: AudioJitterBuffer.concealableFrames, skipped: 0, interruptions: 1), line: line)
        XCTAssertLessThan(timeOfFirstSound(after: resumed), resumed + 131_000, line: line)
    }
}

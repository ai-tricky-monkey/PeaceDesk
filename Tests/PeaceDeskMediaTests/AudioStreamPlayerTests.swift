import PeaceDeskCore
import Synchronization
import XCTest
@testable import PeaceDeskMedia

/// 真编码、真解码，网络和声卡是假的，时间全是算出来的。
final class AudioStreamPlayerTests: XCTestCase {
    // MARK: 网络不好时

    /// 随机丢 5%，另外每 5 秒连丢 3 个包。
    func testSixtySecondsWithLossHasNoGapsAndNoClicks() throws {
        var random = AudioTestRandom(1)
        var playback = try OfflinePlayback(Tone.stream(0..<6_000) { (400..<403).contains($0 % 500) || random.chance(0.05) ? [] : [3_000] })
        playback.run(seconds: 60)
        playback.assertSmooth(from: 0.1)
        let stats = playback.player.stats
        XCTAssertGreaterThanOrEqual(stats.concealedFrames, 12, "连丢三个包，只有头一帧救不回来")
        XCTAssertLessThan(stats.concealedFrames, 30)
        XCTAssertEqual(stats.interruptions, 0)
        XCTAssertEqual(stats.skippedFrames, 0)
    }

    func testFortyMillisecondsOfJitterIsInaudible() throws {
        var random = AudioTestRandom(2)
        var playback = try OfflinePlayback(Tone.stream(0..<6_000) { _ in [UInt64.random(in: 0...40_000, using: &random)] })
        playback.run(seconds: 60)
        playback.assertSmooth(from: 0.15)
        playback.assertNothingLost()
    }

    /// 两台 Mac 的时钟差 200 ppm，10 分钟就是 120 ms，不跟着变速必然断流或越积越多。
    func testTenMinutesOfClockDriftNeitherBreaksNorAddsDelay() {
        let delays = Mutex<[[Double]]>([])
        DispatchQueue.concurrentPerform(iterations: 2) { index in
            var random = AudioTestRandom(3), measured: [Double] = []
            guard var playback = try? OfflinePlayback(Tone.stream(0..<60_100, rate: [0.9998, 1.0002][index]) { _ in [UInt64.random(in: 2_000...8_000, using: &random)] }) else { return }
            for minute in 0..<10 {
                playback.run(seconds: 60)
                playback.assertSmooth(from: minute == 0 ? 0.1 : 0)
                playback.forgetSound()
                measured.append(playback.player.stats.bufferedMilliseconds)
            }
            playback.assertNothingLost()
            delays.withLock { $0.append(measured) }
        }
        XCTAssertEqual(delays.withLock { $0.count }, 2)
        for measured in delays.withLock({ $0 }) {
            for delay in measured.dropFirst() { XCTAssertEqual(delay, measured[1], accuracy: 12, "每分钟的延迟 \(measured)") }
        }
    }

    func testReorderedAndRepeatedPacketsAreInaudible() throws {
        var random = AudioTestRandom(4)
        var playback = try OfflinePlayback(Tone.stream(0..<2_000) { _ in
            let delay = UInt64.random(in: 1_000...26_000, using: &random)
            return random.chance(0.3) ? [delay, delay + 9_000, delay + 200_000] : [delay]
        })
        playback.run(seconds: 19.9)
        playback.assertSmooth(from: 0.15)
        playback.assertNothingLost()
    }

    func testSequenceNumbersWrapAround() throws {
        var playback = try OfflinePlayback(Tone.stream(0..<1_000, firstSequence: .max - 400) { _ in [3_000] })
        playback.run(seconds: 9.9)
        playback.assertSmooth(from: 0.1)
        playback.assertNothingLost()
    }

    func testDamagedPacketsAreCountedAndIgnored() throws {
        var random = AudioTestRandom(5), arrivals = Tone.stream(0..<1_000) { _ in [3_000] }, damaged = 0
        for index in arrivals.indices {
            let good = arrivals[index].packet
            let junk = switch index % 4 {
            case 0: random.bytes(.random(in: 0...1_500, using: &random))
            case 1: [RealtimeKind.audio.rawValue] + random.bytes(.random(in: 0...300, using: &random))
            case 2: Array(good.dropLast(.random(in: 1...good.count, using: &random)))
            default: good + [0]
            }
            if (try? AudioPacket(junk)) == nil, arrivals[index].at < 10_900_000 {
                arrivals.append((arrivals[index].at + 1, junk))
                damaged += 1
            }
        }
        var playback = try OfflinePlayback(arrivals)
        playback.run(seconds: 9.9)
        playback.assertSmooth(from: 0.1)
        playback.assertNothingLost()
        XCTAssertGreaterThan(damaged, 900)
        XCTAssertEqual(playback.player.stats.damagedPackets, damaged)
    }

    /// 包的格式对，里面的声音却是坏的：不能崩，不能炸耳朵，好的来了要能接上。
    func testUndecodableSoundIsCoveredUp() throws {
        var random = AudioTestRandom(6)
        var playback = try OfflinePlayback(Tone.stream(0..<1_000, damage: { (300..<500).contains($0) ? random.bytes(.random(in: 1...300, using: &random)) : nil }) { _ in [3_000] })
        playback.run(seconds: 9.9)
        XCTAssertLessThan(playback.sound.map(abs).max() ?? 9, 1.2)
        XCTAssertGreaterThan(playback.player.stats.damagedPackets, 50, "不然就成了状态全好却没有声音")
        XCTAssertLessThan(playback.sound(from: 5.5, to: 9.8).largestStep, Tone.steepest * 1.5)
        XCTAssertGreaterThan(playback.sound(from: 5.5, to: 9.8).audioBlocks.map(\.loudness).min() ?? 0, 0.3)
    }

    // MARK: 中断、静音

    /// 对方停 3 秒再继续：声音淡出，之后自动接上，都不出爆音。
    func testResumesAfterTheSenderStopsForThreeSeconds() throws {
        for keepsNumbering in [true, false] {
            let later = Tone.stream(300..<800, firstSequence: keepsNumbering ? 1_300 + 300 : 1_300, startingAt: 7_000_000) { _ in [3_000] }
            var playback = try OfflinePlayback(Tone.stream(0..<300, firstSequence: 1_000) { _ in [3_000] } + later)
            playback.run(seconds: 10.9)
            XCTAssertLessThan(playback.sound.largestStep, Tone.steepest * 1.5)
            XCTAssertEqual(playback.sound(from: 3.3, to: 6).loudness, 0)
            XCTAssertGreaterThan(playback.sound(from: 6.15, to: 10.8).audioBlocks.map(\.loudness).min() ?? 0, 0.3)
            XCTAssertEqual(playback.player.stats.interruptions, 1)
            XCTAssertEqual(playback.player.stats.concealedFrames, AudioJitterBuffer.concealableFrames)
        }
    }

    /// 声卡停了两秒没来取（换输出设备时会这样），再来时直接接到当下，接的地方不能「啪」地响。
    func testDevicePauseJumpsToTheCurrentSoundWithoutAClick() throws {
        var playback = try OfflinePlayback(Tone.stream(0..<1_000) { _ in [3_000] })
        playback.run(seconds: 3)
        playback.pauseDevice(seconds: 2)
        playback.run(seconds: 3)
        XCTAssertLessThan(playback.sound.largestStep, Tone.steepest * 1.5)
        // 隔了很久，解码器从头适应，头几帧由轻到响。
        XCTAssertGreaterThan(playback.sound(from: 3.1, to: 5.9).audioBlocks.map(\.loudness).min() ?? 0, 0.3)
        XCTAssertEqual(playback.player.stats.interruptions, 0)
        XCTAssertTrue((20...80).contains(playback.player.stats.bufferedMilliseconds), "\(playback.player.stats)")
    }

    /// 从发送端走一遍：出声、安静、再出声，中间系统还停了一阵不给数据。
    func testQuietPassagesFromARealSenderAreNotCountedAsTrouble() throws {
        let sent = SentAudio(), sender = try AudioStreamSender(bitRate: 128_000, noticesIdleCapture: false, send: sent.add)
        var arrivals: [(at: UInt64, packet: [UInt8])] = []
        for (index, frame) in AudioTestTone().frames(0..<1_500).enumerated() {
            let time = 1_000_000 + UInt64(index) * 10_000
            if (700..<900).contains(index) { continue }
            sender.append((300..<1_000).contains(index) ? [Float](repeating: 0, count: 960) : frame, capturedAt: time)
            arrivals += sent.take().map { (time + 13_000, $0) }
        }
        var playback = try OfflinePlayback(arrivals)
        playback.run(seconds: 14.9)
        XCTAssertLessThan(playback.sound.largestStep, Tone.steepest * 1.5)
        XCTAssertEqual(playback.sound(from: 3.3, to: 9.9).map(abs).max() ?? 1, 0, accuracy: 0.001)
        XCTAssertGreaterThan(playback.sound(from: 10.2, to: 14.8).audioBlocks.map(\.loudness).min() ?? 0, 0.3)
        playback.assertNothingLost()
    }

    /// 采集漏了一小段，或者重建时停了一阵：声音在半当中断开，又从半当中开始，两头都不能「啪」地响。
    func testCaptureInterruptedInTheMiddleOfSoundDoesNotClick() throws {
        let sound = AudioTestTone().frames(0..<200).flatMap { $0 }
        for (missing, length) in [(1, 480), (3, 60), (25, 480), (33, 60), (66, 480)] {
            let sent = SentAudio(), sender = try AudioStreamSender(bitRate: 128_000, noticesIdleCapture: false, send: sent.add)
            var arrivals: [(at: UInt64, packet: [UInt8])] = []
            for index in 1..<200 {
                let time = 1_000_000 + UInt64(index) * 10_000
                if index % 10 == 0 { sender.fillIdleTime(at: time) }
                if !(103..<103 + missing).contains(index) {
                    for start in stride(from: 0, to: 480, by: length) {
                        let first = 2 * (index * 480 + start)
                        sender.append(Array(sound[first..<first + 2 * length]), capturedAt: time + UInt64(start) * 1_000 / 48, now: time)
                    }
                }
                arrivals += sent.take().map { (time + 13_000, $0) }
            }
            var playback = try OfflinePlayback(arrivals)
            playback.run(seconds: 1.9)
            XCTAssertLessThan(playback.sound.largestStep, Tone.steepest * 1.5, "漏了 \(missing) 帧，每次给 \(length) 个采样点")
        }
    }

    // MARK: 音量和状态

    func testVolumeAndMuteFadeInsteadOfClicking() throws {
        var playback = try OfflinePlayback(Tone.stream(0..<1_000) { _ in [3_000] })
        let player = playback.player
        XCTAssertEqual(player.volume, 1)
        XCTAssertFalse(player.isMuted)
        playback.run(seconds: 2)
        player.volume = 0.25
        playback.run(seconds: 1)
        player.isMuted = true
        playback.run(seconds: 1)
        player.volume = 0.5
        playback.run(seconds: 1)
        player.isMuted = false
        playback.run(seconds: 1)
        player.volume = 7
        XCTAssertEqual(player.volume, 1, "超出范围的取最近的")
        playback.run(seconds: 1)
        for (start, loudness) in [(1.0, 0.3536), (2.1, 0.0884), (3.1, 0), (4.1, 0), (5.1, 0.1768), (6.1, 0.3536)] as [(Double, Float)] {
            XCTAssertEqual(playback.sound(from: start, to: start + 0.8).loudness, loudness, accuracy: 0.02, "第 \(start) 秒")
        }
        XCTAssertLessThan(playback.sound.largestStep, Tone.steepest * 1.5)
    }

    func testStatsReportTheDelayOnlyWhilePlaying() throws {
        let player = try AudioStreamPlayer()
        XCTAssertEqual(player.stats, .init())
        var playback = try OfflinePlayback(Tone.stream(0..<500) { _ in [3_000] }, player: player)
        playback.run(seconds: 4)
        XCTAssertTrue((25...75).contains(player.stats.bufferedMilliseconds), "\(player.stats)")
        playback.run(seconds: 3)
        XCTAssertEqual(player.stats.bufferedMilliseconds, 0, accuracy: 11)
    }

    /// 一次要很多、只要一点点、一点都不要，都不能崩。
    func testAnyAmountCanBeRenderedAtOnce() throws {
        let player = try AudioStreamPlayer()
        for (at, packet) in Tone.stream(0..<20, startingAt: 0, delays: { _ in [0] }) { player.receive(packet, at: at) }
        for count in [0, 1, 2, 7, 96_000, 1_000_000] {
            var samples = [Float](repeating: 99, count: count)
            samples.withUnsafeMutableBufferPointer { player.render(into: $0, at: 300_000) }
            XCTAssertTrue(samples.dropLast(count % 2).allSatisfy { abs($0) <= 1 })
        }
    }
}

/// 440 和 620 Hz 的正弦波，每 5 帧正好是整数个周期，所以编好的几秒可以反复用；相邻两帧相位不同，接错了就会跳变。
private enum Tone {
    static let steepest = AudioTestTone().steepest
    private static let encoded: [[UInt8]] = {
        guard let encoder = try? OpusEncoder(bitRate: 128_000) else { return [] }
        return AudioTestTone().frames(0..<300).compactMap { try? encoder.encode($0) }
    }()

    private static func frame(_ index: Int) -> [UInt8] { encoded[index < 300 ? index : 100 + index % 200] }

    /// - Parameters:
    ///   - rate: 对方的 10 ms 等于本机多少个 10 ms。
    ///   - damage: 换掉某一帧的内容。
    ///   - delays: 每个包在路上花的微秒数；空表示丢了，多个表示重复。
    static func stream(_ frames: Range<Int>, firstSequence: UInt32 = 1_000, startingAt start: UInt64 = 1_000_000, rate: Double = 1,
                       damage: (Int) -> [UInt8]? = { _ in nil }, delays: (Int) -> [UInt64]) -> [(at: UInt64, packet: [UInt8])] {
        var arrivals: [(at: UInt64, packet: [UInt8])] = [], recent: [[UInt8]] = []
        for (index, frame) in frames.enumerated() {
            let time = start + UInt64(Double(index) * 10_000 * rate)
            recent = [damage(frame) ?? Self.frame(frame)] + recent.prefix(2)
            let packet = AudioPacket(sequence: firstSequence &+ UInt32(index), capturedAt: 50_000_000 + time, frames: recent).encoded()
            for delay in delays(frame) { arrivals.append((time + delay, packet)) }
        }
        return arrivals
    }
}

/// 一块假声卡：每 512 个采样点来取一次，声音都留下来检查。第一个包在第 1 秒发出，录音也从那时开始。
private struct OfflinePlayback: Sendable {
    let player: AudioStreamPlayer
    private(set) var sound: [Float] = []
    private var pending: ArraySlice<(at: UInt64, packet: [UInt8])>
    private var clock = 1_000_000.0

    init(_ arrivals: [(at: UInt64, packet: [UInt8])], player: AudioStreamPlayer? = nil) throws {
        self.player = try player ?? AudioStreamPlayer()
        pending = arrivals.sorted { $0.at < $1.at }[...]
    }

    mutating func pauseDevice(seconds: Double) { clock += seconds * 1_000_000 }

    mutating func run(seconds: Double) {
        let end = clock + seconds * 1_000_000
        var block = [Float](repeating: 0, count: 1_024)
        while clock < end {
            while let next = pending.first, Double(next.at) <= clock {
                player.receive(next.packet, at: next.at)
                pending.removeFirst()
            }
            block.withUnsafeMutableBufferPointer { player.render(into: $0, at: UInt64(clock)) }
            sound += block
            clock += 512 / 0.048
        }
    }

    /// 几分钟的声音很占内存，查完就扔。
    mutating func forgetSound() { sound.removeAll(keepingCapacity: true) }

    func sound(from start: Double, to end: Double) -> [Float] { Array(sound[2 * Int(start * 48_000)..<2 * Int(end * 48_000)]) }

    /// 没有爆音（相邻采样点不突跳），也没有断音（每 10 ms 都够响）。
    func assertSmooth(from start: Double, line: UInt = #line) {
        XCTAssertLessThan(sound.largestStep, Tone.steepest * 1.5, "爆音", line: line)
        let levels = sound(from: start, to: Double(sound.count / 960) / 100).audioBlocks.map(\.loudness)
        XCTAssertGreaterThan(levels.min() ?? 0, 0.25, "第 \(start + Double(levels.firstIndex { $0 <= 0.25 } ?? 0) / 100) 秒声音断了", line: line)
        XCTAssertLessThan(levels.max() ?? 1, 0.42, line: line)
    }

    func assertNothingLost(line: UInt = #line) {
        var stats = player.stats
        stats.bufferedMilliseconds = 0
        stats.damagedPackets = 0
        XCTAssertEqual(stats, .init(), line: line)
    }
}

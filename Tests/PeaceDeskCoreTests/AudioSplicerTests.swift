import XCTest
@testable import PeaceDeskCore

final class AudioSplicerTests: XCTestCase {
    func testFramesThatFollowEachOtherAreUntouched() {
        var splicer = AudioSplicer()
        for frame in AudioTestTone().frames(0..<20) { XCTAssertEqual(splicer.append(frame, follows: true), frame) }
    }

    /// 丢了的帧用刚才的声音顶上，再接回真正的声音，全程既没有跳变，也没有变小的缺口。
    func testLostFramesSoundLikeTheToneContinues() {
        for hertz in [60.0, 100, 440, 1_000, 3_000, 9_000] {
            for lost in 1...3 {
                let tone = AudioTestTone(left: hertz, right: hertz * 1.5), sound = play(tone.frames(0..<30), losing: 10..<10 + lost)
                XCTAssertLessThan(sound.largestStep, tone.steepest * 1.25, "\(hertz) Hz 丢 \(lost) 帧")
                let normal = sound[..<9_600].loudness
                for (index, block) in sound.audioBlocks.enumerated() {
                    XCTAssertGreaterThan(block.loudness, normal * (1 - 0.17 * Float(lost)) - 0.02, "\(hertz) Hz 丢 \(lost) 帧，第 \(index) 块")
                }
            }
        }
    }

    /// 一直没有新声音：60 ms 里越来越轻，不是突然没声，也不是一直嗡嗡响。
    func testLongGapFadesOutGradually() {
        let tone = AudioTestTone()
        var splicer = AudioSplicer(), sound = tone.frames(0..<10).flatMap { splicer.append($0, follows: true) }
        for _ in 0..<9 { sound += splicer.conceal() }
        XCTAssertLessThan(sound.largestStep, tone.steepest * 1.1)
        let levels = sound.audioBlocks.dropFirst(9).map(\.loudness)
        for (louder, quieter) in zip(levels[..<levels.index(levels.startIndex, offsetBy: 7)], levels.dropFirst()) { XCTAssertGreaterThan(louder, quieter) }
        XCTAssertGreaterThan(levels[levels.startIndex + 1], levels[levels.startIndex] * 0.85, "第一帧几乎听不出来")
        XCTAssertEqual(sound.suffix(3 * 960).map(abs).max(), 0)
    }

    /// 等到的是原来那一帧，但这时重复的波形已经走到别的相位了。
    func testSoundResumingAtAnyPhaseDoesNotClick() {
        let tone = AudioTestTone(left: 440, right: 733)
        for concealed in 1...8 {
            for resumed in 10..<16 {
                var splicer = AudioSplicer(), sound = tone.frames(0..<10).flatMap { splicer.append($0, follows: true) }
                for _ in 0..<concealed { sound += splicer.conceal() }
                for (index, frame) in tone.frames(resumed..<resumed + 10).enumerated() { sound += splicer.append(frame, follows: index > 0) }
                XCTAssertLessThan(sound.largestStep, tone.steepest * 1.25, "补 \(concealed) 帧后接第 \(resumed) 帧")
            }
        }
    }

    /// 每隔一帧丢一帧，补出来的又成了下一次补偿的依据，不能越补越怪。
    func testRepeatedLossesStaySmooth() {
        let tone = AudioTestTone(left: 440, right: 620)
        var splicer = AudioSplicer(), sound: [Float] = []
        for (index, frame) in tone.frames(0..<200).enumerated() {
            sound += index > 10 && index % 2 == 0 ? splicer.conceal() : splicer.append(frame, follows: index % 2 == 0)
        }
        XCTAssertLessThan(sound.largestStep, tone.steepest * 1.3)
        for block in sound.audioBlocks { XCTAssertGreaterThan(block.loudness, 0.27) }
    }

    /// 噪声前后对不上，硬接会冒出比原来响得多的尖峰。
    func testConcealedNoiseIsNeverLouderThanBefore() {
        var random = SeededRandom(1)
        for _ in 0..<50 {
            var splicer = AudioSplicer()
            for _ in 0..<4 { _ = splicer.append((0..<960).map { _ in Float.random(in: -0.4...0.4, using: &random) }, follows: true) }
            for _ in 0..<6 { XCTAssertLessThanOrEqual(splicer.conceal().map(abs).max() ?? 1, 0.4) }
        }
    }

    func testSilenceStaysSilentAndSoundStartsAndStopsWithoutClicks() {
        let tone = AudioTestTone(), silence = [Float](repeating: 0, count: 960)
        var splicer = AudioSplicer(), sound = splicer.conceal() + splicer.append(silence, follows: false) + splicer.conceal()
        XCTAssertEqual(sound, [Float](repeating: 0, count: 3 * 960))
        // 从波形的中间开始，又在中间停下。
        for (index, frame) in tone.frames(3..<13).enumerated() { sound += splicer.append(frame, follows: index > 0) }
        for _ in 0..<3 { sound += splicer.append(silence, follows: false) }
        XCTAssertLessThan(sound.largestStep, tone.steepest * 1.25)
        XCTAssertEqual(Array(sound.suffix(2 * 960)), silence + silence)
    }

    func testSkippingAheadIsBlended() {
        let tone = AudioTestTone(), frames = tone.frames(0..<60)
        for landing in 25..<40 {
            var splicer = AudioSplicer()
            var sound = frames[..<20].flatMap { splicer.append($0, follows: true) }
            sound += splicer.append(AudioSplicer.blend(from: frames[20], to: frames[landing]), follows: true)
            sound += frames[(landing + 1)...].flatMap { splicer.append($0, follows: true) }
            XCTAssertLessThan(sound.largestStep, tone.steepest * 1.25, "跳到第 \(landing) 帧")
        }
    }

    private func play(_ frames: [[Float]], losing lost: Range<Int>) -> [Float] {
        var splicer = AudioSplicer()
        return frames.enumerated().flatMap { index, frame in
            lost.contains(index) ? splicer.conceal() : splicer.append(frame, follows: index != lost.upperBound)
        }
    }
}

// MARK: 声音测试共用

/// 48 kHz 立体声正弦波。左右频率不同，声道串了或者反了就会露馅。
struct AudioTestTone {
    var left = 440.0, right = 620.0, amplitude = 0.5

    /// 每帧 10 ms，左右交错。
    func frames(_ range: Range<Int>) -> [[Float]] {
        range.map { frame in
            (0..<480).flatMap { i in [left, right].map { Float(sin(2 * .pi * $0 * Double(frame * 480 + i) / 48_000) * amplitude) } }
        }
    }

    /// 相邻两个采样点本来最多差多少。明显比这大的就是爆音。
    var steepest: Float { Float(2 * sin(.pi * max(left, right) / 48_000) * amplitude) }
}

extension Collection<Float> {
    /// 同一声道相邻两个采样点的最大落差。
    var largestStep: Float { zip(self, dropFirst(2)).reduce(0) { Swift.max($0, abs($1.0 - $1.1)) } }
    var loudness: Float { (reduce(0) { $0 + $1 * $1 } / Float(count)).squareRoot() }
}

extension [Float] {
    /// 切成 10 ms 一块。
    var audioBlocks: [ArraySlice<Float>] { stride(from: 0, to: count - 959, by: 960).map { self[$0..<$0 + 960] } }
}

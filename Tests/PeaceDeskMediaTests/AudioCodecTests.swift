import Accelerate
import PeaceDeskCore
import XCTest
@testable import PeaceDeskMedia

final class AudioCodecTests: XCTestCase {
    func testToneSurvivesTheRoundTrip() throws {
        let encoder = try OpusEncoder(bitRate: 128_000), decoder = try OpusDecoder(), tone = AudioTestTone()
        var sound: [Float] = []
        for frame in tone.frames(0..<200) {
            let packet = try encoder.encode(frame)
            XCTAssertLessThan(packet.count, 400, "一个包要带得下三帧")
            let decoded = try decoder.decode(packet, missing: 0)
            XCTAssertEqual(decoded.count, 960, "头一帧系统给得少，也要补齐")
            sound += decoded
        }
        XCTAssertLessThan(sound.largestStep, tone.steepest * 1.25)
        for block in sound.audioBlocks.dropFirst(3) { XCTAssertEqual(block.loudness, 0.3536, accuracy: 0.03) }
        // 编码器要预看 6.5 ms，声音晚这么多。它还会削掉极低的音，相位跟着偏一点，所以不要求分毫不差；声道反了或者晚了一帧会远远超出。
        let original = [Float](repeating: 0, count: 2 * 312) + tone.frames(0..<200).flatMap { $0 }
        XCTAssertLessThan(zip(sound, original).dropFirst(9_600).map { $0 - $1 }.loudness, 0.08)
    }

    func testDecoderRejectsDamageAndKeepsWorking() throws {
        var random = AudioTestRandom(1)
        let encoder = try OpusEncoder(bitRate: 128_000), decoder = try OpusDecoder(), tone = AudioTestTone()
        var rejected = 0, sound: [Float] = []
        for (index, frame) in tone.frames(0..<600).enumerated() {
            let packet = try encoder.encode(frame)
            guard (100..<500).contains(index) else {
                sound += try decoder.decode(packet, missing: 0)
                continue
            }
            let damaged = switch index % 4 {
            case 0: random.bytes(.random(in: 1...400, using: &random))
            case 1: Array(packet.prefix(.random(in: 0..<packet.count, using: &random)))
            case 2: [packet[0]] + random.bytes(packet.count)
            default: [UInt8(packet[0] | 3)] + packet.dropFirst()
            }
            do {
                let decoded = try decoder.decode(damaged, missing: 0)
                XCTAssertEqual(decoded.count, 960)
                XCTAssertTrue(decoded.allSatisfy { abs($0) <= 1 }, "坏数据解出来的声音可能响得吓人")
            } catch { rejected += 1 }
        }
        XCTAssertGreaterThan(rejected, 100)
        XCTAssertThrowsError(try decoder.decode([], missing: 0), "空的是静音，不该交给解码器")
        for block in sound.audioBlocks.suffix(50) { XCTAssertEqual(block.loudness, 0.3536, accuracy: 0.03) }
    }

    /// 缺了很多帧，声音在这期间变轻了：不先告诉解码器，接上的头几帧会比原来响十几倍。
    func testSoundAfterALongGapIsNotLouderThanItShouldBe() throws {
        for gap in [10, 200] {
            let encoder = try OpusEncoder(bitRate: 128_000), decoder = try OpusDecoder()
            let loud = AudioTestTone(left: 300, right: 300, amplitude: 0.7).frames(0..<50), quiet = AudioTestTone(left: 300, right: 300, amplitude: 0.05).frames(50..<70 + gap)
            let packets = try (loud + quiet).map { try encoder.encode($0) }
            for packet in packets[..<50] { _ = try decoder.decode(packet, missing: 0) }
            let sound = try packets[(50 + gap)...].enumerated().flatMap { index, packet in try decoder.decode(packet, missing: index == 0 ? gap : 0) }
            XCTAssertLessThan(sound.map(abs).max() ?? 1, 0.1, "缺 \(gap) 帧")
        }
    }

    func testUnusableBitRateThrows() {
        for bitRate in [0, -1, 1_000_000_000] { XCTAssertThrowsError(try OpusEncoder(bitRate: bitRate), "\(bitRate)") }
    }

    /// 从采集来的声音里可能有坏值，不能让编码器带着它一路坏下去。
    func testBrokenSamplesDoNotSpoilLaterSound() throws {
        let encoder = try OpusEncoder(bitRate: 128_000), decoder = try OpusDecoder()
        var sound: [Float] = []
        for (index, var frame) in AudioTestTone().frames(0..<100).enumerated() {
            if (20..<23).contains(index) { for i in stride(from: 0, to: 960, by: 7) { frame[i] = [.nan, .infinity, -.infinity, 1e30][i % 4] } }
            sound += try decoder.decode(try encoder.encode(frame), missing: 0)
        }
        XCTAssertTrue(sound.allSatisfy { abs($0) <= 1 })
        for block in sound.audioBlocks.suffix(50) { XCTAssertEqual(block.loudness, 0.3536, accuracy: 0.03) }
    }
}

// MARK: 声音测试共用
// 和 PeaceDeskCoreTests 里的几乎一样：两个测试目标互相引不到。名字带 Audio，免得和同一目标里别的测试撞上。

/// 固定种子的随机数，失败时能重现。
struct AudioTestRandom: RandomNumberGenerator {
    private var state: UInt64
    init(_ seed: UInt64) { state = seed &+ 0x9E37_79B9_7F4A_7C15 }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func bytes(_ count: Int) -> [UInt8] { (0..<count).map { _ in UInt8.random(in: 0...255, using: &self) } }
    mutating func chance(_ probability: Double) -> Bool { Double.random(in: 0..<1, using: &self) < probability }
}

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

extension AccelerateBuffer where Self: Collection, Element == Float {
    /// 同一声道相邻两个采样点的最大落差。
    var largestStep: Float { vDSP.maximumMagnitude(vDSP.subtract(Array(dropFirst(2)), Array(prefix(count - 2)))) }
    var loudness: Float { vDSP.rootMeanSquare(self) }
}

extension [Float] {
    /// 切成 10 ms 一块。
    var audioBlocks: [ArraySlice<Float>] { stride(from: 0, to: count - 959, by: 960).map { self[$0..<$0 + 960] } }
}

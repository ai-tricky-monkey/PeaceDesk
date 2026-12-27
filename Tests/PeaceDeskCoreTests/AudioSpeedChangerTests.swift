import XCTest
@testable import PeaceDeskCore

final class AudioSpeedChangerTests: XCTestCase {
    func testNormalSpeedDoesNotTouchTheSound() {
        let input = AudioTestTone(left: 3_000, right: 17_000).frames(0..<20)
        var changer = AudioSpeedChanger()
        let output = input.flatMap { changer.play($0, speed: 1) }
        XCTAssertEqual(output.count, 20 * 960)
        let delay = output.count - 2 * 16
        for (played, original) in zip(output[(2 * 16)...], input.joined().prefix(delay)) { XCTAssertEqual(played, original, accuracy: 0.0001) }
    }

    func testDurationChangesByExactlyThatMuch() {
        let frame = [Float](repeating: 0, count: 960)
        for speed in [0.996, 0.9998, 1.0002, 1.004] {
            var changer = AudioSpeedChanger()
            let played = (0..<6_000).reduce(0) { total, _ in total + changer.play(frame, speed: speed).count / 2 }
            XCTAssertEqual(Double(played), 6_000 * 480 / speed, accuracy: 2, "速度 \(speed)")
        }
    }

    /// 变速只该让音调跟着变 0.4%，不该多出别的声音。左右声道各用一个频率，一起查。
    func testToneStaysCleanWhilePlayingFasterOrSlower() {
        for (hertz, cleanliness) in [(100.0, 70.0), (1_000, 70), (6_000, 70), (12_000, 65), (16_000, 50)] {
            for speed in [0.996, 1.0013, 1.004] {
                let tone = AudioTestTone(left: hertz, right: hertz * 0.7)
                var changer = AudioSpeedChanger()
                let sound = tone.frames(0..<40).flatMap { changer.play($0, speed: speed) }.dropFirst(960)
                let left = stride(from: 960, to: sound.endIndex, by: 2).map { sound[$0] }, right = stride(from: 961, to: sound.endIndex, by: 2).map { sound[$0] }
                XCTAssertGreaterThan(signalToNoise(left, hertz: tone.left * speed), cleanliness, "\(hertz) Hz，速度 \(speed)")
                XCTAssertGreaterThan(signalToNoise(right, hertz: tone.right * speed), cleanliness, "\(hertz) Hz，速度 \(speed)")
            }
        }
    }

    func testChangingSpeedAllTheTimeDoesNotClick() {
        var random = SeededRandom(1), changer = AudioSpeedChanger()
        let tone = AudioTestTone(left: 440, right: 5_000)
        let sound = tone.frames(0..<300).flatMap { changer.play($0, speed: .random(in: 0.996...1.004, using: &random)) }
        XCTAssertLessThan(sound.dropFirst(2 * 32).largestStep, tone.steepest * 1.01)
        for block in sound.audioBlocks.dropFirst() { XCTAssertEqual(block.loudness, 0.3536, accuracy: 0.01) }
    }

    /// 减去频率最吻合的正弦波，剩下的都是杂音。
    private func signalToNoise(_ sound: [Float], hertz: Double) -> Double {
        let angle = 2 * .pi * hertz / 48_000
        var (ss, sc, cc, xs, xc) = (0.0, 0.0, 0.0, 0.0, 0.0)
        for (i, x) in sound.enumerated() {
            let s = sin(angle * Double(i)), c = cos(angle * Double(i))
            ss += s * s; sc += s * c; cc += c * c; xs += Double(x) * s; xc += Double(x) * c
        }
        let determinant = ss * cc - sc * sc, a = (xs * cc - xc * sc) / determinant, b = (xc * ss - xs * sc) / determinant
        var signal = 0.0, noise = 0.0
        for (i, x) in sound.enumerated() {
            let fitted = a * sin(angle * Double(i)) + b * cos(angle * Double(i))
            signal += fitted * fitted
            noise += (Double(x) - fitted) * (Double(x) - fitted)
        }
        return 10 * log10(signal / noise)
    }
}

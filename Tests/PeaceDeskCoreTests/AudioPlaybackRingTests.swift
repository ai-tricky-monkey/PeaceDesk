import XCTest
@testable import PeaceDeskCore

final class AudioPlaybackRingTests: XCTestCase {
    func testSoundComesOutUnchangedAndInOrder() {
        var random = SeededRandom(1), next = 0, played: [Float] = []
        let ring = AudioPlaybackRing(), sound = AudioTestTone().frames(0..<500).flatMap { $0 }
        while next < sound.count {
            let count = 2 * Int.random(in: 1...3_000, using: &random)
            ring.write(Array(sound[next..<min(sound.count, next + count)]))
            next += count
            while ring.filled >= 700 { played += read(ring, frames: Int.random(in: 1...700, using: &random)) }
        }
        XCTAssertGreaterThan(played.count, 460_000, "绕了十几圈")
        // 开头 10 ms 是渐强。
        XCTAssertEqual(Array(played[960...]), Array(sound[960..<played.count]))
        XCTAssertLessThan(played.largestStep, AudioTestTone().steepest * 1.1)
        XCTAssertEqual(ring.starvations, 0)
    }

    /// 解码线程来不及时，声音要收得干净，补上后再渐强，每断一次只记一次。
    func testRunningDryFadesOutAndBackInWithoutClicks() {
        let tone = AudioTestTone(), ring = AudioPlaybackRing()
        var played: [Float] = []
        for episode in 1...3 {
            ring.write(tone.frames(3..<7).flatMap { $0 })
            for _ in 0..<8 { played += read(ring, frames: 512) }
            XCTAssertEqual(ring.starvations, episode)
            XCTAssertEqual(played.suffix(960).map(abs).max(), 0)
        }
        XCTAssertLessThan(played.largestStep, tone.steepest * 1.3)
    }

    func testRunningDryDuringSilenceIsNotReported() {
        let ring = AudioPlaybackRing()
        for _ in 0..<2 {
            XCTAssertEqual(read(ring, frames: 4_096), [Float](repeating: 0, count: 8_192))
            ring.write([Float](repeating: 0, count: 960))
        }
        XCTAssertEqual(ring.starvations, 0)
    }

    /// 播放线程靠这个决定要提前备多少。
    func testReportsHowCloseItCameToRunningDry() {
        let ring = AudioPlaybackRing()
        XCTAssertNil(ring.takeLowestLevel(), "还没人来取过")
        ring.write([Float](repeating: 0, count: 2_000))
        for frames in [300, 500, 0] { _ = read(ring, frames: frames) }
        XCTAssertEqual(ring.takeLowestLevel(), 200)
        XCTAssertNil(ring.takeLowestLevel())
        for frames in [100, 412, 88] { _ = read(ring, frames: frames) }
        XCTAssertEqual(ring.takeLowestLevel(), -312, "负数是没给够多少")
    }

    func testVolumeChangesGradually() {
        let ring = AudioPlaybackRing()
        func hear(_ volume: Float) -> [Float] {
            ring.volume = volume
            ring.write([Float](repeating: 0.5, count: 2_000))
            return read(ring, frames: 1_000)
        }
        let played = hear(1) + hear(0) + hear(0.25) + hear(1)
        XCTAssertEqual([999, 1_999, 2_999, 3_999].map { played[$0 * 2] }, [0.5, 0, 0.125, 0.5])
        XCTAssertLessThan(played.dropFirst(960).largestStep, 0.5 / 400)
    }

    /// 写得太多时宁可丢掉，不能盖掉还没放的。
    func testOverfillingKeepsWhatWasThere() {
        let ring = AudioPlaybackRing()
        ring.write((0..<2 * AudioPlaybackRing.capacity).map { Float($0) })
        ring.write([Float](repeating: -1, count: 2_000))
        XCTAssertEqual(ring.filled, AudioPlaybackRing.capacity)
        XCTAssertEqual(Array(read(ring, frames: AudioPlaybackRing.capacity)[960...]), (960..<2 * AudioPlaybackRing.capacity).map { Float($0) })
        XCTAssertEqual(ring.filled, 0)
    }

    /// 读写在两个线程上同时进行，每个点都不能丢、不能重、不能读到写了一半的。
    func testWriterAndReaderRunAtTheSameTime() {
        let ring = AudioPlaybackRing(), total = 400_000
        let writer = Thread {
            var next = 0
            while next < total {
                let count = min(total - next, 1 + next % 977, AudioPlaybackRing.capacity - ring.filled)
                ring.write((next..<next + count).flatMap { [Float($0), Float(-$0)] })
                next += count
            }
        }
        writer.start()
        var next = 0, wrong = 0
        while next < total {
            let count = min(total - next, 1 + next % 613)
            guard ring.filled >= count else { continue }
            let samples = read(ring, frames: count)
            for i in 0..<count where next + i >= 480 && (samples[2 * i] != Float(next + i) || samples[2 * i + 1] != Float(-next - i)) { wrong += 1 }
            next += count
        }
        XCTAssertEqual(wrong, 0)
        XCTAssertEqual(ring.starvations, 0)
    }

    private func read(_ ring: AudioPlaybackRing, frames: Int) -> [Float] {
        // 预先填上垃圾，漏写的地方就会露出来。
        var samples = [Float](repeating: 99, count: 2 * frames)
        samples.withUnsafeMutableBufferPointer { ring.read(into: $0) }
        return samples
    }
}

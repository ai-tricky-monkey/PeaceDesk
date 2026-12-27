import XCTest
@testable import PeaceDeskCore

final class AudioPacketTests: XCTestCase {
    func testRoundTripKeepsEveryFrameAndMarksSilence() throws {
        let packets = [
            AudioPacket(sequence: 0, capturedAt: 0, frames: [[]]),
            AudioPacket(sequence: .max, capturedAt: .max, frames: [[0xF4, 1, 2], [], [9]]),
            AudioPacket(sequence: 7, capturedAt: 123_456_789, frames: [[UInt8](repeating: 5, count: 300), [UInt8](repeating: 6, count: 256)]),
        ]
        for packet in packets {
            let bytes = packet.encoded()
            XCTAssertEqual(bytes.first, RealtimeKind.audio.rawValue)
            XCTAssertEqual(try AudioPacket(bytes), packet)
            XCTAssertNil(try RealtimeMessage(bytes), "小消息的解析要放过它")
        }
        XCTAssertLessThanOrEqual(packets[0].encoded().count, 20, "静音包要极小")
    }

    /// 重复的旧帧只是备份，放不下就少带，绝不能让整个包超长而被隧道丢掉。
    func testOversizedPacketDropsTheOldestFramesFirst() throws {
        let big = [UInt8](repeating: 1, count: 500), small = [UInt8](repeating: 2, count: 20)
        let cases: [(frames: [[UInt8]], kept: Int)] = [
            ([big, big, big], 2), ([small, big, big], 3), ([[UInt8](repeating: 3, count: AudioPacket.maxFrameSize), small], 1), ([small, small, small, small], 3),
        ]
        for (frames, kept) in cases {
            let bytes = AudioPacket(sequence: 1, capturedAt: 2, frames: frames).encoded()
            XCTAssertLessThanOrEqual(bytes.count, 1_164)
            XCTAssertEqual(try AudioPacket(bytes).frames, Array(frames.prefix(kept)))
        }
    }

    func testDamagedPacketsThrow() throws {
        let good = AudioPacket(sequence: 3, capturedAt: 4, frames: [[1, 2, 3], [4], []]).encoded()
        for cut in 0..<good.count { XCTAssertThrowsError(try AudioPacket(good.prefix(cut)), "只剩 \(cut) 字节") }
        XCTAssertThrowsError(try AudioPacket(good + [0]), "多出来的字节")
        var wrongKind = good
        wrongKind[0] = RealtimeKind.video.rawValue
        XCTAssertThrowsError(try AudioPacket(wrongKind))
        XCTAssertThrowsError(try AudioPacket(AudioPacket(sequence: 0, capturedAt: 0, frames: []).encoded()), "一帧都没有")
        var fourFrames = good
        fourFrames[1] = 4
        XCTAssertThrowsError(try AudioPacket(fourFrames + [0, 0]))
        XCTAssertThrowsError(try AudioPacket(good + [UInt8](repeating: 0, count: 2_000))) { XCTAssertEqual($0 as? WireError, .tooLarge) }
    }

    func testRandomBytesNeverCrash() {
        var random = SeededRandom(1)
        for _ in 0..<20_000 {
            var bytes = random.bytes(Int.random(in: 0...80, using: &random))
            if !bytes.isEmpty { bytes[0] = RealtimeKind.audio.rawValue }
            if let packet = try? AudioPacket(bytes) { XCTAssertEqual(packet.encoded(), bytes) }
        }
    }
}

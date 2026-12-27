import CoreMedia
import PeaceDeskCore
import Synchronization
import XCTest
@testable import PeaceDeskMedia

final class AudioStreamSenderTests: XCTestCase {
    func testEveryPacketCarriesTheNewestFrameAndTheTwoBefore() throws {
        let sent = SentAudio(), sender = try AudioStreamSender(bitRate: 128_000, noticesIdleCapture: false, send: sent.add)
        var random = AudioTestRandom(1), rest = AudioTestTone().frames(0..<100).flatMap { $0 }[...], time = 5_000_000.0
        while !rest.isEmpty {
            let samples = rest.prefix(2 * Int.random(in: 1...1_500, using: &random))
            sender.append(Array(samples), capturedAt: UInt64(time))
            time += Double(samples.count / 2) / 0.048
            // 系统偶尔给个空的，时刻也不一定对。
            if random.chance(0.2) { sender.append([], capturedAt: random.chance(0.5) ? 0 : UInt64(time) + 500_000) }
            rest = rest.dropFirst(samples.count)
        }
        let packets = try sent.packets()
        XCTAssertEqual(packets.map(\.sequence), Array(0..<100))
        for (index, packet) in packets.enumerated() {
            XCTAssertEqual(Double(packet.capturedAt), 5_000_000 + Double(index) * 10_000, accuracy: 3, "是这一帧第一个采样点的时刻")
            XCTAssertEqual(packet.frames.count, min(3, index + 1))
            for age in 1..<packet.frames.count { XCTAssertEqual(packet.frames[age], packets[index - age].frames[0]) }
        }
    }

    /// 采集给的声音可能交错、分声道、单声道，长短不一，发出去的都该一样。
    func testEveryCaptureLayoutGivesTheSameSound() throws {
        for tone in [AudioTestTone(), AudioTestTone(left: 440, right: 440)] {
            let sound = tone.frames(0..<12).flatMap { $0 }, expected = SentAudio()
            try AudioStreamSender(bitRate: 128_000, noticesIdleCapture: false, send: expected.add).append(sound, capturedAt: 0)
            XCTAssertEqual(expected.count, 12)
            let layouts: [CMSampleBuffer.Layout] = tone.left == tone.right ? [.interleaved, .separate, .mono] : [.interleaved, .separate]
            for layout in layouts {
                for length in [1, 333, 480, 1_024, 5_760] {
                    let sent = SentAudio(), sender = try AudioStreamSender(bitRate: 128_000, noticesIdleCapture: false, send: sent.add)
                    for start in stride(from: 0, to: 5_760, by: length) {
                        let part = Array(sound[(2 * start)..<min(sound.count, 2 * (start + length))])
                        XCTAssertTrue(sender.append(try .audio(part, layout: layout), capturedAt: UInt64(start) * 1_000 / 48))
                    }
                    XCTAssertEqual(try sent.packets().map(\.frames), try expected.packets().map(\.frames), "\(layout)，每次 \(length)")
                }
            }
        }
    }

    /// 采集配置写错时要让调用方知道，而不是放出变调的声音。
    func testUnsupportedFormatsAreRefused() throws {
        let sent = SentAudio(), sender = try AudioStreamSender(bitRate: 128_000, noticesIdleCapture: false, send: sent.add)
        let sound = AudioTestTone().frames(0..<10).flatMap { $0 }
        XCTAssertFalse(sender.append(try .audio(sound, layout: .interleaved, sampleRate: 44_100), capturedAt: 0))
        XCTAssertFalse(sender.append(try .audio(sound, layout: .interleaved, flags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked), capturedAt: 0))
        XCTAssertFalse(sender.append(try .audio(Array(sound.prefix(960)), layout: .interleaved, channels: 6), capturedAt: 0))
        XCTAssertEqual(sent.count, 0)
    }

    func testSilenceCostsAlmostNothingAndSoundComesBackAtOnce() throws {
        let sent = SentAudio(), sender = try AudioStreamSender(bitRate: 128_000, noticesIdleCapture: false, send: sent.add)
        for (index, frame) in AudioTestTone().frames(0..<700).enumerated() {
            sender.append((100..<600).contains(index) ? [Float](repeating: 0, count: 960) : frame, capturedAt: UInt64(index) * 10_000)
        }
        let packets = try sent.packets(), quiet = packets.filter { (200..<600).contains($0.sequence) }
        XCTAssertEqual(quiet.map(\.sequence), Array(stride(from: quiet[0].sequence, to: 600, by: 10)), "每 100 ms 一个")
        XCTAssertTrue(quiet.allSatisfy { $0.frames == [[]] && $0.encoded().count <= 20 })
        XCTAssertLessThan(packets.filter { (100..<200).contains($0.sequence) }.count, 30)
        // 刚安静下来时还要编几帧：编码器里压着最后几毫秒的声音。
        XCTAssertFalse(try XCTUnwrap(packets.first { $0.sequence == 101 }).frames[0].isEmpty)
        let resumed = packets.filter { $0.sequence >= 600 }
        XCTAssertEqual(resumed.map(\.sequence), Array(600..<700))
        XCTAssertFalse(resumed[0].frames[0].isEmpty)
    }

    /// 重建采集时中间没有声音数据。编号要跟着时间走，接收端才不会以为后面的全都迟到了。
    func testCaptureHoleKeepsNumbersInStepWithTime() throws {
        for hole in [400_000, 3_000_000, 86_400_000_000] as [UInt64] {
            let sent = SentAudio(), sender = try AudioStreamSender(bitRate: 128_000, noticesIdleCapture: false, send: sent.add), tone = AudioTestTone()
            for (index, frame) in tone.frames(0..<100).enumerated() { sender.append(frame, capturedAt: UInt64(index) * 10_000) }
            // 不是正好从一帧的边上断开的。
            sender.append(Array(tone.frames(100..<101)[0].prefix(500)), capturedAt: 1_000_000)
            for (index, frame) in tone.frames(0..<100).enumerated() { sender.append(frame, capturedAt: 1_000_000 + hole + UInt64(index) * 10_000) }
            let packets = try sent.packets()
            XCTAssertLessThan(packets.count, 220 + Int(min(hole, 1_000_000) / 100_000), "不能补发一大堆")
            for packet in packets { XCTAssertEqual(Double(packet.capturedAt), Double(packet.sequence) * 10_000, accuracy: 10_010) }
            XCTAssertEqual(packets.suffix(90).map(\.sequence), Array(try XCTUnwrap(packets.last).sequence - 89...packets[packets.count - 1].sequence))
        }
    }

    /// 声音在半当中断开，又从半当中开始：补的静音两头都要过渡，不管是当场补的，还是没有数据时自己先补好的。
    func testBothEdgesOfACaptureHoleAreSmooth() throws {
        let tone = AudioTestTone(), sound = tone.frames(0..<200).flatMap { $0 }
        for (hole, isFilledAhead) in [(43, false), (250, false), (210, true), (3_000, true)] as [(Int, Bool)] {
            let sent = SentAudio(), sender = try AudioStreamSender(bitRate: 128_000, noticesIdleCapture: false, send: sent.add), decoder = try OpusDecoder()
            sender.append(Array(sound[..<49_000]), capturedAt: 0, now: 0)
            let end = UInt64(24_500) * 1_000 / 48
            // 先补的总是停在 100 ms 以前，这样正好补到声音回来的那一刻。
            if isFilledAhead { sender.fillIdleTime(at: UInt64(hole) * 1_000 + 100_000) }
            sender.append(Array(sound[(49_000 + 96 * (hole % 1_000))...].prefix(48_000)), capturedAt: end + UInt64(hole) * 1_000, now: 9_000_000)
            var played: [Float] = [], next: UInt32 = 0
            for packet in try sent.packets() {
                if packet.sequence > next { played += [Float](repeating: 0, count: 960) }
                played += packet.frames[0].isEmpty ? [Float](repeating: 0, count: 960) : try decoder.decode(packet.frames[0], missing: 0)
                next = packet.sequence + 1
            }
            XCTAssertLessThan(played.largestStep, tone.steepest * 1.5, "空了 \(hole) ms")
            XCTAssertGreaterThan(played.suffix(9_600).loudness, 0.3)
        }
    }

    /// 完全没有声音时，系统可能干脆不再给数据。这时自己往下数，让对方知道流还在。
    func testKeepsTellingWhileCaptureDeliversNothing() throws {
        let sent = SentAudio(), sender = try AudioStreamSender(bitRate: 128_000, noticesIdleCapture: false, send: sent.add), tone = AudioTestTone()
        for (index, frame) in tone.frames(0..<50).enumerated() { sender.append(frame, capturedAt: 7_000_000 + UInt64(index) * 10_000, now: 500_000 + UInt64(index) * 10_000) }
        // 采集停在 500 ms，时钟继续走到 5 秒。
        for time in stride(from: 1_000_000 as UInt64, to: 5_500_000, by: 100_000) { sender.fillIdleTime(at: time) }
        let idle = try sent.packets().filter { $0.sequence >= 100 }
        XCTAssertGreaterThan(idle.count, 35)
        XCTAssertTrue(idle.allSatisfy { $0.frames == [[]] })
        for (index, frame) in tone.frames(0..<50).enumerated() { sender.append(frame, capturedAt: 12_000_000 + UInt64(index) * 10_000, now: 5_510_000) }
        for packet in try sent.packets() { XCTAssertEqual(Double(packet.capturedAt), 7_000_000 + Double(packet.sequence) * 10_000, accuracy: 10_010) }
        XCTAssertEqual(try XCTUnwrap(sent.packets().last).sequence, 549, "声音回来后编号仍对得上时间")
    }

    func testKeepAliveRunsByItselfAndEndsWithTheSender() async throws {
        let sent = SentAudio()
        var sender: AudioStreamSender? = try AudioStreamSender(send: sent.add)
        sender?.append(AudioTestTone().frames(0..<10).flatMap { $0 }, capturedAt: 0)
        try await waitForAudio { sent.count >= 25 }
        XCTAssertEqual(try sent.packets().last?.frames, [[]])
        sender = nil
        try await Task.sleep(for: .milliseconds(20))
        let count = sent.count
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(sent.count, count)
    }

    func testPacketsNeverExceedTheTunnelLimit() throws {
        var random = AudioTestRandom(2)
        for bitRate in [6_000, 64_000, 256_000, 510_000] {
            let sent = SentAudio(), sender = try AudioStreamSender(bitRate: bitRate, noticesIdleCapture: false, send: sent.add)
            for index in 0..<200 as Range<UInt64> { sender.append((0..<960).map { _ in .random(in: -1...1, using: &random) }, capturedAt: index * 10_000) }
            XCTAssertEqual(sent.count, 200)
            XCTAssertTrue(sent.all.allSatisfy { $0.count <= 1_164 })
            XCTAssertTrue(try sent.packets().allSatisfy { !$0.frames[0].isEmpty }, "宁可少带旧的，也要有最新一帧")
        }
        XCTAssertThrowsError(try AudioStreamSender(bitRate: 1, send: { _ in })) { XCTAssertEqual($0 as? AudioStreamError, .unsupportedBitRate(1)) }
    }

    /// 采集时刻跳来跳去、采样值不正常，也只影响那一小段。
    func testStrangeTimesAndSamplesDoNoHarm() throws {
        var random = AudioTestRandom(3)
        let sent = SentAudio(), sender = try AudioStreamSender(bitRate: 128_000, noticesIdleCapture: false, send: sent.add), tone = AudioTestTone()
        for _ in 0..<200 {
            let samples = (0..<2 * Int.random(in: 0...1_000, using: &random)).map { _ in [Float.nan, .infinity, 1e38, 0.5].randomElement(using: &random) ?? 0 }
            sender.append(samples, capturedAt: random.chance(0.5) ? .random(in: 0...(.max), using: &random) : .random(in: 0...1_000_000, using: &random))
        }
        let before = sent.count
        for (index, frame) in tone.frames(0..<100).enumerated() { sender.append(frame, capturedAt: 9_000_000 + UInt64(index) * 10_000) }
        XCTAssertGreaterThanOrEqual(sent.count - before, 99)
        let decoder = try OpusDecoder()
        let sound = try sent.packets().suffix(50).flatMap { try decoder.decode($0.frames[0], missing: 0) }
        for block in sound.audioBlocks.dropFirst(10) { XCTAssertEqual(block.loudness, 0.3536, accuracy: 0.03) }
    }
}

/// 替网络收下发出来的包。
final class SentAudio: Sendable {
    private let state = Mutex<[[UInt8]]>([])
    var add: @Sendable ([UInt8]) -> Void { { packet in self.state.withLock { $0.append(packet) } } }
    var all: [[UInt8]] { state.withLock { $0 } }
    var count: Int { state.withLock { $0.count } }
    func packets() throws -> [AudioPacket] { try all.map { try AudioPacket($0) } }
    /// 取走到目前为止的。
    func take() -> [[UInt8]] { state.withLock { packets in defer { packets = [] }; return packets } }
}

private extension CMSampleBuffer {
    enum Layout { case interleaved, separate, mono }

    /// 照着 ScreenCaptureKit 的样子包一段声音。`samples` 总是左右交错的。
    static func audio(_ samples: [Float], layout: Layout, sampleRate: Double = 48_000, flags: AudioFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                      channels: UInt32? = nil) throws -> CMSampleBuffer {
        let channels = channels ?? (layout == .mono ? 1 : 2), left = stride(from: 0, to: samples.count, by: 2).map { samples[$0] }
        let data: [Float] = switch layout {
        case .interleaved: samples
        case .separate: left + stride(from: 1, to: samples.count, by: 2).map { samples[$0] }
        case .mono: left
        }
        let bytesPerFrame = layout == .interleaved ? 4 * channels : 4
        var format = AudioStreamBasicDescription(
            mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM, mFormatFlags: flags | (layout == .separate ? kAudioFormatFlagIsNonInterleaved : 0),
            mBytesPerPacket: bytesPerFrame, mFramesPerPacket: 1, mBytesPerFrame: bytesPerFrame, mChannelsPerFrame: channels, mBitsPerChannel: 32, mReserved: 0)
        var description: CMAudioFormatDescription?, block: CMBlockBuffer?, sample: CMSampleBuffer?
        let size = data.count * 4, count = data.count * 4 / Int(bytesPerFrame) / (layout == .separate ? 2 : 1)
        try check(CMAudioFormatDescriptionCreate(allocator: nil, asbd: &format, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &description))
        try check(CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: size, blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: size, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block))
        try check(CMBlockBufferReplaceDataBytes(with: data, blockBuffer: try XCTUnwrap(block), offsetIntoDestination: 0, dataLength: size))
        try check(CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: try XCTUnwrap(block), formatDescription: try XCTUnwrap(description), sampleCount: count, presentationTimeStamp: .zero, packetDescriptions: nil, sampleBufferOut: &sample))
        return try XCTUnwrap(sample)
    }

    private static func check(_ status: OSStatus) throws { if status != noErr { throw AudioStreamError.codec(status) } }
}

/// 等条件成立，最多 5 秒。
func waitForAudio(line: UInt = #line, until condition: () -> Bool) async throws {
    for _ in 0..<500 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
    XCTAssertTrue(condition(), "等了 5 秒还没等到", line: line)
}

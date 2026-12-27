import AudioToolbox
import PeaceDeskCore
import Synchronization
import XCTest
@testable import PeaceDeskMedia

/// 播放线程和声音设备之间的配合。设备是假的，按真实的节奏来取声音，但不出声。
final class AudioOutputTests: XCTestCase {
    /// 省电时声卡一次要 4096 个采样点，提前解好的那些很快就不够，要自己学会多备。
    func testSpeakerGetsContinuousSoundUntilStopped() async throws {
        for blockSize in [512, 4_096] {
            let speakers = try FakeSpeakers(blockSize: blockSize), player = try AudioStreamPlayer(openSpeaker: speakers.open)
            speakers.play(to: player)
            try player.start()
            // 开头几次可能不够，测试机很忙时中间也可能断一下，但总会有连着 0.3 秒不断的时候。
            try await waitForAudio { speakers.isSteady(milliseconds: 300) }
            XCTAssertEqual(speakers.openCount, 1)
            XCTAssertTrue((20...250).contains(player.stats.bufferedMilliseconds), "\(player.stats)")
            let stoppedAt = Mutex(0)
            speakers.afterNextBlock {
                player.stop()
                stoppedAt.withLock { $0 = speakers.heard.count }
            }
            try await waitForAudio { speakers.openCount == 0 }
            let heard = speakers.heard, rest = heard.dropFirst(stoppedAt.withLock { $0 } + 960)
            XCTAssertLessThan(heard.largestStep, AudioTestTone().steepest * 1.5, "开始、播放、停止都没有爆音")
            XCTAssertEqual(rest.map(abs).max() ?? 1, 0, "10 ms 内收声，然后才关设备")
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertEqual(speakers.heard.count, heard.count)
        }
    }

    func testCanBeStartedAgainAndStartsOnlyOnce() async throws {
        let speakers = try FakeSpeakers(), player = try AudioStreamPlayer(openSpeaker: speakers.open)
        speakers.play(to: player)
        player.stop()
        player.volume = 0.5
        for round in 1...2 {
            try player.start()
            try player.start()
            speakers.forget()
            try await waitForAudio { speakers.loudMilliseconds > 50 }
            XCTAssertEqual(speakers.openCount, 1)
            XCTAssertEqual(speakers.openedSoFar, round)
            XCTAssertLessThan(speakers.heard.map(abs).max() ?? 1, 0.3, "之前调好的音量要一直有效")
            player.stop()
            player.stop()
            try await waitForAudio { speakers.openCount == 0 }
        }
    }

    /// 界面关掉时可能没人调用 stop，设备和线程也不能留着。
    func testReleasingThePlayerClosesTheSpeaker() async throws {
        let speakers = try FakeSpeakers()
        var player: AudioStreamPlayer? = try AudioStreamPlayer(openSpeaker: speakers.open)
        try player?.start()
        XCTAssertEqual(speakers.openCount, 1)
        weak let released = player
        player = nil
        try await waitForAudio { speakers.openCount == 0 && released == nil }
    }

    /// 音频服务重启、设备消失后，系统可能再也不来取声音，也不报错。
    func testSilentlyDeadSpeakerIsReopened() async throws {
        let speakers = try FakeSpeakers(blocksBeforeDying: 5, failures: 2), player = try AudioStreamPlayer(reopensSpeakerAfter: 100_000, openSpeaker: speakers.open)
        speakers.play(to: player)
        try player.start()
        try await waitForAudio { speakers.openedSoFar >= 2 && speakers.loudMilliseconds > 100 }
        XCTAssertEqual(speakers.failedSoFar, 2, "打不开就过一会儿再试")
        XCTAssertEqual(speakers.mostOpenAtOnce, 1, "先关掉旧的再开新的")
        player.stop()
        try await waitForAudio { speakers.openCount == 0 }
    }

    func testFailingToOpenTheSpeakerIsReportedAndCanBeRetried() async throws {
        let speakers = try FakeSpeakers(failures: 1), player = try AudioStreamPlayer(openSpeaker: speakers.open)
        XCTAssertThrowsError(try player.start()) { XCTAssertEqual($0 as? AudioStreamError, .speaker(-1)) }
        try player.start()
        XCTAssertEqual(speakers.openCount, 1)
        player.stop()
        try await waitForAudio { speakers.openCount == 0 }
    }

    /// 走真的系统回调。通用输出单元只在内存里算，不碰任何声音设备。
    func testSystemCallbackDeliversInterleavedStereo() throws {
        let asked = Mutex<[Int]>([]), sound = AudioTestTone().frames(0..<2)[0] + [0.25, -0.75]
        var speaker: DefaultSpeaker? = try DefaultSpeaker(kind: kAudioUnitSubType_GenericOutput) { samples in
            asked.withLock { $0.append(samples.count) }
            for i in samples.indices { samples[i] = sound[i % sound.count] }
        }
        let unit = try XCTUnwrap(speaker?.unit)
        var format = AudioStreamBasicDescription.interleavedStereo
        XCTAssertEqual(AudioUnitUninitialize(unit), noErr)
        XCTAssertEqual(AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0, &format, UInt32(MemoryLayout.size(ofValue: format))), noErr)
        XCTAssertEqual(AudioUnitInitialize(unit), noErr)
        var output = [Float](repeating: 99, count: 962), flags = AudioUnitRenderActionFlags(), time = AudioTimeStamp()
        time.mFlags = .sampleTimeValid
        let status = output.withUnsafeMutableBytes { bytes in
            var buffers = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress))
            return AudioUnitRender(unit, &flags, &time, 0, 481, &buffers)
        }
        XCTAssertEqual(status, noErr)
        XCTAssertEqual(asked.withLock { $0 }, [962])
        XCTAssertEqual(output, sound)
        speaker = nil
    }
}

/// 假的声音设备：造出来就按真实的节奏来取，释放就停。取之前先把到时间的包交给播放器，网络和声卡就在同一个钟上。
///
/// 用空转来等时间，因为后台进程的定时器会被系统拖后几十毫秒，声音就没法听了。
private final class FakeSpeakers: Sendable {
    private struct State {
        var heard: [Float] = []
        var openCount = 0, mostOpenAtOnce = 0, openedSoFar = 0, failedSoFar = 0, failuresLeft: Int
        var player: @Sendable () -> AudioStreamPlayer? = { nil }
        var action: (@Sendable () -> Void)?
        var recent: [[UInt8]] = []
        var sequence: UInt32 = 0
        var nextPacketAt = 0.0
    }

    private let state: Mutex<State>
    private let encoder: Mutex<OpusEncoder>
    /// 每次取多少个采样点。
    private let blockSize: Int
    /// 头一个设备取这么多次之后就没了动静，0 表示一直正常。
    private let blocksBeforeDying: Int

    init(blockSize: Int = 512, blocksBeforeDying: Int = 0, failures: Int = 0) throws {
        self.blockSize = blockSize
        self.blocksBeforeDying = blocksBeforeDying
        state = Mutex(State(failuresLeft: failures))
        encoder = Mutex(try OpusEncoder(bitRate: 128_000))
    }

    var heard: [Float] { state.withLock { $0.heard } }
    var openCount: Int { state.withLock { $0.openCount } }
    var mostOpenAtOnce: Int { state.withLock { $0.mostOpenAtOnce } }
    var openedSoFar: Int { state.withLock { $0.openedSoFar } }
    var failedSoFar: Int { state.withLock { $0.failedSoFar } }
    /// 听到了多少毫秒的声音。
    var loudMilliseconds: Int { heard.audioBlocks.count { $0.loudness > 0.1 } * 10 }
    /// 最近这段时间一直响着，中间没断过。
    func isSteady(milliseconds: Int) -> Bool {
        let recent = Array(heard.suffix(96 * milliseconds))
        return recent.count == 96 * milliseconds && recent.audioBlocks.allSatisfy { $0.loudness > 0.25 }
    }
    func forget() { state.withLock { $0.heard = [] } }

    /// 不断给这个播放器送正弦波。
    func play(to player: AudioStreamPlayer) { state.withLock { $0.player = { [weak player] in player } } }

    /// 刚取完一次声音就做这件事，离下一次最远。
    func afterNextBlock(_ action: @escaping @Sendable () -> Void) { state.withLock { $0.action = action } }

    var open: AudioStreamPlayer.OpenSpeaker {
        { play in
            let index = try self.state.withLock { state in
                state.mostOpenAtOnce = max(state.mostOpenAtOnce, state.openCount + 1)
                // 要测的是「开着开着坏了，重开时又打不开」，所以会坏的那种头一次先让它成功。
                if state.failuresLeft > 0, state.openedSoFar > 0 || self.blocksBeforeDying == 0 {
                    state.failuresLeft -= 1
                    state.failedSoFar += 1
                    throw AudioStreamError.speaker(-1)
                }
                state.openedSoFar += 1
                state.openCount += 1
                return state.openedSoFar
            }
            let limit = index == 1 && self.blocksBeforeDying > 0 ? self.blocksBeforeDying : .max
            return Device { isClosed in
                var next = Self.now(), blocks = 0
                while !isClosed(), blocks < limit {
                    self.deliverPackets(until: next)
                    var samples = [Float](repeating: 99, count: 2 * self.blockSize)
                    samples.withUnsafeMutableBufferPointer { play($0) }
                    self.state.withLock { $0.heard += samples }
                    self.state.withLock { $0.action.take() }?()
                    blocks += 1
                    next += Double(self.blockSize) / 0.048
                    while Self.now() < next, !isClosed() { sched_yield() }
                }
            } onClose: { self.state.withLock { $0.openCount -= 1 } }
        }
    }

    private func deliverPackets(until now: Double) {
        state.withLock { state in
            guard let player = state.player() else { return }
            if state.nextPacketAt < now - 100_000 { state.nextPacketAt = now }
            while state.nextPacketAt <= now {
                let frame = encoder.withLock { try? $0.encode(Self.tone[Int(state.sequence % 5)]) } ?? []
                state.recent = [frame] + state.recent.prefix(2)
                player.receive(AudioPacket(sequence: state.sequence, capturedAt: UInt64(state.nextPacketAt), frames: state.recent).encoded(), at: UInt64(now))
                state.sequence += 1
                state.nextPacketAt += 10_000
            }
        }
    }

    /// 正好是整数个周期，可以首尾相接。
    private static let tone = AudioTestTone().frames(0..<5)
    private static func now() -> Double { Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1_000 }

    private final class Device {
        private final class Shared: Sendable { let isClosed = Atomic(false), ended = DispatchSemaphore(value: 0) }
        private let shared = Shared(), onClose: () -> Void

        init(run: @escaping @Sendable (_ isClosed: () -> Bool) -> Void, onClose: @escaping () -> Void) {
            self.onClose = onClose
            let thread = Thread { [shared] in
                run { shared.isClosed.load(ordering: .relaxed) }
                shared.ended.signal()
            }
            thread.qualityOfService = .userInteractive
            thread.start()
        }

        deinit {
            shared.isClosed.store(true, ordering: .relaxed)
            // 和真的设备一样，关好之后不会再来取。
            shared.ended.wait()
            onClose()
        }
    }
}

import ScreenCaptureKit
import Synchronization
import XCTest
@testable import PeaceDeskHostKit

/// 一台假的 Mac，只有声音。时间由测试往前拨。
private final class FakeSpeaker: Sendable {
    struct Stream: Sendable {
        var isClosed = false
        var openedAt: UInt64
        var closedAt: UInt64?
        let queue: DispatchQueue
        let onSample: @Sendable (CMSampleBuffer) -> Void
        let onFailure: @Sendable (CaptureFailure) -> Void
    }

    struct State {
        var now: UInt64 = 1_000_000_000
        var streams: [Stream] = []
        /// 有没有在放声音，也就是流给不给数据。
        var isPlaying = true
        /// 坏掉的流不报错，也不给数据。
        var broken: Set<Int> = []
        var heard: [(stamp: UInt64, at: UInt64)] = []
        var failures = 0
        var failOnOpen: CaptureFailure?
    }

    let state = Mutex(State())
    var streams: [Stream] { state.withLock { $0.streams } }
    var failures: Int { state.withLock { $0.failures } }
    var heard: Int { state.withLock { $0.heard.count } }

    func sound() -> SystemSoundCapture {
        SystemSoundCapture(system: SystemSoundCapture.System(now: { self.state.withLock { $0.now } }, open: { queue, onSample, onFailure in
            let (index, failure) = self.state.withLock {
                $0.streams.append(Stream(openedAt: $0.now, queue: queue, onSample: onSample, onFailure: onFailure))
                return ($0.streams.count - 1, $0.failOnOpen)
            }
            if let failure { queue.async { onFailure(failure) } }
            return { self.state.withLock { ($0.streams[index].isClosed, $0.streams[index].closedAt) = (true, $0.now) } }
        }))
    }

    func start(_ sound: SystemSoundCapture) {
        sound.start(onSamples: { _, stamp in self.state.withLock { $0.heard.append((stamp, $0.now)) } }, onFailure: { self.state.withLock { $0.failures += 1 } })
    }

    func emit(from index: Int, stamp: UInt64? = nil) {
        let (stream, now) = state.withLock { ($0.streams[index], $0.now) }
        nonisolated(unsafe) let sample = Self.sample(at: stamp ?? now)
        stream.queue.async { stream.onSample(sample) }
    }

    /// 每 100 ms 走一步，正常的流每步给一次数据。
    func run(_ sound: SystemSoundCapture, for seconds: Double) {
        for _ in 0..<Int((seconds * 10).rounded(.up)) {
            let now = state.withLock {
                $0.now += 100_000
                return $0.now
            }
            let playing = state.withLock { state in state.isPlaying ? state.streams.indices.filter { !state.streams[$0].isClosed && !state.broken.contains($0) } : [] }
            playing.forEach { emit(from: $0) }
            sound.queue.sync { if let alarm = sound.alarm, let at = alarm.at, now >= at { alarm.fire() } }
        }
        sound.queue.sync {}
    }

    static func sample(at microseconds: UInt64?) -> CMSampleBuffer { sample(microseconds.map { CMTime(value: CMTimeValue($0), timescale: 1_000_000) } ?? .invalid) }

    /// 480 个采样点，10 ms。
    static func sample(_ stamp: CMTime) -> CMSampleBuffer {
        var format: CMAudioFormatDescription?, sample: CMSampleBuffer?, block: CMBlockBuffer?
        var description = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                                                      mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
        CMAudioFormatDescriptionCreate(allocator: nil, asbd: &description, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &format)
        CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: 3_840, blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: 3_840,
                                           flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48_000), presentationTimeStamp: stamp, decodeTimeStamp: .invalid)
        var size = 8
        CMSampleBufferCreateReady(allocator: nil, dataBuffer: block!, formatDescription: format!, sampleCount: 480, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                  sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample)
        return sample!
    }
}

final class CaptureSoundTests: XCTestCase {
    private let speaker = FakeSpeaker()
    private lazy var sound = speaker.sound()

    // MARK: 时间戳

    func testStampsSoundsWithTheTimeOfTheirFirstSample() {
        speaker.start(sound)
        speaker.run(sound, for: 0.1)
        let now = speaker.state.withLock { $0.now }
        speaker.emit(from: 0, stamp: now - 21_000)
        sound.queue.sync {}
        XCTAssertEqual(speaker.state.withLock { $0.heard.last?.stamp }, now - 21_000, "回调晚到多少都不影响")
    }

    func testFallsBackToArrivalWhenTheStampIsNonsense() {
        let now: UInt64 = 5_000_000_000
        for stamp in [nil, 0, 1, now - 2_000_000, now + 2_000_000] as [UInt64?] {
            XCTAssertEqual(SystemSoundCapture.captureTime(of: FakeSpeaker.sample(at: stamp), arrivedAt: now), now - 10_000, "\(stamp ?? 0)")
        }
        for stamp in [CMTime.positiveInfinity, .negativeInfinity, .indefinite, CMTime(value: .max, timescale: 1), CMTime(value: .min, timescale: 1_000_000)] {
            XCTAssertEqual(SystemSoundCapture.captureTime(of: FakeSpeaker.sample(stamp), arrivedAt: now), now - 10_000)
        }
        XCTAssertEqual(SystemSoundCapture.captureTime(of: FakeSpeaker.sample(.invalid), arrivedAt: 3), 0, "刚开机")
        XCTAssertEqual(SystemSoundCapture.captureTime(of: FakeSpeaker.sample(at: now + 5_000), arrivedAt: now), now + 5_000)
    }

    // MARK: 断了以后

    func testHealthySoundIsLeftAlone() {
        speaker.start(sound)
        speaker.run(sound, for: 60)
        XCTAssertEqual(speaker.streams.count, 1)
        // 流是在它自己的队列上打开的，赶不赶得上第一步都有可能。
        XCTAssertTrue((599...600).contains(speaker.heard), "\(speaker.heard)")
        XCTAssertEqual(speaker.failures, 0)
    }

    /// 音频服务重启后，流不报错，只是再也没有数据。
    func testRebuildsAfterThreeSecondsWithoutData() {
        speaker.start(sound)
        speaker.run(sound, for: 20)
        speaker.state.withLock { _ = $0.broken.insert(0) }
        speaker.run(sound, for: 3.5)
        XCTAssertEqual(speaker.streams.count, 2)
        XCTAssertTrue(speaker.streams[0].isClosed)
        let before = speaker.heard
        speaker.run(sound, for: 1)
        XCTAssertGreaterThan(speaker.heard, before)
        XCTAssertEqual(speaker.failures, 0)
    }

    /// 没有声音时系统给不给数据，各家说法相反。不能当成坏了，也不能让刚响起来的声音等着重建。
    func testSilentMacIsNotAFailure() {
        speaker.state.withLock { $0.isPlaying = false }
        speaker.start(sound)
        speaker.run(sound, for: 600)
        XCTAssertEqual(speaker.failures, 0)
        let streams = speaker.streams
        XCTAssertLessThan(streams.count, 60, "越等越久")
        for (old, new) in zip(streams, streams.dropFirst()) { XCTAssertEqual(old.closedAt, new.openedAt, "一直有一条流开着") }
        speaker.state.withLock { $0.isPlaying = true }
        speaker.run(sound, for: 0.2)
        XCTAssertGreaterThan(speaker.heard, 0)
        XCTAssertEqual(speaker.streams.count, streams.count)
    }

    func testRetriesErrorsWithGrowingDelaysThenReportsFailure() {
        speaker.state.withLock { $0.failOnOpen = .other }
        speaker.start(sound)
        speaker.run(sound, for: 40)
        let opened = speaker.streams.map(\.openedAt)
        XCTAssertEqual(opened.count, 7)
        for ((old, new), delay) in zip(zip(opened, opened.dropFirst()), [250_000, 1_000_000, 2_000_000, 4_000_000, 8_000_000, 15_000_000] as [UInt64]) {
            XCTAssertTrue((delay...delay + 200_000).contains(new - old), "\(new - old) 不是 \(delay)，每步 100 ms")
        }
        XCTAssertEqual(speaker.failures, 2, "第六次和第七次")
        // 之后好了也能自己接上。
        speaker.state.withLock { $0.failOnOpen = nil }
        speaker.run(sound, for: 10)
        XCTAssertGreaterThan(speaker.heard, 0)
        XCTAssertEqual(speaker.failures, 2)

        // 只响了一会儿又断了：那边听到声音就当好了，不再说一次，就会一直显示正常。
        speaker.streams[7].queue.async { [stream = speaker.streams[7]] in stream.onFailure(.other) }
        speaker.run(sound, for: 0.1)
        XCTAssertEqual(speaker.failures, 3)
    }

    func testPlayingForAWhileForgetsEarlierFailures() {
        speaker.state.withLock { $0.failOnOpen = .other }
        speaker.start(sound)
        speaker.run(sound, for: 5)
        speaker.state.withLock { $0.failOnOpen = nil }
        speaker.run(sound, for: 15)
        XCTAssertEqual(speaker.streams.count, 5)
        speaker.streams.last.map { stream in stream.queue.async { stream.onFailure(.other) } }
        speaker.run(sound, for: 0.5)
        XCTAssertEqual(speaker.streams.count, 6, "从头等起，不是接着等 8 秒")
        XCTAssertEqual(speaker.failures, 0)
    }

    func testStartingAgainForgetsEarlierFailures() {
        speaker.state.withLock { $0.failOnOpen = .other }
        speaker.start(sound)
        speaker.run(sound, for: 8)
        XCTAssertEqual(speaker.streams.count, 5)
        speaker.start(sound)
        speaker.run(sound, for: 1)
        XCTAssertEqual(speaker.streams.count, 7, "马上开始，0.25 秒后再试一次")
        XCTAssertEqual(speaker.failures, 0)
    }

    func testMissingDisplayIsNotASoundFailure() {
        speaker.state.withLock { $0.failOnOpen = .noDisplay }
        speaker.start(sound)
        speaker.run(sound, for: 300)
        XCTAssertEqual(speaker.failures, 0, "声音要挂在一块屏上采，屏的事由画面那边报")
        XCTAssertGreaterThan(speaker.streams.count, 10)

        // 之后真的坏了，也要从头数满六次。这时每 15 秒试一次。
        speaker.state.withLock { $0.failOnOpen = .other }
        speaker.run(sound, for: 75)
        XCTAssertEqual(speaker.failures, 0)
        speaker.run(sound, for: 30)
        XCTAssertGreaterThan(speaker.failures, 0)
    }

    func testBeingRefusedIsFinalUntilStartedAgain() {
        speaker.start(sound)
        speaker.run(sound, for: 1)
        speaker.state.withLock { $0.failOnOpen = .denied }
        speaker.streams[0].queue.async { [stream = speaker.streams[0]] in stream.onFailure(.denied) }
        speaker.run(sound, for: 300)
        XCTAssertEqual(speaker.failures, 1)
        XCTAssertEqual(speaker.streams.count, 1)
        speaker.state.withLock { $0.failOnOpen = nil }
        speaker.start(sound)
        speaker.run(sound, for: 1)
        XCTAssertEqual(speaker.streams.count, 2)
    }

    // MARK: 停止和旧流

    func testStopClosesTheStreamAndStaysQuiet() {
        speaker.start(sound)
        speaker.run(sound, for: 1)
        sound.stop()
        sound.queue.sync {}
        XCTAssertTrue(speaker.streams[0].isClosed)
        let heard = speaker.heard
        // 真的流停得很慢，停下之前还会来数据。
        speaker.emit(from: 0)
        speaker.streams[0].queue.async { [stream = speaker.streams[0]] in stream.onFailure(.other) }
        speaker.run(sound, for: 60)
        XCTAssertEqual(speaker.heard, heard)
        XCTAssertEqual(speaker.streams.count, 1)
        XCTAssertEqual(speaker.failures, 0)
    }

    func testOldStreamCannotMixIntoTheNewOne() {
        speaker.start(sound)
        speaker.run(sound, for: 1)
        speaker.start(sound)
        speaker.state.withLock { _ = $0.broken.insert(1) }
        speaker.run(sound, for: 0.1)
        XCTAssertEqual(speaker.streams.count, 2)
        let heard = speaker.heard
        speaker.emit(from: 0)
        speaker.streams[0].queue.async { [stream = speaker.streams[0]] in stream.onFailure(.denied) }
        sound.queue.sync {}
        XCTAssertEqual(speaker.heard, heard)
        XCTAssertEqual(speaker.failures, 0)
    }

    func testReleasingItClosesTheStream() {
        var sound: SystemSoundCapture? = speaker.sound()
        speaker.start(sound!)
        speaker.run(sound!, for: 0.1)
        weak let released = sound
        sound = nil
        let deadline = Date.now + 5
        while released != nil, Date.now < deadline { usleep(1_000) }
        XCTAssertNil(released)
        XCTAssertTrue(speaker.streams[0].isClosed)
    }

    // MARK: 参数

    func testCapturesOnlySound() {
        let configuration = SCStreamConfiguration.sound()
        XCTAssertTrue(configuration.capturesAudio)
        XCTAssertTrue(configuration.excludesCurrentProcessAudio, "不然被控端自己出的声音会绕一圈回来")
        XCTAssertEqual([configuration.sampleRate, configuration.channelCount], [48_000, 2])
        XCTAssertLessThanOrEqual(configuration.width * configuration.height, 4)
        XCTAssertGreaterThanOrEqual(configuration.minimumFrameInterval.seconds, 1)
        XCTAssertFalse(configuration.showsCursor)
    }
}

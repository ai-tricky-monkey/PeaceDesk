import PeaceDeskCore
import Foundation
import Synchronization

/// 主控端的声音：收包，抗住丢包和抖动，解码，交给默认输出设备。
///
/// 声卡回调里不能等锁也不能解码，所以由专门的线程提前解好放进环形缓冲，回调只管取。
public final class AudioStreamPlayer: Sendable {
    public struct Stats: Equatable, Sendable {
        /// 声音到达后大约隔多久放出来，没在放时是 0。
        public var bufferedMilliseconds = 0.0
        /// 没等到、用重复的声音顶上的帧数，每帧 10 ms。
        public var concealedFrames = 0
        /// 积压太多而跳过的帧数，停掉期间攒下的也算。
        public var skippedFrames = 0
        /// 顶不住、真的安静下来的次数。
        public var interruptions = 0
        /// 本机太忙、没赶上声卡的次数，和网络无关。
        public var starvations = 0
        /// 格式不对的包，加上解不出来的声音。
        public var damagedPackets = 0
    }

    typealias OpenSpeaker = @Sendable (_ play: @escaping DefaultSpeaker.Play) throws -> AnyObject

    private struct Controls {
        var volume: Float = 1
        var isMuted = false
        var playback: SpeakerPlayback?
        var pastStarvations = 0
        var loudness: Float { isMuted ? 0 : volume }
    }

    private let buffer = Mutex(AudioJitterBuffer())
    private let decoding: Mutex<DecodingChain>
    private let controls = Mutex(Controls())
    private let damagedPackets = Atomic(0)
    /// 只给 `render` 用。接到声音设备时每次都用新的，停掉之前剩的声音就不会又冒出来。
    private let ring = AudioPlaybackRing()
    private let openSpeaker: OpenSpeaker
    private let reopensSpeakerAfter: UInt64

    public convenience init() throws { try self.init { try DefaultSpeaker.open(play: $0) } }

    /// - Parameter reopensSpeakerAfter: 设备这么久没来取声音就重开，微秒。
    init(reopensSpeakerAfter: UInt64 = 5_000_000, openSpeaker: @escaping OpenSpeaker) throws {
        decoding = Mutex(DecodingChain(decoder: try OpusDecoder()))
        self.openSpeaker = openSpeaker
        self.reopensSpeakerAfter = reopensSpeakerAfter
    }

    deinit { stop() }

    /// 收到就交进来，格式不对的只计数。`now` 是收到的时刻，微秒；接到声音设备时必须取自 `CLOCK_UPTIME_RAW`（和 `LinkClock` 一样）。
    public func receive(_ packet: [UInt8], at now: UInt64) {
        guard let packet = try? AudioPacket(packet) else {
            damagedPackets.wrappingAdd(1, ordering: .relaxed)
            return
        }
        buffer.withLock { $0.receive(packet, at: now) }
    }

    /// 接到默认输出设备，开始出声。打不开就抛错，之后可以再试。会等设备打开，蓝牙耳机可能要几百毫秒。
    public func start() throws {
        let playback = SpeakerPlayback()
        let isFirst = controls.withLock { controls in
            guard controls.playback == nil else { return false }
            playback.ring.volume = controls.loudness
            controls.playback = playback
            return true
        }
        guard isFirst else { return }
        do {
            try playback.start(openSpeaker, reopensAfter: reopensSpeakerAfter) { [weak self] frames, now in
                self?.decode(ahead: frames, into: playback.ring, at: now)
            }
        } catch {
            controls.withLock { if $0.playback === playback { $0.playback = nil } }
            throw error
        }
    }

    /// 停止出声并放开声音设备。可以再 `start`，那时从当下的声音放起。
    public func stop() {
        controls.withLock { controls in
            guard let playback = controls.playback else { return }
            playback.stop()
            controls.pastStarvations += playback.ring.starvations
            controls.playback = nil
        }
    }

    /// 自己取接下来的声音，48 kHz 立体声、左右交错。`start` 之后声音归设备取，不要再调用。
    public func render(into output: UnsafeMutableBufferPointer<Float>, at now: UInt64) {
        var rest = output[...]
        while !rest.isEmpty {
            let part = UnsafeMutableBufferPointer(rebasing: rest.prefix(8_192))
            decode(ahead: part.count / 2, into: ring, at: now)
            ring.read(into: part)
            rest = rest.dropFirst(part.count)
        }
    }

    /// 0 到 1，不影响系统音量。
    public var volume: Float {
        get { controls.withLock { $0.volume } }
        set { changeLoudness { $0.volume = max(0, min(1, newValue)) } }
    }

    public var isMuted: Bool {
        get { controls.withLock { $0.isMuted } }
        set { changeLoudness { $0.isMuted = newValue } }
    }

    private func changeLoudness(_ change: (inout Controls) -> Void) {
        controls.withLock { controls in
            change(&controls)
            ring.volume = controls.loudness
            controls.playback?.ring.volume = controls.loudness
        }
    }

    public var stats: Stats {
        let (ring, pastStarvations) = controls.withLock { ($0.playback?.ring ?? ring, $0.pastStarvations) }
        return buffer.withLock { buffer in
            Stats(bufferedMilliseconds: buffer.buffered > 0 ? Double(buffer.buffered) / 1_000 + Double(ring.filled) / 48 : 0,
                  concealedFrames: buffer.counters.concealed, skippedFrames: buffer.counters.skipped, interruptions: buffer.counters.interruptions,
                  starvations: pastStarvations + ring.starvations, damagedPackets: damagedPackets.load(ordering: .relaxed))
        }
    }

    /// 解码，直到 `ring` 里至少有 `frames` 个采样点。
    private func decode(ahead frames: Int, into ring: AudioPlaybackRing, at now: UInt64) {
        decoding.withLock { chain in
            while ring.filled < frames {
                let (step, speed) = buffer.withLock { ($0.next(at: now), $0.speed) }
                ring.write(chain.sound(for: step, speed: speed) { damagedPackets.wrappingAdd(1, ordering: .relaxed) })
            }
        }
    }
}

/// 从一帧编好的数据到可以直接放的波形。
private struct DecodingChain {
    private let decoder: OpusDecoder
    private let silence = [Float](repeating: 0, count: 2 * AudioPacket.samplesPerFrame)
    private var splicer = AudioSplicer()
    private var speedChanger = AudioSpeedChanger()

    init(decoder: OpusDecoder) { self.decoder = decoder }

    /// 解不出来的也补上，和丢了一样。
    mutating func sound(for step: AudioJitterBuffer.Step, speed: Double, onDamage: () -> Void) -> [Float] {
        var next: [Float]?
        do { next = try frame(for: step) } catch { onDamage() }
        return speedChanger.play(next ?? splicer.conceal(), speed: speed)
    }

    private mutating func frame(for step: AudioJitterBuffer.Step) throws -> [Float]? {
        switch step {
        case .play([], _): return splicer.append(silence, follows: false)
        case .play(let bytes, let missing): return splicer.append(try decoder.decode(bytes, missing: missing), follows: missing == 0)
        case .conceal: return nil
        case .skip(let frames):
            let decoded = try frames.map { try decoder.decode($0, missing: 0) }
            guard let first = decoded.first, let last = decoded.last else { return nil }
            return splicer.append(AudioSplicer.blend(from: first, to: last), follows: true)
        }
    }
}

/// 一次播放：一个声音设备，加上给它提前解码的线程。停掉就不再用，重新开始要造新的。
///
/// 设备的打开、重开、关闭都在这个线程上做，所以 `stop()` 不用等，音频服务卡住时也不会卡住界面。
private final class SpeakerPlayback: Sendable {
    let ring = AudioPlaybackRing()
    private let wake = DispatchSemaphore(value: 0)
    private let isStopped = Atomic(false)

    /// 等设备打开后返回，打不开就抛错。`decode` 在播放线程上调用。
    func start(_ openSpeaker: @escaping AudioStreamPlayer.OpenSpeaker, reopensAfter limit: UInt64, decode: @escaping @Sendable (_ ahead: Int, _ now: UInt64) -> Void) throws {
        let opened = DispatchSemaphore(value: 0), failure = Mutex<(any Error)?>(nil)
        let thread = Thread { [self] in
            run(openSpeaker, reopensAfter: limit, decode: decode) { error in
                failure.withLock { $0 = error }
                opened.signal()
            }
        }
        thread.name = "peacedesk.audio.play"
        thread.qualityOfService = .userInteractive
        thread.start()
        opened.wait()
        if let error = failure.withLock({ $0 }) { throw error }
    }

    func stop() {
        ring.volume = 0
        isStopped.store(true, ordering: .relaxed)
        wake.signal()
    }

    private func run(_ openSpeaker: AudioStreamPlayer.OpenSpeaker, reopensAfter limit: UInt64, decode: (Int, UInt64) -> Void, onOpened: ((any Error)?) -> Void) {
        // 只在这个变量里留着它：一放手设备就关，重开之前必须真的关掉旧的。
        var speaker: AnyObject?
        let play: DefaultSpeaker.Play = { [ring, wake] samples in
            ring.read(into: samples)
            wake.signal()
        }
        do { speaker = try openSpeaker(play) } catch { return onOpened(error) }
        onOpened(nil)

        var cushion = AudioPlaybackCushion(), lastAskedAt = Self.now()
        decode(cushion.size, lastAskedAt)
        // 设备一打开就会来取，那时还什么都没解好，不能算没给够。
        _ = ring.takeLowestLevel()
        while !isStopped.load(ordering: .relaxed) {
            decode(cushion.size, Self.now())
            _ = wake.wait(timeout: .now() + .milliseconds(200))
            let now = Self.now()
            if let lowest = ring.takeLowestLevel() {
                cushion.adjust(lowest: lowest, at: now)
                lastAskedAt = now
            } else if now - lastAskedAt > limit {
                // 音频服务重启、设备消失后，系统可能再也不来取，也不报错。
                speaker = nil
                speaker = try? openSpeaker(play)
                lastAskedAt = Self.now()
            }
        }
        // 等音量降到 0 再关设备，免得「啪」地一声。省电时声卡 85 ms 才来取一次，取走的还要再过这么久才放完。
        withExtendedLifetime(speaker) { if $0 != nil { Thread.sleep(forTimeInterval: 0.2) } }
    }

    private static func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1_000 }
}

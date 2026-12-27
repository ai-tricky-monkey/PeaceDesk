import Accelerate
import CoreMedia
import PeaceDeskCore
import Synchronization

/// 被控端的声音：切成 10 ms 一帧，编码，每帧随三个包发出去。连续静音时不编码，每 100 ms 发一个极小的包。
public final class AudioStreamSender: Sendable {
    private let framer: Mutex<AudioFramer>
    private let send: @Sendable ([UInt8]) -> Void

    /// - Parameters:
    ///   - bitRate: 6_000 到 510_000。每帧发三遍，所以线路上大约是它的三倍，再加每秒一百个包头。
    ///   - send: 每编好一个包调用一次，来自 `append` 的线程或后台线程，不能在里面等待。
    public convenience init(bitRate: Int = 128_000, send: @escaping @Sendable ([UInt8]) -> Void) throws {
        try self.init(bitRate: bitRate, noticesIdleCapture: true, send: send)
    }

    init(bitRate: Int, noticesIdleCapture: Bool, send: @escaping @Sendable ([UInt8]) -> Void) throws {
        framer = Mutex(AudioFramer(encoder: try OpusEncoder(bitRate: bitRate)))
        self.send = send
        guard noticesIdleCapture else { return }
        Task.detached(priority: .utility) { [weak self] in
            while true {
                try? await Task.sleep(for: .milliseconds(100))
                // 不持有 self，发送器释放后自己结束。
                guard let self else { return }
                self.fillIdleTime(at: Self.now())
            }
        }
    }

    /// 收 ScreenCaptureKit 给的声音。`capturedAt` 是第一个采样点的时刻（取自时间戳，不是回调的时刻），微秒。
    /// 不是 48 kHz Float32、1 或 2 声道时返回 false，什么也不发。
    @discardableResult
    public func append(_ sample: CMSampleBuffer, capturedAt: UInt64) -> Bool {
        guard let samples = sample.interleavedStereo() else { return false }
        append(samples, capturedAt: capturedAt)
        return true
    }

    /// 48 kHz 立体声，左右交错，长度任意。
    public func append(_ samples: [Float], capturedAt: UInt64) { append(samples, capturedAt: capturedAt, now: Self.now()) }

    func append(_ samples: [Float], capturedAt: UInt64, now: UInt64) {
        framer.withLock { $0.add(samples, capturedAt: capturedAt, now: now) }.forEach(send)
    }

    /// 没有声音时系统可能干脆不给数据，这时自己往下数。
    func fillIdleTime(at now: UInt64) { framer.withLock { $0.fillIdleTime(at: now) }.forEach(send) }

    private static func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1_000 }
}

/// 把任意长度的声音切成一帧一帧。编号跟着采集时刻走，接收端才分得清空档和迟到。
private struct AudioFramer {
    private static let frameSize = 2 * AudioPacket.samplesPerFrame
    /// 安静下来后再编这么多帧：编码器里还压着几毫秒声音，两端的编解码器也需要一起静下来，之后跳过的帧才不会让它们对不上。
    private static let encodedSilentFrames = 10
    /// 接缝处的过渡，5 ms。
    private static let seam = 480

    private let encoder: OpusEncoder
    /// 还不够一帧的。
    private var pending: [Float] = []
    /// 接在 `pending` 后面的采样点应该是什么时刻的，nil 表示还没开始。
    private var expected: UInt64?
    private var lastHeardAt: UInt64 = 0
    private var lastSample: [Float] = [0, 0]
    /// 接下来的声音和前面接不上：中间漏了一段，或者前面是补的静音。
    private var isBroken = true
    /// 接不上的地方前后差多少，要在后面的声音里慢慢抹平，否则会「啪」地一声。
    private var drop: [Float] = [0, 0]
    private var seamLeft = 0
    private var sequence: UInt32 = 0
    /// 前两帧编好的内容，新的在前。
    private var recent: [[UInt8]] = []
    private var silentFrames = 0

    init(encoder: OpusEncoder) { self.encoder = encoder }

    mutating func add(_ samples: [Float], capturedAt: UInt64, now: UInt64) -> [[UInt8]] {
        // 系统偶尔给个空的，它的时刻不能当真。
        guard samples.count >= 2 else { return [] }
        lastHeardAt = now
        var packets: [[UInt8]] = []
        let drift = expected.map { Int64(bitPattern: capturedAt &- $0) } ?? 0
        // 正在出声时，差得不多就不补静音，那样断得更明显；安静时多几帧少几帧没人听得见，就对得准一些。
        if drift >= (silentFrames == 0 ? 100_000 : 10_000) { packets = addSilence(lasting: UInt64(drift)) }
        // 时间戳本来就会抖一两毫秒，漏掉的至少是一整块。
        if drift.magnitude >= 5_000 { isBroken = true }
        return packets + push(samples.count % 2 == 0 ? samples : samples.dropLast(), endingAt: capturedAt &+ Self.duration(samples.count / 2))
    }

    mutating func fillIdleTime(at now: UInt64) -> [[UInt8]] {
        // 声音数据本来就会晚到几十毫秒，所以等 200 ms 才当它停了，补的时候也总是落后 100 ms。
        guard expected != nil, now > lastHeardAt, now - lastHeardAt >= 200_000 else { return [] }
        let idle = now - lastHeardAt - 100_000
        lastHeardAt += idle
        return addSilence(lasting: idle)
    }

    private mutating func addSilence(lasting hole: UInt64) -> [[UInt8]] {
        guard let start = expected else { return [] }
        let samples = Int(min(hole, 1 << 40)) * 48 / 1_000, encoded = min(samples, 9_600)
        isBroken = true
        defer { isBroken = true }
        let packets = push([Float](repeating: 0, count: 2 * encoded), endingAt: start &+ Self.duration(encoded))
        // 空档再长，也不用把里面的每一帧都编一遍。
        let skipped = (samples - encoded) / AudioPacket.samplesPerFrame
        sequence &+= UInt32(truncatingIfNeeded: skipped)
        return packets + push([Float](repeating: 0, count: 2 * (samples - encoded - skipped * AudioPacket.samplesPerFrame)), endingAt: start &+ hole)
    }

    private mutating func push(_ samples: [Float], endingAt end: UInt64) -> [[UInt8]] {
        var samples = samples
        if isBroken, samples.count >= 2 {
            drop = zip(lastSample, samples).map(-)
            (isBroken, seamLeft) = (false, Self.seam)
        }
        for i in samples.indices.prefix(seamLeft) { samples[i] += drop[i % 2] * Float(seamLeft - i) / Float(Self.seam) }
        seamLeft = max(0, seamLeft - samples.count)
        if samples.count >= 2 { lastSample = samples.suffix(2) }
        pending += samples
        expected = end
        var packets: [[UInt8]] = [], start = 0
        while pending.count - start >= Self.frameSize {
            let frame = Array(pending[start..<start + Self.frameSize]), capturedAt = end &- Self.duration((pending.count - start) / 2)
            if let packet = finish(frame, capturedAt: capturedAt) { packets.append(packet.encoded()) }
            start += Self.frameSize
        }
        pending.removeFirst(start)
        return packets
    }

    private mutating func finish(_ frame: [Float], capturedAt: UInt64) -> AudioPacket? {
        silentFrames = vDSP.maximumMagnitude(frame) <= 1 / 65_536 ? silentFrames + 1 : 0
        let emptyFrames = silentFrames - Self.encodedSilentFrames
        // 编不出来的那一帧当作静音，不影响后面的。
        let bytes = emptyFrames > 0 ? [] : (try? encoder.encode(frame)) ?? []
        var packet = AudioPacket(sequence: sequence, capturedAt: capturedAt, frames: [bytes] + recent)
        recent = Array(packet.frames.prefix(2))
        sequence &+= 1
        // 头三个静音包照发，丢一两个也不要紧；之后每 100 ms 一个。
        guard emptyFrames <= 3 || emptyFrames % 10 == 0 else { return nil }
        while packet.frames.count > 1, packet.frames.last == [] { packet.frames.removeLast() }
        return packet
    }

    private static func duration(_ samples: Int) -> UInt64 { UInt64(samples) * 1_000 / 48 }
}

private extension CMSampleBuffer {
    func interleavedStereo() -> [Float]? {
        guard let format = formatDescription?.audioStreamBasicDescription, format.mFormatID == kAudioFormatLinearPCM, format.mSampleRate == 48_000,
              format.mBitsPerChannel == 32, format.mFormatFlags & kAudioFormatFlagIsFloat != 0, format.mFormatFlags & kAudioFormatFlagIsBigEndian == 0,
              (1...2).contains(format.mChannelsPerFrame) else { return nil }
        guard numSamples > 0 else { return [] }
        return try? withAudioBufferList { buffers, _ in
            // 交错的在一块里隔一个取一个，分声道的是两块，单声道的左右都用同一块。
            guard let first = buffers.first, let last = buffers.last, first.mNumberChannels > 0 else { return [] }
            let left = UnsafeBufferPointer<Float>(first), right = UnsafeBufferPointer<Float>(last), step = Int(first.mNumberChannels)
            let count = min(left.count, right.count) / step
            var samples = [Float](repeating: 0, count: 2 * count)
            for i in 0..<count {
                samples[2 * i] = left[i * step]
                samples[2 * i + 1] = right[i * step + step - 1]
            }
            return samples
        }
    }
}

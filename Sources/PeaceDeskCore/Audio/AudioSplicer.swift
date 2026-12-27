/// 把一帧帧声音接成连续的波形。样本都是 48 kHz 立体声、左右交错，一帧 10 ms。
///
/// 缺帧时填零会「啪」地响一声，所以重复刚才的声音并淡出，来了新声音再过渡过去。
public struct AudioSplicer: Sendable {
    /// 接缝处的过渡，5 ms。
    fileprivate static let seam = 240

    /// 刚放过的，补出来的也算。
    private var played = [Float](repeating: 0, count: 2 * Repetition.neededHistory)
    private var repetition: Repetition?

    public init() {}

    /// 放下一帧。`follows` 表示在原来的声音里它就紧跟着刚放的那一帧，不用过渡。
    public mutating func append(_ frame: [Float], follows: Bool) -> [Float] {
        var frame = frame
        if !follows || repetition != nil {
            Self.fade(from: repeatPlayed(count: Self.seam), into: &frame)
            repetition = nil
        }
        remember(frame)
        return frame
    }

    /// 没有新声音可放：重复刚才的，越来越轻，到 `AudioJitterBuffer.concealableFrames` 帧时完全安静。
    public mutating func conceal() -> [Float] {
        let frame = repeatPlayed(count: AudioPacket.samplesPerFrame)
        remember(frame)
        return frame
    }

    /// 跳过中间的声音：开头接得上 `first` 之前的，结尾接得上 `last` 之后的。
    public static func blend(from first: [Float], to last: [Float]) -> [Float] {
        var frame = last
        fade(from: first, into: &frame)
        return frame
    }

    private static func fade(from old: [Float], into new: inout [Float]) {
        for i in old.indices { new[i] = old[i] + (new[i] - old[i]) * Float(i / 2 + 1) / Float(old.count / 2 + 1) }
    }

    private mutating func remember(_ frame: [Float]) {
        played.removeFirst(frame.count)
        played += frame
    }

    private mutating func repeatPlayed(count: Int) -> [Float] {
        if repetition == nil { repetition = Repetition(of: played) }
        return (0..<2 * count).map { _ in repetition?.next() ?? 0 }
    }
}

/// 从刚放过的声音里截下一段，首尾相接地重复。
private struct Repetition {
    /// 一段最短、最长多少：太短听着像蜂鸣，20 ms 装得下 50 Hz 的一个周期。
    private static let lags = 480...960
    private static let compared = 480
    private static let seam = AudioSplicer.seam
    private static let fadeOut = AudioJitterBuffer.concealableFrames * AudioPacket.samplesPerFrame
    static let neededHistory = lags.upperBound + compared

    private var loop: [Float]
    /// 刚放完的那个点和这一段的起点差多少，开头要慢慢补上。
    private let gap: [Float]
    /// 不能比刚放完的更响：否则噪声的接缝会冒尖，已经停了的声音会又冒出来。
    private let peak: Float
    private var position = 0

    init(of played: [Float]) {
        peak = played.suffix(2 * Self.seam).reduce(0) { max($0, abs($1)) }
        let start = played.count - 2 * (peak == 0 ? Self.lags.lowerBound : Self.lagOfBestMatch(in: played))
        loop = Array(played[start...])
        gap = [played[played.count - 2] - played[start - 2], played[played.count - 1] - played[start - 1]]
        // 结尾过渡成再往前一段的结尾，它后面本来接的就是这一段的开头。
        for i in 0..<2 * Self.seam {
            let end = loop.count - 2 * Self.seam + i
            loop[end] += (played[start - 2 * Self.seam + i] - loop[end]) * Float(i / 2 + 1) / Float(Self.seam + 1)
        }
    }

    mutating func next() -> Float {
        defer { position += 1 }
        let time = position / 2
        guard time < Self.fadeOut else { return 0 }
        let sample = loop[position % loop.count] + gap[position % 2] * max(0, 1 - Float(time + 1) / Float(Self.seam))
        return max(-peak, min(peak, sample)) * (1 - Float(time + 1) / Float(Self.fadeOut))
    }

    /// 往回退多少，波形和刚放完的最像。从那里接着放，听起来就像没断。
    private static func lagOfBestMatch(in played: [Float]) -> Int {
        played.withUnsafeBytes { played in
            var best = (lag: lags.lowerBound, score: Float(0))
            for lag in lags {
                var product = SIMD16<Float>.zero, energy = SIMD16<Float>.zero
                for offset in stride(from: played.count - compared * 8, to: played.count, by: 64) {
                    let recent = played.loadUnaligned(fromByteOffset: offset, as: SIMD16<Float>.self)
                    let earlier = played.loadUnaligned(fromByteOffset: offset - lag * 8, as: SIMD16<Float>.self)
                    product += recent * earlier
                    energy += earlier * earlier
                }
                let match = product.sum()
                guard match > 0 else { continue }
                let score = match * match / energy.sum()
                if score > best.score { best = (lag, score) }
            }
            return best.lag
        }
    }
}

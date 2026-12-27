import Foundation

/// 把 48 kHz 立体声放快或放慢一点点，好跟上对方的时钟。音调会跟着变 0.4% 以内，听不出来。
public struct AudioSpeedChanger: Sendable {
    /// 每个输出点由前后各 16 个输入点算出，再少高音就会变闷。
    private static let taps = 32
    private static let steps = 256
    /// 一组权重占多少字节。每个权重连写两遍，左右声道一起算。
    private static let rowSize = taps * 2 * MemoryLayout<Float>.stride
    /// 输出点落在两个输入点之间的各个位置时该用的权重，每个位置一行。
    private static let weights: [Float] = (0...steps).flatMap { step in
        let between = Double(step) / Double(steps)
        let row = (0..<taps).map { tap in
            let distance = Double(tap - taps / 2 + 1) - between, x = Double.pi * distance
            let window = 0.42 + 0.5 * cos(x * 2 / Double(taps)) + 0.08 * cos(x * 4 / Double(taps))
            return distance == 0 ? 1 : sin(x) / x * window
        }
        // 合计必须是 1，否则响度会随位置忽大忽小。
        let sum = row.reduce(0, +)
        return row.flatMap { [Float($0 / sum), Float($0 / sum)] }
    }

    /// 还没用完的输入，左右交错。
    private var samples = [Float](repeating: 0, count: 2 * (taps - 1))
    private var position = 0.0

    public init() {}

    /// `speed` 为 1 时原样输出（晚 16 个点）。结果比输入长还是短取决于速度。
    public mutating func play(_ frame: [Float], speed: Double) -> [Float] {
        samples += frame
        var output: [Float] = [], position = position
        output.reserveCapacity(frame.count + 16)
        samples.withUnsafeBytes { samples in
            Self.weights.withUnsafeBytes { weights in
                while Int(position) * 8 + Self.rowSize <= samples.count {
                    let step = (position - position.rounded(.down)) * Double(Self.steps), row = Int(step) * Self.rowSize
                    var sum = SIMD16<Float>.zero
                    for offset in stride(from: 0, to: Self.rowSize, by: 64) {
                        let this = weights.loadUnaligned(fromByteOffset: row + offset, as: SIMD16<Float>.self)
                        let next = weights.loadUnaligned(fromByteOffset: row + Self.rowSize + offset, as: SIMD16<Float>.self)
                        let sound = samples.loadUnaligned(fromByteOffset: Int(position) * 8 + offset, as: SIMD16<Float>.self)
                        sum += sound * (this + (next - this) * Float(step - step.rounded(.down)))
                    }
                    output.append(sum.evenHalf.sum())
                    output.append(sum.oddHalf.sum())
                    position += speed
                }
            }
        }
        let used = min(Int(position), samples.count / 2)
        samples.removeFirst(2 * used)
        self.position = position - Double(used)
        return output
    }
}

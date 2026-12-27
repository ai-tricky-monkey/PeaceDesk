import _Builtin_intrinsics.arm.neon
import Foundation

/// GF(256) 上的 Reed–Solomon（Cauchy 矩阵）。n 个数据包配 k 个冗余包，丢掉任意不超过 k 个都能还原。
/// 冗余包 r 对数据包 c 的系数只取决于 r 和 c，与帧大小无关。
public enum ErasureCode {
    public static let maxDataShards = 128
    public static let maxParityShards = 128

    private static let tables: (log: [UInt8], exp: [UInt8]) = {
        var log = [UInt8](repeating: 0, count: 256)
        var exp = [UInt8](repeating: 0, count: 512)
        var x = 1
        for i in 0..<255 {
            exp[i] = UInt8(x)
            log[x] = UInt8(i)
            x <<= 1
            if x & 0x100 != 0 { x ^= 0x11D }
        }
        for i in 255..<512 { exp[i] = exp[i - 255] }
        return (log, exp)
    }()

    static func multiply(_ a: UInt8, _ b: UInt8) -> UInt8 {
        guard a != 0, b != 0 else { return 0 }
        return tables.exp[Int(tables.log[Int(a)]) + Int(tables.log[Int(b)])]
    }

    static func inverse(_ a: UInt8) -> UInt8 {
        precondition(a != 0)
        return tables.exp[255 - Int(tables.log[Int(a)])]
    }

    /// `count` 个数据包要配几个冗余包，才能让一个纠错块补不回来的概率不超过 `risk`。
    /// 按比例给冗余时，小帧总是不够、大帧总是浪费：同样 1.5% 的丢包，5 个包要配 2 个，100 个包配 6 个就行。
    static func parityShards(forData count: Int, loss: Double, risk: Double) -> Int {
        guard loss > 0 else { return 0 }
        // 冗余最多占到画面的一半；小帧本来就没几个包，放宽到 6 个。
        let loss = min(loss, 0.5), most = min(maxParityShards, max(6, (count + 1) / 2))
        for parity in (loss >= 0.01 ? 2 : 1)..<most {
            let total = count + parity
            var exactly = pow(1 - loss, Double(total)), atMost = exactly
            for lost in 1...parity {
                exactly *= Double(total - lost + 1) / Double(lost) * loss / (1 - loss)
                atMost += exactly
            }
            if 1 - atMost <= risk { return parity }
        }
        return most
    }

    static func coefficient(parity: Int, data: Int) -> UInt8 {
        inverse(UInt8(maxDataShards + parity) ^ UInt8(data))
    }

    /// destination ^= factor * source。用 NEON 查表，约 17 GB/s；一帧 143 个包加 15 个冗余只要 0.14 ms。
    static func accumulate(_ destination: UnsafeMutableRawPointer, _ source: UnsafeRawPointer, count: Int, factor: UInt8) {
        guard factor != 0 else { return }
        var low = SIMD16<UInt8>(), high = SIMD16<UInt8>()
        for i in 0..<16 {
            low[i] = multiply(UInt8(i), factor)
            high[i] = multiply(UInt8(i << 4), factor)
        }
        let nibble = SIMD16<UInt8>(repeating: 0x0F)
        var i = 0
        while i + 16 <= count {
            let value = source.loadUnaligned(fromByteOffset: i, as: SIMD16<UInt8>.self)
            let product = vqtbl1q_u8(low, value & nibble) ^ vqtbl1q_u8(high, value &>> 4)
            let sum = destination.loadUnaligned(fromByteOffset: i, as: SIMD16<UInt8>.self) ^ product
            destination.storeBytes(of: sum, toByteOffset: i, as: SIMD16<UInt8>.self)
            i += 16
        }
        while i < count {
            let byte = source.load(fromByteOffset: i, as: UInt8.self)
            destination.storeBytes(of: destination.load(fromByteOffset: i, as: UInt8.self) ^ multiply(byte, factor), toByteOffset: i, as: UInt8.self)
            i += 1
        }
    }

    /// 算出一个冗余包。输出必须已清零。
    static func makeParity(index: Int, dataCount: Int, shardSize: Int,
                           data: (Int) -> UnsafeRawPointer, output: UnsafeMutableRawPointer) {
        for column in 0..<dataCount {
            accumulate(output, data(column), count: shardSize, factor: coefficient(parity: index, data: column))
        }
    }

    /// 还原缺失的数据包，就地写回。冗余不够时返回 false，不改动任何数据。
    /// - Parameter parity: 收到的冗余包（编号和内容）。内容会被改写。
    static func repair(missing: [Int], dataCount: Int, shardSize: Int,
                       data: (Int) -> UnsafeMutableRawPointer, parity: [(index: Int, bytes: UnsafeMutableRawPointer)]) -> Bool {
        let count = missing.count
        guard count > 0 else { return true }
        guard parity.count >= count else { return false }
        let rows = Array(parity.prefix(count))
        let absent = Set(missing)

        // 先把已收到的数据从冗余里消掉，剩下的只和缺失的包有关。
        for row in rows {
            for column in 0..<dataCount where !absent.contains(column) {
                accumulate(row.bytes, data(column), count: shardSize, factor: coefficient(parity: row.index, data: column))
            }
        }
        guard let solution = invert(rows.map { row in missing.map { coefficient(parity: row.index, data: $0) } }) else { return false }
        for (i, column) in missing.enumerated() {
            let output = data(column)
            output.initializeMemory(as: UInt8.self, repeating: 0, count: shardSize)
            for (j, row) in rows.enumerated() {
                accumulate(output, row.bytes, count: shardSize, factor: solution[i][j])
            }
        }
        return true
    }

    /// 高斯消元求逆。Cauchy 子矩阵一定可逆，返回 nil 只会因为输入重复了行。
    private static func invert(_ matrix: [[UInt8]]) -> [[UInt8]]? {
        let n = matrix.count
        var left = matrix
        var right = (0..<n).map { row in (0..<n).map { UInt8($0 == row ? 1 : 0) } }
        for pivot in 0..<n {
            guard let swap = (pivot..<n).first(where: { left[$0][pivot] != 0 }) else { return nil }
            left.swapAt(pivot, swap)
            right.swapAt(pivot, swap)
            let scale = inverse(left[pivot][pivot])
            for k in 0..<n {
                left[pivot][k] = multiply(left[pivot][k], scale)
                right[pivot][k] = multiply(right[pivot][k], scale)
            }
            for row in 0..<n where row != pivot && left[row][pivot] != 0 {
                let factor = left[row][pivot]
                for k in 0..<n {
                    left[row][k] ^= multiply(left[pivot][k], factor)
                    right[row][k] ^= multiply(right[pivot][k], factor)
                }
            }
        }
        return right
    }
}

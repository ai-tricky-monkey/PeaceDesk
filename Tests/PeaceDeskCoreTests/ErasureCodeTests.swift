import XCTest
@testable import PeaceDeskCore

final class ErasureCodeTests: XCTestCase {
    private func parity(_ data: [[UInt8]], count: Int) -> [[UInt8]] {
        (0..<count).map { row in
            var output = [UInt8](repeating: 0, count: data[0].count)
            output.withUnsafeMutableBytes { out in
                for (column, shard) in data.enumerated() {
                    shard.withUnsafeBytes {
                        ErasureCode.accumulate(out.baseAddress!, $0.baseAddress!, count: $0.count, factor: ErasureCode.coefficient(parity: row, data: column))
                    }
                }
            }
            return output
        }
    }

    private func repaired(_ data: [[UInt8]], parity: [[UInt8]], lost: Set<Int>, using rows: [Int]) -> [[UInt8]]? {
        let size = data[0].count
        let storage = UnsafeMutableRawPointer.allocate(byteCount: (data.count + rows.count) * size, alignment: 16)
        defer { storage.deallocate() }
        for (i, shard) in data.enumerated() {
            let blank = [UInt8](repeating: 0xEE, count: size)
            (lost.contains(i) ? blank : shard).withUnsafeBytes { (storage + i * size).copyMemory(from: $0.baseAddress!, byteCount: size) }
        }
        for (i, row) in rows.enumerated() {
            parity[row].withUnsafeBytes { (storage + (data.count + i) * size).copyMemory(from: $0.baseAddress!, byteCount: size) }
        }
        let ok = ErasureCode.repair(missing: lost.sorted(), dataCount: data.count, shardSize: size, data: { storage + $0 * size },
                                    parity: rows.enumerated().map { ($1, storage + (data.count + $0) * size) })
        guard ok else { return nil }
        return (0..<data.count).map { Array(UnsafeRawBufferPointer(start: storage + $0 * size, count: size)) }
    }

    /// 向量化的查表必须和逐字节的定义一致，否则两端各算各的也会「自洽」地错。
    func testVectorKernelMatchesDefinition() {
        var random = SeededRandom(1)
        for count in [1, 15, 16, 17, 64, 1_167, 1_168] {
            let source = random.bytes(count), before = random.bytes(count)
            for factor: UInt8 in [0, 1, 2, 0x1D, 0x80, 0xFF] {
                var output = before
                output.withUnsafeMutableBytes { out in
                    source.withUnsafeBytes { ErasureCode.accumulate(out.baseAddress!, $0.baseAddress!, count: count, factor: factor) }
                }
                XCTAssertEqual(output, zip(before, source).map { $0 ^ ErasureCode.multiply($1, factor) }, "count \(count) factor \(factor)")
            }
        }
    }

    func testAnyLossUpToParityCountIsRepaired() {
        var random = SeededRandom(2)
        for (n, k) in [(1, 1), (5, 2), (45, 5), (128, 26), (128, 128)] {
            let data = (0..<n).map { _ in random.bytes(64) }
            let extra = parity(data, count: k)
            for _ in 0..<6 {
                let lost = Set((0..<n).shuffled(using: &random).prefix(min(n, k)))
                let rows = Array((0..<k).shuffled(using: &random).prefix(lost.count))
                XCTAssertEqual(repaired(data, parity: extra, lost: lost, using: rows), data, "n=\(n) k=\(k)")
            }
        }
    }

    func testTooFewParityIsReportedNotGuessed() {
        var random = SeededRandom(3)
        let data = (0..<10).map { _ in random.bytes(32) }
        XCTAssertNil(repaired(data, parity: parity(data, count: 2), lost: [1, 4, 7], using: [0, 1]))
    }

    /// 冗余个数按「一千帧里最多一帧补不回来」算。这里真的丢包数一遍，而不是把公式再算一遍。
    func testParityCountKeepsUnrepairableFramesRare() throws {
        var random = SeededRandom(4)
        for loss in [0.01, 0.03, 0.1] {
            for bytes in [900, 6_000, 40_000, 400_000] {
                let layout = try XCTUnwrap(ShardLayout(frameBytes: bytes, expectedLoss: loss)), rounds = 4_000
                var failed = 0
                for _ in 0..<rounds {
                    let isRepairable = (0..<layout.blocks).allSatisfy { block in
                        let total = layout.dataShards(inBlock: block).count + layout.parityShards(inBlock: block).count
                        return (0..<total).count { _ in random.chance(loss) } <= layout.parityShards / layout.blocks
                    }
                    if !isRepairable { failed += 1 }
                }
                XCTAssertLessThan(failed, rounds * 3 / 1_000, "丢包 \(loss)，\(bytes) 字节，配了 \(layout.parityShards) 个")
            }
        }
        XCTAssertEqual(ShardLayout(frameBytes: 40_000, expectedLoss: 0)?.parityShards, 0)
        XCTAssertLessThan(try XCTUnwrap(ShardLayout(frameBytes: 140_000, expectedLoss: 0.01)).parityShards, 10, "大帧不该再按固定比例浪费")
        XCTAssertEqual(ErasureCode.parityShards(forData: 128, loss: 0.9, risk: 0.001), 64, "丢得再多也不能让冗余比画面还大")
    }
}

import Foundation
import Synchronization

/// 数一数每秒上屏几张新画面，算出平均每一段花了多久。
final class PictureMeter: Sendable {
    private struct Sums {
        var shown = 0
        var timed = 0
        /// 微秒。`arrival` 从采集算到收齐，里面还包着编码。
        var arrival = 0.0, decode = 0.0, display = 0.0
    }

    private let sums = Mutex(Sums())

    func presented(_ picture: ReceivedPicture, at time: UInt64) {
        sums.withLock {
            $0.shown += 1
            guard let capturedAt = picture.capturedAt else { return }
            $0.timed += 1
            $0.arrival += Self.elapsed(from: capturedAt, to: picture.completedAt)
            $0.decode += Self.elapsed(from: picture.completedAt, to: picture.decodedAt)
            $0.display += Self.elapsed(from: picture.decodedAt, to: time)
        }
    }

    /// 取走上次以来的结果，重新开始数。
    /// - Parameter encode: 被控端报来的编码耗时，毫秒。
    func take(encode: Double) -> (shown: Int, latency: PictureLatency?) {
        let sums = self.sums.withLock { exchange(&$0, with: Sums()) }
        guard sums.timed > 0 else { return (sums.shown, nil) }
        func average(_ sum: Double) -> Double { sum / Double(sums.timed) / 1_000 }
        return (sums.shown, PictureLatency(encode: encode, network: max(0, average(sums.arrival) - encode), decode: average(sums.decode), display: average(sums.display)))
    }

    /// 两台机器的时钟对得再准也有零点几毫秒的误差，可能算出负数。
    private static func elapsed(from start: UInt64, to end: UInt64) -> Double { end > start ? Double(end - start) : 0 }
}

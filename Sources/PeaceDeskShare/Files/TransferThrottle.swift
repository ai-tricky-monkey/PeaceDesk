import PeaceDeskLink
import Synchronization

/// 文件传输的限速。会话进行时由外面随时调整，正在传的文件马上跟着变；同时有几个传输时合起来不超过这个数。
public final class TransferThrottle: Sendable {
    /// 再低就和停住没有区别了。
    private static let slowest = 16 * 1_024
    private static let largestPiece = 64 * 1_024
    /// 晚醒了最多补回这么久的量，微秒。
    private static let catchUp: UInt64 = 100_000

    private struct State {
        var bytesPerSecond: Int?
        /// 上一段按限速要到什么时候才算传完。记时刻不记欠多少字节：改了限速，欠下的时间不变，既不会停住好几秒，也不会白送一段。
        var busyUntil: UInt64 = 0
        var used = 0
    }

    private final class Quota: Sendable { let state = Mutex(State()) }

    private let quota: Quota
    private let isReleased = Atomic(false)

    public init(bytesPerSecond: Int? = nil) {
        quota = Quota()
        self.bytesPerSecond = bytesPerSecond
    }

    /// 归一批文件用，和 `other` 合用同一份额度。
    public init(sharing other: TransferThrottle) { quota = other.quota }

    /// 从现在起这一批不再受限，合用额度的别的几批照旧。
    public func release() { isReleased.store(true, ordering: .relaxed) }

    /// nil 表示不限。低于 16 KB/s 按 16 KB/s 算。
    public var bytesPerSecond: Int? {
        get { isReleased.load(ordering: .relaxed) ? nil : quota.state.withLock { $0.bytesPerSecond } }
        set { quota.state.withLock { $0.bytesPerSecond = newValue.map { max($0, Self.slowest) } } }
    }

    /// 上次问过以后，合用这份额度的一共传了多少字节。
    public func takeUsed() -> Int { quota.state.withLock { exchange(&$0.used, with: 0) } }

    /// 一次最多传多少，不超过五十分之一秒的量。一段是一口气塞进网络的，太大了，正好这时按下的键就要排在它后面。
    var pieceSize: Int { bytesPerSecond.map { min(Self.largestPiece, max(4_096, $0 / 50)) } ?? Self.largestPiece }

    /// 等到有额度再返回。
    func take(_ bytes: Int) async throws {
        while !isReleased.load(ordering: .relaxed), let wait = take(bytes, at: LinkClock.now()) {
            // 一次最多睡 0.1 秒，这样放宽限速后很快就能快起来。
            try await Task.sleep(for: .microseconds(min(wait, 100_000)))
        }
    }

    /// 现在能传就记下并返回 nil，否则返回还要等多少微秒。
    private func take(_ bytes: Int, at now: UInt64) -> UInt64? {
        quota.state.withLock { state in
            if let rate = state.bytesPerSecond {
                guard state.busyUntil <= now else { return state.busyUntil - now }
                state.busyUntil = max(state.busyUntil, now - min(now, Self.catchUp)) + UInt64(Double(bytes) * 1_000_000 / Double(rate))
            }
            state.used += bytes
            return nil
        }
    }
}

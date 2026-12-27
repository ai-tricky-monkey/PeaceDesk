import Darwin
import Foundation

/// 准时醒来。
///
/// 没有窗口的进程会被系统合并定时器：说好睡 1 ms，实际可能睡 100 ms（2026-12-26 实测）。
/// 实时线程不受影响，代价是必须很快干完活再睡。
public enum PreciseTiming {
    private static let timebase: mach_timebase_info = {
        var info = mach_timebase_info()
        mach_timebase_info(&info)
        return info
    }()

    private static func ticks(microseconds: UInt64) -> UInt64 { microseconds * 1_000 * UInt64(timebase.denom) / UInt64(timebase.numer) }

    /// 每次醒来最多连续干 2 ms，要在 5 ms 内干完。
    public static func makeCurrentThreadRealtime() {
        var policy = thread_time_constraint_policy(period: 0, computation: UInt32(ticks(microseconds: 2_000)),
                                                   constraint: UInt32(ticks(microseconds: 5_000)), preemptible: 1)
        let count = mach_msg_type_number_t(MemoryLayout<thread_time_constraint_policy>.size / MemoryLayout<integer_t>.size)
        let thread = pthread_mach_thread_np(pthread_self())
        _ = withUnsafeMutablePointer(to: &policy) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { thread_policy_set(thread, thread_policy_flavor_t(THREAD_TIME_CONSTRAINT_POLICY), $0, count) }
        }
    }

    /// - Parameter time: `LinkClock` 的时刻，微秒。
    public static func sleep(until time: UInt64) {
        let now = LinkClock.now()
        guard time > now else { return }
        mach_wait_until(mach_absolute_time() + ticks(microseconds: time - now))
    }
}

/// 会话期间一直持有它。
///
/// 不声明的话，系统会把后台进程的定时器和队列都往后拖，单程延迟从 4 ms 变成 16 ms（2026-12-26 实测）。
public final class LowLatencyActivity: @unchecked Sendable {
    // 建好后只在析构时用一次。
    private let token: any NSObjectProtocol

    public init(reason: String) {
        // 只防应用被降速。要不要防睡眠由各自的电源管理决定。
        token = ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical], reason: reason)
    }

    deinit { ProcessInfo.processInfo.endActivity(token) }
}

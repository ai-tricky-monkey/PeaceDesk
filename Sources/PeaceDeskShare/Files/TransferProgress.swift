import Foundation
import Synchronization

public struct TransferProgress: Equatable, Sendable {
    public var currentFile = ""
    /// 包括续传时对方已有的部分，以及跳过的文件。
    public var completedBytes: Int64 = 0
    public var totalBytes: Int64 = 0
    /// 最近两秒实际传过的平均速度。
    public var bytesPerSecond: Double = 0
    /// 大约还要多少秒。刚开始、停住了、快传完时为 nil：前两种说不准，后一种来不及看。
    public var secondsLeft: Double?
    /// 连接断了，正在重连。
    public var isReconnecting = false
}

public struct TransferResult: Equatable, Sendable {
    /// 每个所选项目最后放在哪里，是接收那台 Mac 上的完整路径；同名时名字会带编号。
    public var saved: [String] = []
    public var fileCount = 0
    public var byteCount: Int64 = 0
    /// 没有传的和没有传成的。不为空时要告诉用户，不能只看有没有抛错。
    public var skipped: [SkippedItem] = []
}

public struct SkippedItem: Equatable, Sendable {
    /// 发送那台 Mac 上的完整路径。
    public var path: String
    public var reason: FileProblem
}

/// 把逐段的进展汇总成每秒最多十次的进度通知。
final class ProgressMeter: Sendable {
    private struct State {
        var progress = TransferProgress()
        /// 当前文件之外已经处理完的。
        var settled: Int64 = 0
        var current: (index: Int, size: Int64, done: Int64)?
        /// 最近十二秒的。速度只看最后两秒，还要多久看全部，一阵快一阵慢时才不会跟着跳。
        var recent: [(at: ContinuousClock.Instant, bytes: Int)] = []
        /// 估计什么时候传完，上次是什么时候估的。
        var estimate: (end: ContinuousClock.Instant, at: ContinuousClock.Instant)?
        var reportedAt: ContinuousClock.Instant?
        var secured: Int64 = 0

        /// 和原来估的差得不多，就让倒数快一点或慢一点，慢慢对上，不往回跳；差得多了才重新说。
        mutating func estimateEnd(at now: ContinuousClock.Instant) {
            // 大小来自对方，用整数相减可能溢出。
            let bytes = recent.reduce(0) { $0 + $1.bytes }, left = Double(progress.totalBytes) - Double(progress.completedBytes)
            guard let first = recent.first, now - first.at >= .seconds(5), bytes > 0, left > 0 else { return estimate = nil }
            let seconds = min(left / Double(bytes) * ((now - first.at) / .seconds(1)), 1e9)
            let off = estimate.map { seconds - ($0.end - now) / .seconds(1) } ?? .infinity
            guard let last = estimate, abs(off) <= max(5, seconds * 0.2) else { return estimate = (now + .seconds(seconds), now) }
            let most = (now - last.at) / .seconds(1) / 2
            estimate = (last.end + .seconds(min(max(off, -most), most)), now)
        }
    }

    private let state = Mutex(State())
    private let report: @Sendable (TransferProgress) -> Void

    init(_ report: @escaping @Sendable (TransferProgress) -> Void) { self.report = report }

    /// 接收方已经存下、断线也不会丢的量，它在涨才算真的有进展。
    /// 发出去的不能算：一连上就断的连接，每次也能把一段内容塞进系统缓冲，会没完没了地重试。
    var secured: Int64 { state.withLock { $0.secured } }

    /// 每批开始前按计划重新对一遍账：断线前发出去却没等到回执的不算数。
    func settle(done: Int64, total: Int64, secured: Int64) {
        update {
            $0.secured = secured
            $0.settled = done
            $0.current = nil
            $0.progress.totalBytes = total
            $0.progress.isReconnecting = false
        }
    }

    /// 开始下一个文件，上一个就算处理完了。同一个文件从头再来时编号不变。
    func begin(_ index: Int, _ name: String, size: Int64, planned: Int64, offset: Int64) {
        update { state in
            let isAgain = state.current?.index == index
            if !isAgain { state.settled = state.settled.addingClamped(state.current?.size ?? 0) }
            state.progress.totalBytes = state.progress.totalBytes.addingClamped(size - (isAgain ? state.current?.size ?? 0 : planned))
            state.progress.currentFile = name
            state.current = (index, size, offset)
        }
    }

    func advance(_ bytes: Int, at now: ContinuousClock.Instant = .now) {
        update(at: now) { state in
            state.current?.done += Int64(bytes)
            // 十分之一秒之内的合在一起记，快的时候每秒有上万段。
            if let last = state.recent.last, now - last.at < .milliseconds(100) { state.recent[state.recent.count - 1].bytes += bytes } else { state.recent.append((now, bytes)) }
        }
    }

    /// 没有进展时也要隔一会儿算一次，否则网络卡住了还显示着原来的速度。
    func refresh(at now: ContinuousClock.Instant = .now) {
        if state.withLock({ $0.reportedAt != nil }) { update(at: now) { _ in } }
    }

    func reconnecting() {
        update(always: true) {
            $0.recent = []
            $0.progress.isReconnecting = true
        }
    }

    func finish(total: Int64) {
        update(always: true) {
            $0.settled = total
            $0.current = nil
            $0.progress.totalBytes = total
            $0.progress.isReconnecting = false
        }
    }

    private func update(at now: ContinuousClock.Instant = .now, always: Bool = false, _ change: (inout State) -> Void) {
        state.withLock { state in
            change(&state)
            state.recent.removeAll { now - $0.at > .seconds(12) }
            state.progress.completedBytes = state.settled.addingClamped(min(state.current?.done ?? 0, state.current?.size ?? 0))
            let latest = state.recent.drop { now - $0.at > .seconds(2) }
            // 刚开始时时间太短，除出来的速度会高得离谱。
            state.progress.bytesPerSecond = latest.first.map { Double(latest.reduce(0) { $0 + $1.bytes }) / max(0.5, (now - $0.at) / .seconds(1)) } ?? 0
            state.estimateEnd(at: now)
            let left = state.estimate.map { ($0.end - now) / .seconds(1) }
            state.progress.secondsLeft = latest.isEmpty ? nil : left.flatMap { $0 >= 5 ? $0 : nil }
            guard always || state.reportedAt.map({ now - $0 >= .milliseconds(100) }) ?? true else { return }
            state.reportedAt = now
            // 在锁里报：正在传的和定时刷新的会同时来，放到外面，先后就可能颠倒。
            report(state.progress)
        }
    }
}

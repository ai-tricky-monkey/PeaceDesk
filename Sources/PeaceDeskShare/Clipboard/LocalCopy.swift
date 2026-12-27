import Synchronization

/// 本机剪贴板眼前的这一份：现在该不该送过去，送到了没有。
///
/// 记在通道外面：通道断了会重开，改了方向会换一条，而送到过的再送一遍，会盖掉对方后来复制的。
public final class LocalCopy: Sendable {
    public enum Status: Equatable, Sendable {
        /// 还没送到，包括还没看过的。
        case pending
        /// 是文件，还没送到。文件走文件通道，什么时候送由用的一方定。
        case files(LocalFiles)
        /// 对方已经写好，或者没有要送的。
        case settled
        /// 送不过去。里面没有能送的表示时，说不出更多，是 nil。
        case blocked(ClipboardEvent.SkipReason?)
    }

    private struct State {
        var isWanted: Bool
        var change: Int?
        var status = Status.pending
    }

    private let state: Mutex<State>
    private let onChange: @Sendable () -> Void

    /// - Parameters:
    ///   - settled: 以前就送到过的那一次变化。
    ///   - onChange: 状态可能变了。在哪个线程上都可能，只该用来转告。
    public init(isWanted: Bool, settled: Int? = nil, onChange: @escaping @Sendable () -> Void = {}) {
        state = Mutex(State(isWanted: isWanted, change: settled, status: settled == nil ? .pending : .settled))
        self.onChange = onChange
    }

    /// 对方正用得着。用不着的时候复制的，先不读也不送：多半和它无关，还可能不想让它知道。
    public var isWanted: Bool {
        get { state.withLock { $0.isWanted } }
        set { state.withLock { $0.isWanted = newValue } }
    }

    /// - Parameter change: 剪贴板现在的变化计数。
    public func status(at change: Int) -> Status { state.withLock { $0.change == change ? $0.status : .pending } }

    /// 还欠着，要读出来送过去。系统不让读的也一直算着：人在系统设置里放行以后，不用再复制一遍。
    func isDue(at change: Int) -> Bool { isWanted && [.pending, .blocked(.accessDenied)].contains(status(at: change)) }

    func set(_ status: Status, at change: Int) {
        state.withLock { ($0.change, $0.status) = (change, status) }
        onChange()
    }

    /// 对方写好了，或者不用再送了。这期间又复制了新的，就与眼前这一份无关。
    public func arrived(_ change: Int) {
        let isCurrent = state.withLock { state in
            if state.change == change { state.status = .settled }
            return state.change == change
        }
        if isCurrent { onChange() }
    }
}

import Foundation
import Network

/// 隔一会儿看一次，网络变了马上看。上一次还没看完时，不会同时再看。
@MainActor final class ReachWatch {
    private let interval: Duration
    private let look: @MainActor () async -> Void
    private var watching: [Task<Void, Never>] = []
    private var next: AsyncStream<Void>.Continuation?

    init(every interval: Duration, look: @escaping @MainActor () async -> Void) {
        self.interval = interval
        self.look = look
    }

    func start() {
        guard watching.isEmpty else { return }
        let (rounds, next) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        self.next = next
        watching = [
            Task { [look] in for await _ in rounds where !Task.isCancelled { await look() } },
            Task { [interval] in
                while !Task.isCancelled {
                    next.yield()
                    try? await Task.sleep(for: interval)
                }
            },
            Task { [weak self] in
                let monitor = NWPathMonitor()
                defer { monitor.cancel() }
                // 第一次报的是现在的样子，不是变化。
                for await _ in monitor.dropFirst() { self?.networkChanged() }
            }
        ]
    }

    func networkChanged() { next?.yield() }

    func stop() {
        for task in watching { task.cancel() }
        watching = []
        next = nil
    }
}

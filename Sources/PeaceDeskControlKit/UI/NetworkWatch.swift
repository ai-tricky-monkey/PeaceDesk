import PeaceDeskCore
import Observation

/// 网络慢到影响操作了没有。忽快忽慢时不跟着闪：变了以后，持续一会儿才算。
@MainActor @Observable final class NetworkWatch {
    /// 慢在哪，例如「120 ms」。不慢是 nil。
    private(set) var slowness: String?

    @ObservationIgnored private var changing: Task<Void, Never>?
    @ObservationIgnored private var follower: ModelFollower?

    func follow(_ model: RemoteSessionModel) { follower = ModelFollower { [weak self, weak model] in if let model { self?.look(at: model) } } }

    private func look(at model: RemoteSessionModel) {
        // 断开以后，量到的都是旧的。
        guard model.phase == .connected else {
            stopWaiting()
            if slowness != nil { slowness = nil }
            return
        }
        let current = Self.slowness(in: model.statistics)
        if (current == nil) == (slowness == nil) {
            stopWaiting()
            if current != slowness { slowness = current }
        } else if changing == nil {
            changing = Task { [weak self, weak model, patience = RemoteTips.rules.untilNetworkChanged] in
                try? await Task.sleep(for: patience)
                guard !Task.isCancelled, let self, let model else { return }
                changing = nil
                slowness = Self.slowness(in: model.statistics)
            }
        }
    }

    private func stopWaiting() {
        changing?.cancel()
        changing = nil
    }

    private static func slowness(in statistics: SessionStatistics) -> String? {
        if statistics.roundTrip.isFinite, statistics.roundTrip > 100 { return "\(Int(min(statistics.roundTrip, 99_999).rounded())) ms" }
        // 只是丢包多的时候，往返可能很短，写出来反而不像慢。
        if statistics.loss.isFinite, statistics.loss > 0.03 { return String(localized: "丢包 \(Int((min(statistics.loss, 1) * 100).rounded()))%") }
        return nil
    }
}

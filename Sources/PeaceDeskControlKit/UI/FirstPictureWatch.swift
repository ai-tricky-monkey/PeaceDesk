import Observation

/// 第一张画面等得太久了没有。
@MainActor @Observable final class FirstPictureWatch {
    private(set) var isOverdue = false

    @ObservationIgnored private var waiting: Task<Void, Never>?
    @ObservationIgnored private var follower: ModelFollower?

    func follow(_ model: RemoteSessionModel) { follower = ModelFollower { [weak self, weak model] in if let model { self?.look(at: model) } } }

    private func look(at model: RemoteSessionModel) {
        guard model.phase == .connected, !model.hasPicture else {
            waiting?.cancel()
            waiting = nil
            if isOverdue { isOverdue = false }
            return
        }
        guard waiting == nil else { return }
        waiting = Task { [weak self, patience = RemoteTips.rules.untilFirstPictureIsOverdue] in
            try? await Task.sleep(for: patience)
            if !Task.isCancelled { self?.isOverdue = true }
        }
    }
}

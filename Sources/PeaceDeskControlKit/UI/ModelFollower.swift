import Observation

/// 模型变了就把 `apply` 再跑一遍。窗口标题、工具栏这些不是 SwiftUI 的东西，不会自己跟着变。
@MainActor final class ModelFollower {
    private let apply: () -> Void

    init(_ apply: @escaping () -> Void) {
        self.apply = apply
        follow()
    }

    private func follow() {
        withObservationTracking(apply) { [weak self] in Task { @MainActor in self?.follow() } }
    }
}

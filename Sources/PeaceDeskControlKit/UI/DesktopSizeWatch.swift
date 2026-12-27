import PeaceDeskCore
import Foundation
import Observation

/// 桌面是不是正在换大小：把新大小发过去以后，过了一会儿，那么大的画面还没来。
@MainActor @Observable final class DesktopSizeWatch {
    private(set) var isChanging = false

    /// 上次看的时候，要的是多大。
    @ObservationIgnored private var wanted: VirtualDisplayShape?
    @ObservationIgnored private var waiting: Task<Void, Never>?
    @ObservationIgnored private var follower: ModelFollower?

    func follow(_ model: RemoteSessionModel) { follower = ModelFollower { [weak self, weak model] in if let model { self?.look(at: model) } } }

    private func look(at model: RemoteSessionModel) {
        // 看不到画面时有卡片。关着屏幕的 Mac 要等点亮了才换。这当中改的大小，等看得到了再算。
        guard model.showsPicture, !model.isScreenOff else { return stopWaiting() }
        let shape = model.request.virtualDisplay, isNew = shape != wanted
        wanted = shape
        // 没换成的，提示里会说。上一次没成的不算：这是新的一回。
        guard let shape, !model.showsDesktop(of: shape), isNew || !model.problems.contains(.virtualDisplayFailed) else { return stopWaiting() }
        guard isNew else { return }
        // 连着换的时候一直说着，不闪。
        waiting?.cancel()
        waiting = Task { [weak self, untilSaid = RemoteTips.rules.untilResizeIsSaid, untilGivenUp = RemoteTips.rules.untilResizeIsGivenUp] in
            try? await Task.sleep(for: untilSaid)
            guard !Task.isCancelled else { return }
            self?.isChanging = true
            try? await Task.sleep(for: untilGivenUp)
            if !Task.isCancelled { self?.isChanging = false }
        }
    }

    private func stopWaiting() {
        waiting?.cancel()
        waiting = nil
        if isChanging { isChanging = false }
    }
}

extension RemoteSessionModel {
    /// 眼前的画面已经是这么大的桌面了。屏比像素；画面只比形状，路窄时那台 Mac 会先缩小再送。
    fileprivate func showsDesktop(of shape: VirtualDisplayShape) -> Bool {
        // 那边建得出来的和要的可能差一点：宽高得是偶数，太大太小的也会收一收。
        let built = VirtualDisplayShape(followingWindow: CGSize(width: shape.width, height: shape.height), scale: CGFloat(shape.scale))
        guard let pictureSize, let screen = displays.first(where: { $0.id == showing }), (screen.width, screen.height) == (built.width * built.scale, built.height * built.scale) else { return false }
        // 缩小以后宽高各自取整，会差一两个像素。
        return abs(pictureSize.width * CGFloat(screen.height) / CGFloat(screen.width) - pictureSize.height) <= 3
    }
}

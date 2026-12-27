import AppKit
import PeaceDeskCore

extension TrackpadGesture {
    /// 不是捏合、旋转、双指轻点两下，或者手指只是放上去还没动，都返回 nil。
    init?(_ event: NSEvent) {
        let kind: Kind, amount: Float
        switch event.type {
        case .magnify: (kind, amount) = (.magnify, Float(event.magnification))
        case .rotate: (kind, amount) = (.rotate, event.rotation)
        case .smartMagnify:
            self = .smartMagnify
            return
        default: return nil
        }
        // NSEvent 的阶段和 `Phase` 数值不同。没有阶段的不知道什么时候算完，送过去那边会一直等着。
        let phase: Phase
        switch event.phase {
        case .began: phase = .began
        case .changed: phase = .changed
        case .ended: phase = .ended
        case .cancelled: phase = .cancelled
        default: return nil
        }
        self.init(kind: kind, phase: phase, amount: amount)
    }
}

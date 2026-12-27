/// 触控板上的捏合、旋转，和双指轻点两下（智能缩放）。
///
/// 再加新的种类，要另报一项 `HostAbility`：对方读到不认识的，同一个包里的按键也跟着不算数。
public struct TrackpadGesture: Equatable, Sendable {
    public enum Kind: UInt8, Sendable { case magnify = 1, rotate, smartMagnify }
    /// 数值和系统事件里的一样。
    public enum Phase: UInt8, Sendable { case began = 1, changed = 2, ended = 4, cancelled = 8 }

    public let kind: Kind
    public let phase: Phase
    /// 比上一步又放大了多少，或者又转了多少度。
    public let amount: Float

    /// 一次就完，没有后面的几步。
    public static let smartMagnify = Self(kind: .smartMagnify, phase: .began, amount: 0)

    /// 数来自网络，坏的当成没有动。
    public init(kind: Kind, phase: Phase, amount: Float) {
        // 一步最多放大到十倍、缩到十分之一、转半圈。缩到 -1 以下，画面会翻过来。
        let limits: ClosedRange<Float> = switch kind {
        case .magnify: -0.9...9
        case .rotate: -180...180
        case .smartMagnify: 0...0
        }
        self.kind = kind
        self.phase = kind == .smartMagnify ? .began : phase
        self.amount = amount.isFinite ? min(limits.upperBound, max(limits.lowerBound, amount)) : 0
    }

    /// 手指离开了，或者不算数了。
    public var isOver: Bool { phase == .ended || phase == .cancelled }
}

/// 开始了、还没结束的手势。应用只在开始的那一刻认定归哪个视图管：没有开始，后面的它收不到；没有结束，它一直等着。
struct OpenGestures: Sendable {
    private var kinds: [TrackpadGesture.Kind] = []

    /// 返回真正该做的：缺的开始和取消补上，没有用的不要。
    mutating func apply(_ gesture: TrackpadGesture) -> [TrackpadGesture] {
        let kind = gesture.kind, isOpen = kinds.contains(kind)
        guard kind != .smartMagnify else { return [gesture] }
        switch gesture.phase {
        case .began:
            guard !isOpen else { return [TrackpadGesture(kind: kind, phase: .cancelled, amount: 0), gesture] }
            kinds.append(kind)
        case .changed:
            guard gesture.amount != 0 else { return [] }
            guard isOpen else { return apply(TrackpadGesture(kind: kind, phase: .began, amount: 0)) + [gesture] }
        case .ended, .cancelled:
            guard isOpen else { return [] }
            kinds.removeAll { $0 == kind }
        }
        return [gesture]
    }

    mutating func cancelAll() -> [TrackpadGesture] {
        defer { kinds = [] }
        return kinds.map { TrackpadGesture(kind: $0, phase: .cancelled, amount: 0) }
    }
}

extension InputEvent {
    /// 手指还没停，后面还有新的。所以晚一点发、几步并成一步都不要紧。
    var isGestureChange: Bool { if case .gesture(let gesture, _, _) = self { gesture.phase == .changed } else { false } }

    /// 把后来的一步并进来。不是同一种手势，或者按着的修饰键变了，就返回 nil。
    func adding(_ next: InputEvent) -> InputEvent? {
        guard isGestureChange, next.isGestureChange, case .gesture(let earlier, _, let flags) = self, case .gesture(let later, let position, flags) = next, earlier.kind == later.kind else { return nil }
        return .gesture(TrackpadGesture(kind: later.kind, phase: .changed, amount: earlier.amount + later.amount), at: position, flags: flags)
    }
}

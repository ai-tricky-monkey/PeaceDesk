import PeaceDeskCore
import Synchronization

/// 和那台 Mac 说哪一版的话。先说自己最新的；那边更旧，它说的话这边又还听得懂，就跟着它说。
///
/// 两台 Mac 不会同时更新。人在外面时，这边先更新了，也不能把他关在门外。
final class SpokenVersion: Sendable {
    private let supported: ClosedRange<Int>
    private let value: Atomic<Int>

    init(supported: ClosedRange<Int> = SessionProtocol.supported) {
        self.supported = supported
        value = Atomic(supported.upperBound)
    }

    var current: Int { value.load(ordering: .relaxed) }

    /// 那台 Mac 听不懂，说了它自己是哪一版。只会往旧里换，它乱说也不会没完没了。
    /// - Returns: 换成那一版了，可以再连一次。
    func follow(_ host: Int) -> Bool {
        guard supported.contains(host), host < current else { return false }
        value.store(host, ordering: .relaxed)
        return true
    }

    /// 那台 Mac 可能已经更新过了，重新从最新的说起。
    func startOver() { value.store(supported.upperBound, ordering: .relaxed) }
}

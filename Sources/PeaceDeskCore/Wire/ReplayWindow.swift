/// 拒绝重放：同一个编号只认一次，太旧的也不认。
public struct ReplayWindow: Sendable {
    private static let words = 32
    /// 能容忍多大范围的乱序。
    public static let span = UInt64(words * 64)

    private var highest: UInt64?
    private var seen = [UInt64](repeating: 0, count: words)

    public init() {}

    /// 只能在解密通过之后调用，否则伪造的编号会把窗口推走，让真正的包被当成旧包丢掉。
    public mutating func accept(_ counter: UInt64) -> Bool {
        if let highest {
            if counter > highest {
                // 窗口往前走，把新进入范围的位置清零。
                for passed in 1...min(counter - highest, Self.span) { clear(highest &+ passed) }
                self.highest = counter
            } else if highest - counter >= Self.span || isSet(counter) {
                return false
            }
        } else {
            highest = counter
        }
        seen[Int(counter / 64 % UInt64(Self.words))] |= 1 << (counter % 64)
        return true
    }

    private func isSet(_ counter: UInt64) -> Bool { seen[Int(counter / 64 % UInt64(Self.words))] & (1 << (counter % 64)) != 0 }
    private mutating func clear(_ counter: UInt64) { seen[Int(counter / 64 % UInt64(Self.words))] &= ~(1 << (counter % 64)) }
}

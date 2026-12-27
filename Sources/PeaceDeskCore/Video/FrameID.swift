/// 帧编号，会回绕，比较时按最近的一侧算先后。
public struct FrameID: Hashable, Sendable, Codable, CustomStringConvertible {
    public var raw: UInt32
    public init(_ raw: UInt32) { self.raw = raw }

    public var next: FrameID { FrameID(raw &+ 1) }
    public func advanced(by count: Int) -> FrameID { FrameID(raw &+ UInt32(truncatingIfNeeded: count)) }

    /// self 比 other 晚几帧，负数表示更早。
    public func distance(from other: FrameID) -> Int { Int(Int32(bitPattern: raw &- other.raw)) }
    public func isNewer(than other: FrameID) -> Bool { distance(from: other) > 0 }

    public var description: String { "#\(raw)" }
}

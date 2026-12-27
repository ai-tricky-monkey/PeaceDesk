/// 画面停下来之后，要不要把最后一帧再编一遍。
///
/// 会话开头和大幅变化后的头几帧偏糊，桌面静止时系统又不再给新帧，不补就会一直糊着。
/// 实测（1920×1200、10 Mbps）默认码控重复约 28 帧才清楚；低延迟码控头 7 帧几乎不出数据，之后才继续变清楚，
/// 所以只看「连续几帧都很小」会停得太早。
public struct StillPictureRefinement: Sendable {
    private static let atLeast = 30, atMost = 90, settledAfter = 5
    /// 光标闪烁、时钟跳字这类小变化不影响其余画面的清晰度，不用重新补一轮。
    private static let smallFrame = 2_048

    private var repeats = 0
    private var smallInARow = 0

    public init() {}

    public var isSharp: Bool { repeats >= Self.atMost || (repeats >= Self.atLeast && smallInARow >= Self.settledAfter) }

    /// - Parameters:
    ///   - isCoarse: 这一帧特意压低了画质。滚动时它可能只有一两 KB，但不代表已经清楚。
    ///   - isRecovery: 断档后补的帧，照着更早的画面编。那时要是还糊着，几百字节就能让补清楚的画面糊回去。
    public mutating func sent(bytes: Int, isRepeat: Bool, isCoarse: Bool = false, isRecovery: Bool = false) {
        let isSmall = bytes < Self.smallFrame
        if isCoarse || isRecovery || (!isRepeat && !isSmall) {
            repeats = 0
            smallInARow = 0
        } else if !isSharp {
            repeats += 1
            smallInARow = isSmall ? smallInARow + 1 : 0
        }
    }
}

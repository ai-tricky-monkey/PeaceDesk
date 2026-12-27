import CoreGraphics
import Foundation

/// 在这台 Mac 上放大着看：几倍，看的是哪里。那台 Mac 不知道，送来的画面也不变。
public struct PictureZoom: Equatable, Sendable {
    /// 最多放大几倍。
    public static let most = 8.0
    /// 不到这么多就当没放大：看不出大了一点，字却全糊了。
    private static let least = 1.02

    /// 手上放大到几倍了。没到 `least` 的也记着：慢慢放大时每一小步都从 1 算起，就永远放不大。
    private var reach = 1.0
    /// 视图正中对着画面的哪里，0...1，左上角原点。
    private var center = CGPoint(x: 0.5, y: 0.5)

    public init() {}

    /// 比整块放进窗口时大几倍。1 就是没放大。
    public var scale: Double { reach < Self.least ? 1 : reach }

    /// 放大以后整块画面占哪里，整像素，左上角原点，可能伸到目标外面。没放大时和 `PictureRenderer.placement` 一样。
    public func placement(of picture: CGSize, in target: CGSize) -> CGRect {
        let fitted = PictureRenderer.placement(of: picture, in: target)
        guard scale > 1, !fitted.isEmpty else { return fitted }
        func place(_ length: CGFloat, in space: CGFloat, around center: CGFloat) -> (start: CGFloat, length: CGFloat) {
            let length = (length * scale).rounded(), room = space - length
            // 还没有目标大的方向照旧居中；大过去的方向，画面的边不离开目标的边，不露黑边。
            return (room >= 0 ? (room / 2).rounded(.down) : min(0, max(room, (space / 2 - center * length).rounded())), length)
        }
        let (x, width) = place(fitted.width, in: target.width, around: center.x), (y, height) = place(fitted.height, in: target.height, around: center.y)
        return CGRect(x: x, y: y, width: width, height: height)
    }

    /// 再放大这么多倍，小于 1 是缩小。`point` 底下的东西不动。
    /// - Parameter point: 目标里的位置，像素，左上角原点。
    public mutating func magnify(by factor: Double, around point: CGPoint, of picture: CGSize, in target: CGSize) {
        let fitted = PictureRenderer.placement(of: picture, in: target)
        guard factor > 0, factor.isFinite, !fitted.isEmpty else { return }
        // 照没取整的位置算：每一步都取整的话，误差会攒起来，放大几次以后对着的就不是原来那个字了。
        let old = settle(fitted.size, in: target)
        reach = min(Self.most, max(1, reach * factor))
        let new = CGSize(width: fitted.width * scale, height: fitted.height * scale)
        center.x += (point.x - target.width / 2) * (1 / old.width - 1 / new.width)
        center.y += (point.y - target.height / 2) * (1 / old.height - 1 / new.height)
        settle(fitted.size, in: target)
    }

    /// 改看旁边的部分：往右、往下是正数，按像素。到了画面的边就停。
    public mutating func move(by offset: CGSize, of picture: CGSize, in target: CGSize) {
        let fitted = PictureRenderer.placement(of: picture, in: target)
        guard !fitted.isEmpty else { return }
        let size = settle(fitted.size, in: target)
        center.x += offset.width / size.width
        center.y += offset.height / size.height
        settle(fitted.size, in: target)
    }

    /// 不对着画面外面。窗口变过大小以后，原来对着的地方可能也不行了。返回画面放大以后有多大。
    @discardableResult private mutating func settle(_ fitted: CGSize, in target: CGSize) -> CGSize {
        let size = CGSize(width: fitted.width * scale, height: fitted.height * scale)
        func inside(_ center: CGFloat, _ length: CGFloat, _ space: CGFloat) -> CGFloat {
            let half = space / length / 2
            return half >= 0.5 ? 0.5 : min(1 - half, max(half, center))
        }
        center = CGPoint(x: inside(center.x, size.width, target.width), y: inside(center.y, size.height, target.height))
        return size
    }
}

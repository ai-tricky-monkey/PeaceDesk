import AppKit
import PeaceDeskCore
import UniformTypeIdentifiers

@MainActor extension NSCursor {
    /// 正常的光标只有几 KB、几十个点；把系统光标放到最大也远不到这个数。
    private static let maxBytes = 4 << 20, maxPixels = 1024, maxPoints = 512.0

    /// 什么也不画。比 `hide()` 稳妥：后者要和 `unhide()` 配对，漏掉一次，光标在哪都看不见了。
    private static let transparent = NSCursor(image: NSImage(size: NSSize(width: 16, height: 16), flipped: false) { _ in true }, hotSpot: .zero)

    /// 被控机的光标在本机的样子。还没收到，或者收到的东西不对，就用系统箭头。
    static func remote(_ state: CursorState?) -> NSCursor {
        switch state {
        case nil: .arrow
        // 画面里已经有一个了，本机再画就成了两个。
        case .hidden, .drawnInPicture: transparent
        case .shape(let shape): cursor(from: shape) ?? .arrow
        }
    }

    private static func cursor(from shape: CursorShape) -> NSCursor? {
        guard shape.png.count <= maxBytes, (1...maxPoints).contains(shape.width), (1...maxPoints).contains(shape.height),
              let source = CGImageSourceCreateWithData(shape.png as CFData, nil),
              CGImageSourceGetType(source) as String? == UTType.png.identifier,
              // 先看尺寸再解码：几 KB 的 PNG 也能展开成几个 GB。
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, (1...maxPixels).contains(width),
              let height = properties[kCGImagePropertyPixelHeight] as? Int, (1...maxPixels).contains(height),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        // 尺寸按点给，像素更多的位图在视网膜屏上才清楚。
        return NSCursor(image: NSImage(cgImage: image, size: NSSize(width: shape.width, height: shape.height)),
                        hotSpot: NSPoint(x: inside(shape.hotSpotX, shape.width), y: inside(shape.hotSpotY, shape.height)))
    }

    private static func inside(_ value: Double, _ limit: Double) -> Double { value.isFinite ? min(limit, max(0, value)) : 0 }
}

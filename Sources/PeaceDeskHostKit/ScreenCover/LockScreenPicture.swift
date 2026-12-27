import CoreGraphics
import Foundation

/// 锁屏界面画出来了没有。系统说锁上了，比它画出来早一点，那时就撤黑幕，桌面会闪一下。
enum LockScreenPicture {
    struct Window {
        var frame: CGRect
        var alpha: Double
    }

    static var isDrawn: Bool {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32), count: UInt32 = 0
        guard CGGetActiveDisplayList(32, &ids, &count) == .success,
              let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] else { return false }
        return isDrawn(over: ids.prefix(Int(count)).map(CGDisplayBounds), by: windows.compactMap { window in
            guard window[kCGWindowOwnerName as String] as? String == "loginwindow", let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds) else { return nil }
            return Window(frame: frame, alpha: window[kCGWindowAlpha as String] as? Double ?? 0)
        })
    }

    /// 每块屏都有一个整个盖住它的窗口，而且都不再透着底下。
    static func isDrawn(over displays: [CGRect], by windows: [Window]) -> Bool {
        !displays.isEmpty && displays.allSatisfy { display in
            let covering = windows.filter { $0.frame.contains(display) }
            return !covering.isEmpty && covering.allSatisfy { $0.alpha >= 1 }
        }
    }
}

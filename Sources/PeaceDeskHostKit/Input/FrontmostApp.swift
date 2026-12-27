import AppKit

enum FrontmostApp {
    /// 让这个位置上最上面那个窗口的应用到最前面来，返回来了没有。最多等 75 毫秒，不要在主线程上叫。
    ///
    /// 从后面的窗口里也能直接拖出文件，那时它的应用并不在最前面。
    static func bringForward(ownerOfWindowAt point: CGPoint) -> Bool {
        guard let owner = owner(ofWindowAt: point), let app = NSRunningApplication(processIdentifier: owner) else { return false }
        if !app.isActive { app.activate() }
        for _ in 0..<15 where !app.isActive { usleep(5_000) }
        return app.isActive
    }

    private static func owner(ofWindowAt point: CGPoint) -> pid_t? {
        let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
        // 从前往后排好的。桌面图标也在一个窗口里，归访达，在普通窗口下面；正拖着的图标、程序坞和菜单栏都在上面，不看。
        return windows.first { window in
            guard let layer = window[kCGWindowLayer as String] as? Int, layer <= 0, let bounds = window[kCGWindowBounds as String] as? NSDictionary else { return false }
            return CGRect(dictionaryRepresentation: bounds)?.contains(point) ?? false
        }?[kCGWindowOwnerPID as String] as? pid_t
    }
}

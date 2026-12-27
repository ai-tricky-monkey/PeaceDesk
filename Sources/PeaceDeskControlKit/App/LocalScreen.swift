import AppKit
import PeaceDeskCore

/// 这台 Mac 上的一块屏：虚拟屏照它的大小建，帧率不超过它能刷新的。
struct LocalScreen: Equatable {
    var shape = VirtualDisplayShape(width: 1920, height: 1080, scale: 2)
    var maximumFramesPerSecond = 60
    /// 一个窗口里的画面最多能有多大，单位是点。菜单栏、程序坞和标题栏占掉的不算。
    var room = CGSize(width: 1920, height: 1000)
}

extension LocalScreen {
    /// 刘海旁边那一条全屏时用不上，不算在内。
    @MainActor init(_ screen: NSScreen?) {
        self.init()
        guard let screen else { return }
        shape = VirtualDisplayShape(width: Int(screen.frame.width), height: Int(screen.frame.height - screen.safeAreaInsets.top), scale: Int(screen.backingScaleFactor))
        maximumFramesPerSecond = screen.maximumFramesPerSecond
        room = NSWindow.contentRect(forFrameRect: screen.visibleFrame, styleMask: .titled).size
    }
}

extension StreamRequest {
    /// 跟着屏幕走的几项照眼前这块屏填好，再填一遍也不会变。帧率是人自己选的就不动。
    func fitted(to screen: LocalScreen, displays: [DisplayInfo], showing: UInt32?) -> StreamRequest {
        var request = self
        request.localShape = screen.shape
        if virtualDisplay != nil, !followsWindow { request.virtualDisplay = screen.shape }
        // 旧版存下来的没有「自动」这一项，60 是它的默认值，多半没人选过。
        guard isFrameRateAutomatic ?? (framesPerSecond == 60) else { return request }
        request.isFrameRateAutomatic = true
        func usable(_ rate: Double) -> Double { rate.isFinite && rate >= 10 ? min(rate, 120) : 60 }
        let shown = displays.first { $0.id == display } ?? displays.first { $0.id == showing } ?? displays.first(where: \.isMain)
        // 虚拟屏刷新多快，正是照这里要的来建的，不能反过来算它的。还不知道那边是什么屏时，先用上次算出来的。
        let theirs = virtualDisplay != nil || shown?.isVirtual == true ? 120 : usable(shown?.refreshRate ?? Double(framesPerSecond))
        request.framesPerSecond = Int(min(usable(Double(screen.maximumFramesPerSecond)), theirs).rounded())
        return request
    }
}

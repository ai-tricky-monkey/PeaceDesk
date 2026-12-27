import AppKit
import PeaceDeskCore

extension StreamRequest {
    /// 选的是「另建一块，大小跟着窗口变」。
    var followsWindow: Bool { virtualDisplay?.followsWindow == true }
}

extension VirtualDisplayShape {
    /// 画面区这么大时，那台 Mac 的桌面该多大。
    ///
    /// 规矩和那台 Mac 上的 `VirtualDisplayRequest.fitting` 一样：要的就是它给得出的，不会要这个给那个，又重新要一次。
    init(followingWindow area: CGSize, scale: CGFloat) {
        var (width, height, density) = (area.width, area.height, scale >= 1.5 ? 2.0 : 1.0)
        if density == 2 {
            let enlarge = max(1, 800 / max(width, height, 1), 540 / max(min(width, height), 1))
            (width, height) = (width * enlarge, height * enlarge)
        }
        let shrink = min(1, 7_680 / (max(width, height) * density), 4_320 / (min(width, height) * density))
        (width, height) = (width * shrink, height * shrink)
        if density == 1, width * height > 10_240_000 { (width, height, density) = (width / 2, height / 2, 2) }
        func even(_ points: CGFloat, atLeast least: Int) -> Int { max(least, Int(points + 0.01) / 2 * 2) }
        let evenWidth = even(width, atLeast: 640)
        self.init(width: [3_840, 4_096].contains(evenWidth) ? evenWidth - 2 : evenWidth, height: even(height, atLeast: 480), scale: Int(density), followsWindow: true)
    }
}

/// 「另建一块，大小跟着窗口变」：主窗口停稳以后画面区多大，就让那台 Mac 的桌面变成多大，一个像素对一个像素。窗口太小时，那边的桌面照窗口的形状大一些，缩着显示。
///
/// 每换一次大小，那边都要重建一块屏，得一两秒；每一种没见过的大小，那边的系统还会多留一个小文件。所以拖着的时候、动画的半路上都不要，连着变只要最后一次。
@MainActor final class DesktopSizeFollower: NSObject {
    /// 要问系统的事。测试时换成替身。
    @MainActor struct System {
        /// 这么久没再变，才算停稳。
        var settling = Duration.milliseconds(300)
        var isButtonDown: () -> Bool = { NSEvent.pressedMouseButtons != 0 }
        /// 窗口所在的那块屏。进了全屏，画面区正好这么大。
        var localScreen: (NSWindow) -> LocalScreen = { LocalScreen($0.screen ?? .main) }
    }

    private let window: NSWindow
    private let picture: NSView
    private let model: RemoteSessionModel
    private let layout: RemoteWindowLayout
    private let system: System
    private var settling: Task<Void, Never>?
    /// 大小是人拖出来的，松手后要收一收。
    private var isDragged = false
    /// 开始拖窗口边时它在哪，看得出拖的是哪条边。拖文件面板的分隔线时没有。
    private var dragStart: NSRect?

    /// - Parameter picture: 显示画面的视图，正好占着画面区。
    init(window: NSWindow, picture: NSView, model: RemoteSessionModel, layout: RemoteWindowLayout, system: System) {
        (self.window, self.picture, self.model, self.layout, self.system) = (window, picture, model, layout, system)
        super.init()
        func watch(_ name: Notification.Name, _ object: AnyObject, _ selector: Selector) { NotificationCenter.default.addObserver(self, selector: selector, name: name, object: object) }
        watch(NSView.frameDidChangeNotification, picture, #selector(pictureResized))
        watch(NSWindow.willStartLiveResizeNotification, window, #selector(edgeDragBegan))
        watch(NSWindow.didEndLiveResizeNotification, window, #selector(waitUntilSettled))
        // 挪到倍率不同的屏上；最小化时换过屏，放出来再看一次。
        watch(NSWindow.didChangeBackingPropertiesNotification, window, #selector(waitUntilSettled))
        watch(NSWindow.didDeminiaturizeNotification, window, #selector(waitUntilSettled))
    }

    /// 窗口现在这么大，那台 Mac 的桌面该多大。
    var desktopShape: VirtualDisplayShape {
        // 马上要进全屏，或者只是临时出来一下。照窗口现在的大小要，进去又得换一次。
        guard layout.needsFullScreen else { return VirtualDisplayShape(followingWindow: picture.bounds.size, scale: window.backingScaleFactor) }
        let screen = system.localScreen(window).shape
        return VirtualDisplayShape(followingWindow: CGSize(width: screen.width, height: screen.height), scale: CGFloat(screen.scale))
    }

    /// 让那台 Mac 的桌面和窗口一样大。已经一样大，或者窗口正在变，就什么都不做。
    func matchDesktopToWindow() {
        let wasDragged = isDragged, start = dragStart
        (isDragged, dragStart) = (false, nil)
        guard model.request.followsWindow, !model.isMini, !window.isMiniaturized, !layout.isChanging else { return }
        // 从全屏里临时出来，文件面板还开着：再进去时画面区比整块屏窄，窄多少要进去了才知道。照整块屏要，进去又得换一次。
        guard !layout.needsFullScreen || !model.files.isShown else { return }
        window.layoutIfNeeded()
        if wasDragged, !model.isFullScreen { alignWindow(draggedFrom: start) }
        let shape = desktopShape
        if model.request.virtualDisplay != shape { model.request.virtualDisplay = shape }
    }

    // MARK: 等窗口停稳

    @objc private func pictureResized() {
        // 分屏、双击标题栏、进出全屏是系统摆的，不去动它。松手前最后那一下，手已经抬起来了。
        if system.isButtonDown() { isDragged = true } else if !window.inLiveResize { isDragged = false }
        waitUntilSettled()
    }

    @objc private func edgeDragBegan() { dragStart = window.frame }

    @objc private func waitUntilSettled() {
        guard model.request.followsWindow else { return }
        settling?.cancel()
        settling = Task { [weak self, time = system.settling] in
            repeat { try? await Task.sleep(for: time) } while !Task.isCancelled && self?.isMoving == true
            if !Task.isCancelled { self?.matchDesktopToWindow() }
        }
    }

    private var isMoving: Bool { system.isButtonDown() || window.inLiveResize || layout.isChanging }

    // MARK: 收到 8 的倍数

    private func alignWindow(draggedFrom start: NSRect?) {
        let frame = Self.aligned(window.frame, picture: picture.bounds.size, draggedFrom: start, within: layout.usableArea)
        guard frame != window.frame else { return }
        window.setFrame(frame, display: true)
        window.layoutIfNeeded()
    }

    /// 画面的宽高收到最近的 8 的倍数，窗口最多挪 4 点。那边见过的大小少一些，系统多留的小文件就少一些。
    /// - Parameter area: 屏幕上能放窗口的地方。
    static func aligned(_ frame: NSRect, picture: NSSize, draggedFrom start: NSRect?, within area: NSRect) -> NSRect {
        // 有一个方向撑满的，多半是系统分屏摆的（四周会留一条窄边），收了就和旁边的窗口对不齐。
        func fills(_ before: CGFloat, _ after: CGFloat) -> Bool { [before, after].allSatisfy { (0...10).contains($0) } }
        guard !fills(frame.minX - area.minX, area.maxX - frame.maxX), !fills(frame.minY - area.minY, area.maxY - frame.maxY) else { return frame }
        /// 一个方向上收一次。挪的是人刚拖的那条边，对面那条不动；原来在屏幕里的，不能推出去。
        func align(_ low: CGFloat, _ high: CGFloat, picture length: CGFloat, keepsHigh: Bool, in least: CGFloat, _ most: CGFloat) -> (start: CGFloat, length: CGFloat) {
            let whole = high - low + (length / 8).rounded() * 8 - length
            var start = keepsHigh ? high - whole : low
            if high <= most { start = min(start, most - whole) }
            if low >= least { start = max(start, least) }
            return (start, whole)
        }
        let isLeftDragged = start.map { $0.maxX == frame.maxX && $0.minX != frame.minX } ?? false, isTopDragged = start.map { $0.minY == frame.minY && $0.maxY != frame.maxY } ?? false
        let x = align(frame.minX, frame.maxX, picture: picture.width, keepsHigh: isLeftDragged, in: area.minX, area.maxX)
        let y = align(frame.minY, frame.maxY, picture: picture.height, keepsHigh: !isTopDragged, in: area.minY, area.maxY)
        return NSRect(x: x.start, y: y.start, width: x.length, height: y.length)
    }
}

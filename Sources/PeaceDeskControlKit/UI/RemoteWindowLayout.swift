import AppKit
import PeaceDeskCore
import PeaceDeskLink

/// 远程窗口多大、放在哪、是不是全屏或者小窗。大窗口和小窗各记各的位置。
@MainActor final class RemoteWindowLayout {
    /// 要系统做的事，和记在这台 Mac 上的东西。测试时换成替身：没显示过的窗口进不了全屏。
    @MainActor struct System {
        var toggleFullScreen: (NSWindow) -> Void = { $0.toggleFullScreen(nil) }
        var miniaturize: (NSWindow) -> Void = { $0.miniaturize(nil) }
        var hideApplication: () -> Void = { NSApp.hide(nil) }
        var isFocused: (NSWindow) -> Bool = { $0.isKeyWindow }
        /// 每块屏上能放窗口的地方，窗口所在的那块在最前。
        var usableAreas: (NSWindow) -> [NSRect] = { window in ([window.screen ?? .main].compactMap(\.self) + NSScreen.screens).map(\.visibleFrame) }
        var reducesMotion: () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
        /// 上次连这台 Mac 时是不是全屏。
        var wasFullScreen: (DeviceID) -> Bool = { UserDefaults.standard.bool(forKey: "PeaceDeskFullScreen-\($0)") }
        var rememberFullScreen: (DeviceID, Bool) -> Void = { UserDefaults.standard.set($1, forKey: "PeaceDeskFullScreen-\($0)") }
        /// 小窗上次放在哪。
        var miniPlace: (DeviceID) -> NSRect? = { UserDefaults.standard.string(forKey: "PeaceDeskMini-\($0)").map(NSRectFromString) }
        var rememberMiniPlace: (DeviceID, NSRect) -> Void = { UserDefaults.standard.set(NSStringFromRect($1), forKey: "PeaceDeskMini-\($0)") }
    }

    static let smallest = NSSize(width: 640, height: 420)

    private let window: NSWindow
    private let model: RemoteSessionModel
    private let bar: FullScreenBar
    private let system: System
    /// 变成小窗、变回来的那一刻，窗口里的东西要跟着收放。
    private let onMiniChange: () -> Void
    private let ordinaryBehavior: NSWindow.CollectionBehavior
    private var followers: [ModelFollower] = []

    /// 系统照这个名字记大窗口的位置。
    private var placeName: String { "PeaceDeskRemote-\(model.id)" }
    /// 大小和位置已经定过：以前记着的，或者这次替人挑好了。
    private var isPlaced: Bool
    /// 头一次打开时窗口原来的样子。和它对不上，就是人已经动过了。
    private var untouched: NSRect?
    /// 全屏和小窗时，大窗口原来在哪。
    private var ordinary: NSRect?
    /// 正要换到哪里去。半路上的位置都不算数。
    private var destination: NSRect?
    private var isChangingFullScreen = false
    /// 该在全屏里，等画面有了、窗口也在最前面就进去：上次就是全屏，或者为了小窗、最小化、藏起来临时出来的。
    private(set) var needsFullScreen: Bool
    /// 出了全屏接着做什么。
    private var afterFullScreen: (() -> Void)?
    private var isClosed = false

    init(window: NSWindow, model: RemoteSessionModel, bar: FullScreenBar, system: System, onMiniChange: @escaping () -> Void) {
        (self.window, self.model, self.bar, self.system, self.onMiniChange) = (window, model, bar, system, onMiniChange)
        ordinaryBehavior = window.collectionBehavior
        needsFullScreen = system.wasFullScreen(model.id)
        isPlaced = window.setFrameUsingName("PeaceDeskRemote-\(model.id)")
        if isPlaced { window.setFrameAutosaveName(placeName) }
    }

    /// 跟着模型变。
    func follow() {
        followers = [ModelFollower { [weak self] in self?.followPicture() }, ModelFollower { [weak self] in if self?.model.hasPicture == true { self?.enterFullScreenIfNeeded() } },
                     ModelFollower { [weak self] in if let self { self.bar.isIdle = !self.model.isControlling } }]
    }

    /// 窗口到了屏幕上。
    func windowShown() {
        guard !isPlaced, untouched == nil else { return }
        untouched = window.frame
        placeFirstTime()
    }

    func focusChanged() {
        enterFullScreenIfNeeded()
        bar.check()
    }

    /// 小窗是人拖着放的，挪一次记一次。大窗口的由系统记。
    func windowMoved() { if model.isMini, destination == nil { system.rememberMiniPlace(model.id, window.frame) } }

    func windowClosed() {
        isClosed = true
        followers = []
        bar.stop()
        // 同一台 Mac 马上又连上时，新的窗口要接着用这个名字。
        window.setFrameAutosaveName("")
    }

    // MARK: 大窗口

    /// 窗口所在的屏上能放窗口的地方。合上盖子、换显示器的那一刻可能一块屏都没有。
    var usableArea: NSRect { system.usableAreas(window).first ?? window.frame }

    /// 正在看的那块屏，宽是高的几倍。
    private var pictureRatio: Double? {
        // 太离谱的当成还不知道：窗口会细成一条。
        model.shownScreen.flatMap { $0.width > 0 && $0.height > 0 ? Double($0.width) / Double($0.height) : nil }.flatMap { (0.2...5).contains($0) ? $0 : nil }
    }

    /// 正在进出全屏，或者正在变成小窗、变回来。
    var isChanging: Bool { isChangingFullScreen || destination != nil }

    private var isOrdinary: Bool { !model.isFullScreen && !model.isMini && !isChanging }

    private func followPicture() {
        // 先读一遍，以后变了才会再来。
        guard pictureRatio != nil else { return }
        placeFirstTime()
        fitMini()
    }

    /// 头一次打开：照那块屏的形状，放到能用的地方的八成。人已经动过就留着他的。
    private func placeFirstTime() {
        // 那边的桌面跟着窗口变时不等：等它有了形状再摆，那边又得照新的大小重建一次。
        guard !isPlaced, let untouched, pictureRatio != nil || model.request.followsWindow, isOrdinary else { return }
        isPlaced = true
        if window.frame == untouched { window.setFrame(firstPlace, display: true) }
        rememberPlace()
    }

    /// 从现在的位置记起。先存一次：换上名字时系统不存，窗口不再动的话，下次用的还是以前那个位置。
    private func rememberPlace() {
        window.saveFrame(usingName: placeName)
        window.setFrameAutosaveName(placeName)
    }

    private var firstPlace: NSRect {
        let ratio = pictureRatio ?? 16 / 9, area = usableArea, most = NSSize(width: area.width * 0.8, height: area.height * 0.8 - barsHeight)
        let width = max(Self.smallest.width, min(most.width, most.height * ratio).rounded()), height = max(Self.smallest.height, min(most.height, width / ratio).rounded())
        return NSRect(x: (area.midX - width / 2).rounded(), y: (area.midY - (height + barsHeight) / 2).rounded(), width: width, height: height + barsHeight)
    }

    /// 标题栏和工具栏。
    private var barsHeight: CGFloat { window.frame.height - (window.contentView?.frame.height ?? 0) }

    /// 接上大窗口：回到原来的位置，接着记。
    private func restoreOrdinary() {
        window.toolbar?.isVisible = true
        // 全屏的时候，它原来在的那块屏可能拔掉了。
        if let ordinary { window.setFrame(isReachable(ordinary) ? ordinary : firstPlace, display: true) }
        ordinary = nil
        if isPlaced { rememberPlace() } else { placeFirstTime() }
    }

    /// 露在外面的够不够看见、够不够抓住。那块屏可能已经拔掉了。
    private func isReachable(_ frame: NSRect) -> Bool {
        system.usableAreas(window).contains {
            let visible = $0.intersection(frame)
            return visible.width >= 100 && visible.height >= 60
        }
    }

    // MARK: 全屏

    func toggleFullScreen() {
        guard !isChangingFullScreen else { return }
        // 人自己要进要出，上次没做成的不再接着做。
        afterFullScreen = nil
        guard model.isMini else { return system.toggleFullScreen(window) }
        needsFullScreen = true
        leaveMini()
    }

    private func enterFullScreenIfNeeded() {
        guard needsFullScreen, model.hasPicture, isOrdinary, system.isFocused(window) else { return }
        needsFullScreen = false
        system.toggleFullScreen(window)
    }

    func willEnterFullScreen() {
        (isChangingFullScreen, needsFullScreen) = (true, false)
        ordinary = destination ?? window.frame
        destination = nil
        // 藏掉工具栏，窗口会变矮，那不是人摆的。
        window.setFrameAutosaveName("")
        window.toolbar?.isVisible = false
    }

    func didEnterFullScreen() {
        isChangingFullScreen = false
        model.isFullScreen = true
        system.rememberFullScreen(model.id, true)
        bar.start()
    }

    func didFailToEnterFullScreen() {
        isChangingFullScreen = false
        restoreOrdinary()
    }

    func willExitFullScreen() {
        isChangingFullScreen = true
        bar.stop()
        window.toolbar?.isVisible = true
    }

    func didExitFullScreen() {
        (isChangingFullScreen, model.isFullScreen) = (false, false)
        // 关着窗口出来的，不是人不要全屏了。
        guard !isClosed else { return }
        restoreOrdinary()
        guard let next = afterFullScreen else { return system.rememberFullScreen(model.id, false) }
        (afterFullScreen, needsFullScreen) = (nil, true)
        next()
    }

    func didFailToExitFullScreen() {
        (isChangingFullScreen, afterFullScreen) = (false, nil)
        window.toolbar?.isVisible = false
        bar.start()
    }

    /// 有些事在全屏里做不了，先出来再做，以后再回去。
    private func leaveFullScreen(then next: @escaping () -> Void) {
        guard !isChangingFullScreen else { return }
        guard model.isFullScreen else { return next() }
        afterFullScreen = next
        system.toggleFullScreen(window)
    }

    func miniaturize() { leaveFullScreen { [weak self] in if let self { system.miniaturize(window) } } }

    /// 藏起所有 PeaceDesk 窗口。
    func hideApplication() { leaveFullScreen { [system] in system.hideApplication() } }

    // MARK: 小窗

    func toggleMini() {
        if model.isMini { leaveMini() } else if model.hasPicture { leaveFullScreen { [weak self] in self?.enterMini() } }
    }

    private func enterMini() {
        // 出全屏要一会儿，画面可能刚好没了。
        guard model.hasPicture, !model.isMini else { return }
        ordinary = destination ?? window.frame
        window.setFrameAutosaveName("")
        // 从这里到停稳，窗口的动静都不是人拖的。
        destination = window.frame
        model.isMini = true
        onMiniChange()
        window.toolbar?.isVisible = false
        window.level = .floating
        // 切到哪个桌面都跟着，别的应用全屏时也盖在上面。
        window.collectionBehavior = [.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary]
        window.contentMinSize = NSSize(width: 340, height: 100)
        let place = miniPlace
        lockShape(like: place)
        move(to: place)
    }

    private func leaveMini() {
        destination = window.frame
        window.level = .normal
        window.collectionBehavior = ordinaryBehavior
        // 不再锁着形状。
        window.contentResizeIncrements = NSSize(width: 1, height: 1)
        window.toolbar?.isVisible = true
        let place = ordinary.flatMap { isReachable($0) ? $0 : nil } ?? firstPlace
        ordinary = place
        move(to: place) { [weak self] in
            guard let self else { return }
            // 到了才算大窗口：文件面板这时打开才放得下，早了会把半路上的窗口撑宽。
            model.isMini = false
            onMiniChange()
            window.contentMinSize = Self.smallest
            restoreOrdinary()
            enterFullScreenIfNeeded()
        }
    }

    /// 人上次放的地方，没有就在右下角。高度总照现在看的这块屏来。
    private var miniPlace: NSRect {
        let corner = usableArea
        if let last = system.miniPlace(model.id), last.width >= 340 {
            let frame = NSRect(origin: last.origin, size: miniSize(width: min(last.width, corner.width)))
            if isReachable(frame) { return frame }
        }
        // 竖着的屏照 480 宽会高过整块屏幕。
        let size = miniSize(width: (pictureRatio ?? 1) < 1 ? 340 : 480)
        return NSRect(x: corner.maxX - size.width - 16, y: corner.minY + 16, width: size.width, height: size.height)
    }

    /// 连同标题栏。
    private func miniSize(width: CGFloat) -> NSSize { NSSize(width: width, height: (width / (pictureRatio ?? 16 / 9)).rounded() + barsHeight) }

    /// 人拖边的时候画面不变形。
    private func lockShape(like frame: NSRect) { window.contentAspectRatio = NSSize(width: frame.width, height: frame.height - barsHeight) }

    /// 换看另一块屏、那边改了分辨率，小窗的形状也跟着变。
    private func fitMini() {
        guard model.isMini, destination == nil else { return }
        let place = NSRect(origin: window.frame.origin, size: miniSize(width: window.frame.width))
        guard place != window.frame else { return }
        lockShape(like: place)
        window.setFrame(place, display: true)
    }

    /// 用系统的窗口动画换过去。
    private func move(to frame: NSRect, then arrive: @escaping @MainActor () -> Void = {}) {
        destination = frame
        let finish: @MainActor () -> Void = { [weak self] in
            // 半路上又要去别的地方，由后来的那次收尾。
            guard let self, !isClosed, destination == frame else { return }
            window.setFrame(frame, display: true)
            destination = nil
            arrive()
        }
        guard window.isVisible, !system.reducesMotion() else { return finish() }
        NSAnimationContext.runAnimationGroup({ [window] context in
            context.duration = 0.25
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            window.animator().setFrame(frame, display: true)
        }, completionHandler: { MainActor.assumeIsolated(finish) })
    }
}

/// 小窗时盖在画面上：拖着它能挪窗口，双击回到大窗口，双指捏合是放大了看。点击到这里为止，画面收不到，也就不会开始控制。
final class MiniCover: NSView {
    var magnifier: PictureMagnifier?
    private let leave: () -> Void

    init(leave: @escaping () -> Void) {
        self.leave = leave
        super.init(frame: .zero)
        autoresizingMask = [.width, .height]
        toolTip = String(localized: "双击回到原来的大小")
        // 小窗多半不是最前面的窗口，也要知道鼠标到了边上。
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    /// 小窗多半在别的应用上面，双击的第一下也要算。
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { if event.clickCount == 2 { leave() } else { window?.performDrag(with: event) } }
    override func magnify(with event: NSEvent) { magnifier?.pinch(event) }
    override func scrollWheel(with event: NSEvent) { _ = magnifier?.takes(event, isHoldingPrefix: PeaceDeskShortcut.holdsPrefix(ModifierFlags(rawValue: UInt32(truncatingIfNeeded: event.modifierFlags.rawValue)))) }
    override func mouseMoved(with event: NSEvent) { magnifier?.pointerMoved(to: event.locationInWindow) }
    override func mouseExited(with event: NSEvent) { magnifier?.pointerLeft() }
}

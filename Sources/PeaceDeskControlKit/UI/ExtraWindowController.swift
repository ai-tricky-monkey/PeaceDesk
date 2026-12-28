import AppKit
import PeaceDeskCore

/// 显示那台 Mac 的窗口。在它里面控制时，主菜单不能抢按键。
@MainActor protocol ControllingWindow {
    /// 连着的那台 Mac。
    var model: RemoteSessionModel { get }
    var isControlling: Bool { get }
    var isAboutToControl: Bool { get }
    var hasJustLostConnection: Bool { get }
    func perform(_ shortcut: PeaceDeskShortcut)
}

extension RemoteWindowController: ControllingWindow {}

/// 那台 Mac 另一块屏的窗口：只有画面。工具栏、卡片和提示都在主窗口里。
@MainActor final class ExtraWindowController: NSWindowController, NSWindowDelegate, NSMenuItemValidation, ControllingWindow {
    var onClose: () -> Void = {}
    /// 最小化了，或者又回来了。
    var onMinimize: () -> Void = {}
    /// 归主窗口管的快捷键。
    var onShortcut: (PeaceDeskShortcut) -> Void = { _ in }
    /// 菜单里的这几样能不能点、打不打勾，也由主窗口说。
    var canPerform: (NSMenuItem) -> Bool = { _ in true }
    /// 见 `ExtraScreens.copyPicture`。
    var copyPicture: (ReceivedPicture?, @escaping @MainActor (String) -> Void) -> Void = { _, _ in }

    let screen: ExtraScreen
    let model: RemoteSessionModel
    private let shade = Shade()
    /// 人正看着这个窗口，拷好了没有、声音开没开，要在这里说。
    private let tip: PassingTip
    private let waiting: WaitingForPicture
    private var followers: [ModelFollower] = []
    private var isClosing = false
    /// 出了全屏接着藏起来。
    private var hidesAfterFullScreen = false

    init(screen: ExtraScreen, model: RemoteSessionModel) {
        (self.screen, self.model) = (screen, model)
        let stage = NSView(frame: NSRect(x: 0, y: 0, width: 960, height: 600))
        stage.wantsLayer = true
        stage.layer?.backgroundColor = .black
        for view in [screen.screen, shade] {
            view.frame = stage.bounds
            view.autoresizingMask = [.width, .height]
            stage.addSubview(view)
        }
        tip = PassingTip(on: stage)
        waiting = WaitingForPicture(for: screen)
        let window = NSWindow(contentRect: stage.frame, styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: true)
        window.contentView = stage
        window.contentMinSize = NSSize(width: 320, height: 200)
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.tabbingMode = .disallowed
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        super.init(window: window)
        window.delegate = self
        // 错开摆放会把记住的位置挪走。
        shouldCascadeWindows = false
        screen.screen.onShortcut = { [weak self] in self?.perform($0) }
        followers = [ModelFollower { [weak self] in self?.showTitle() }, ModelFollower { [weak self] in self?.showShade() }]
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    /// 上次摆在哪就放哪。头一次放在别的窗口旁边，有第二块屏就放过去。
    /// - Parameters:
    ///   - picture: 那块屏多大。
    ///   - size: 给一个应用的，画面不放大也不缩小，就开这么大。
    ///   - windows: 已经开着的窗口，主窗口在最前。
    func place(for picture: CGSize, at size: CGSize? = nil, beside windows: [NSWindow]) {
        guard let window else { return }
        // 按屏幕的名字记：它的编号重新插一次线就会变。
        let name = "PeaceDeskScreen-\(model.id)-\(screen.name.asLabel)", home = windows.first?.screen ?? .main
        let areas = ([home].compactMap(\.self) + NSScreen.screens.filter { $0 != home }).map(\.visibleFrame)
        // 缩在程序坞里的、在自己桌面上全屏的，都挡不着。
        let inTheWay = windows.filter { !$0.isMiniaturized && !$0.styleMask.contains(.fullScreen) }.map(\.frame), titleBar = window.frame.height - window.contentLayoutRect.height
        // 同一个应用的两个窗口名字一样，后来的不能正好盖在前一个上面。
        let isNameFree = !windows.contains { $0.windowController?.windowFrameAutosaveName == name }
        if !(isNameFree && window.setFrameUsingName(name)), let frame = FirstPlace.frame(for: picture, titleBar: titleBar, beside: inTheWay, in: areas) {
            window.setFrame(frame, display: false)
        }
        // 控制器接手窗口时会把窗口自己记的名字清掉，所以交给控制器来记。
        if isNameFree { windowFrameAutosaveName = name }
        // 交给它的时候，系统又会照记住的摆一次，所以大小最后定。
        if let size { window.setFrame(FirstPlace.frame(of: CGSize(width: size.width, height: size.height + titleBar), from: window.frame, in: areas), display: false) }
    }

    var isMinimized: Bool { window?.isMiniaturized == true }

    override func showWindow(_ sender: Any?) {
        if isMinimized { window?.deminiaturize(sender) }
        super.showWindow(sender)
    }

    // MARK: 跟着画面变

    private func showTitle() {
        window?.title = "\(screen.name.asLabel) — \(model.hostName.asLabel)"
        window?.subtitle = subtitle
    }

    private var subtitle: String {
        // 等人按指纹时不会自己连回来，按钮只在主窗口的卡片上。
        if case .reconnecting = model.phase { return model.waitsForOwner ? String(localized: "要再按一次指纹，按钮在主窗口里") : String(localized: "正在重连") }
        return switch screen.picture {
        // 在等哪块屏，正中写着。
        case .waiting: ""
        case .stale: String(localized: "正在等画面")
        case .live where !screen.isControlling && window?.isKeyWindow == true: String(localized: "点一下画面继续")
        // 密码框只在那台 Mac 的主屏上，这里只剩一张壁纸，看不出是锁着。键盘在别处时不叫人输，密码会打进眼前的应用里。
        case .live: model.screen == .locked && !model.isScreenOff && !model.problems.contains(.accessibilityDenied) ? screen.isControlling ? String(localized: "已锁屏，直接输密码") : String(localized: "已锁屏") : ""
        }
    }

    private func showShade() { shade.isShown = screen.picture == .stale }

    // MARK: 快捷键和主菜单

    var isControlling: Bool { screen.isControlling }
    var isAboutToControl: Bool { screen.screen.isAboutToControl }
    /// 和主窗口一样，断线后的头一秒，手上还没停下的 ⌘W 不能算在本机头上。
    var hasJustLostConnection: Bool { if case .reconnecting(let since) = model.phase { Date.now.timeIntervalSince(since) < 1 } else { false } }

    /// 除了收回键盘、拷画面、声音、放大的画面和全屏，都是主窗口的事。
    func perform(_ shortcut: PeaceDeskShortcut) {
        switch shortcut {
        case .releaseKeyboard: screen.screen.isControlling = false
        case .copyPicture: copyPicture(currentPicture) { [weak tip] in tip?.say($0) }
        case .toggleSound: model.toggleSound().map(tip.say)
        case .showWholePicture: screen.screen.magnifier?.showWhole()
        case .toggleFullScreen: window?.toggleFullScreen(nil)
        // 全屏的窗口藏不起来，和主窗口一样先出来再藏。
        case .hideApplication where window?.styleMask.contains(.fullScreen) == true:
            guard !hidesAfterFullScreen else { return }
            hidesAfterFullScreen = true
            window?.toggleFullScreen(nil)
        default: onShortcut(shortcut)
        }
    }

    private var currentPicture: ReceivedPicture? { model.isScreenOff ? nil : screen.currentPicture }

    @objc func performShortcut(_ item: NSMenuItem) { (item.representedObject as? PeaceDeskShortcut).map(perform) }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.representedObject as? PeaceDeskShortcut {
        case .releaseKeyboard: isControlling
        case .copyPicture: currentPicture != nil
        case .showWholePicture: screen.screen.magnifier?.isMagnified == true
        default: canPerform(item)
        }
    }

    // MARK: NSWindowDelegate

    func windowDidBecomeKey(_ notification: Notification) { showTitle() }
    func windowDidResignKey(_ notification: Notification) { showTitle() }
    func windowDidMiniaturize(_ notification: Notification) { onMinimize() }
    func windowDidDeminiaturize(_ notification: Notification) { onMinimize() }
    func windowDidFailToExitFullScreen(_ window: NSWindow) { hidesAfterFullScreen = false }

    func windowDidExitFullScreen(_ notification: Notification) {
        guard hidesAfterFullScreen else { return }
        hidesAfterFullScreen = false
        onShortcut(.hideApplication)
    }

    func windowWillClose(_ notification: Notification) {
        // `onClose` 里会再关一次窗口，系统又会问到这里。
        guard !isClosing else { return }
        isClosing = true
        // 关着的窗口还会留一会儿，马上又打开的那个要接着用这个名字。
        windowFrameAutosaveName = ""
        onClose()
    }

    /// 主窗口全屏时菜单栏完全不出来，这里要留着：没有自己的工具条，用鼠标退出全屏只能靠它。
    func window(_ window: NSWindow, willUseFullScreenPresentationOptions proposedOptions: NSApplication.PresentationOptions) -> NSApplication.PresentationOptions {
        [.fullScreen, .autoHideToolbar, .autoHideMenuBar, .hideDock]
    }
}

/// 旧画面压暗，说明它不是现在的。平时整层拿掉：画面上多盖一层，系统就不能把它直接送上屏幕，会多出延迟。
private final class Shade: NSView {
    var isShown = false { didSet { if isShown != oldValue { fade() } } }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = CGColor(gray: 0, alpha: 0.55)
        (alphaValue, isHidden) = (0, true)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    /// 点击照样归画面。
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private func fade() {
        let target = isShown ? 1.0 : 0.0
        isHidden = false
        NSAnimationContext.runAnimationGroup { context in
            context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : isShown ? 0.2 : 0.15
            animator().alphaValue = target
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated { if let self, !self.isShown { self.isHidden = true } }
        }
    }
}

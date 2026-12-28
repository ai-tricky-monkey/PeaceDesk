import AppKit
import PeaceDeskCore
import PeaceDeskShare
import SwiftUI

/// 远程窗口：画面铺满，各种说明盖在上面，右边能拉出文件面板。
@MainActor public final class RemoteWindowController: NSWindowController, NSWindowDelegate, NSMenuItemValidation {
    /// 窗口关了。应用在这里放掉会话和这个对象。
    public var onClose: @MainActor () -> Void = {}
    /// 会话自己打不开「本地网络」的设置页，要应用帮忙。没给就不显示那个按钮。
    public var openLocalNetworkSettings: (@MainActor () -> Void)? {
        get { state.openLocalNetworkSettings }
        set { state.openLocalNetworkSettings = newValue }
    }
    /// 要重新配对时，把「我的 Mac」带到前面。没给就不显示那个按钮。
    public var showDevices: (@MainActor () -> Void)? {
        get { state.showDevices }
        set { state.showDevices = newValue }
    }
    /// 用浏览器打开官网。没给就不显示那个按钮。
    public var openWebPage: (@MainActor (WebPage) -> Void)? {
        get { state.openWebPage }
        set { state.openWebPage = newValue }
    }

    /// 要问人、要系统做的事。测试时换成替身。
    @MainActor struct System {
        /// 还有文件没传完，关不关。
        var askAboutTransfers: @MainActor (_ window: NSWindow, _ unfinished: UnfinishedFiles, _ answer: @escaping @MainActor (TransferChoice) -> Void) -> Void = RemoteWindowController.askAboutTransfers
        /// 从画面顶上正中放下来。全屏时那里可能有胶囊，让开它。
        var showPopover: @MainActor (NSPopover, _ stage: NSView) -> Void = { $0.show(relativeTo: NSRect(x: $1.bounds.midX - 1, y: $1.bounds.maxY - 48, width: 2, height: 48), of: $1, preferredEdge: .minY) }
        var layout = RemoteWindowLayout.System()
        var bar = FullScreenBar.System()
        var desktopSize = DesktopSizeFollower.System()
    }

    enum TransferChoice: CaseIterable { case minimize, disconnect, cancel }

    let model: RemoteSessionModel
    private let screenView: NSView
    private let system: System
    let state = RemoteWindowState()
    private let overlay: RemoteOverlayView
    private let filePanel: NSSplitViewItem
    private let toolbar: RemoteToolbar
    /// 大小、位置、全屏和小窗。
    private var layout: RemoteWindowLayout!
    private var desktopSize: DesktopSizeFollower!
    private lazy var miniCover = MiniCover { [weak self] in self?.layout.toggleMini() }
    private let popover = NSPopover()
    private let noticeLifetime: (String) -> Duration
    private var fading: Task<Void, Never>?
    private var followers: [ModelFollower] = []
    private var collapsing: NSKeyValueObservation?
    /// 画面还在不在，只在它变的那一刻换键盘归谁。
    private var hasPicture: Bool?
    private var needsHomeFolder = false
    /// 拖着文件停在画面的哪里。不在画面上、那台 Mac 说不出那里是哪个文件夹，都是 nil。
    private var aimed: DropPoint?
    private var isClosing = false

    /// - Parameter screenView: 显示画面、收键鼠的视图，铺满内容区。
    public convenience init(model: RemoteSessionModel, screenView: NSView) { self.init(model: model, screenView: screenView, noticeLifetime: Self.timeToRead) }

    /// 短的留 4 秒。长的要照着去做事，按一秒读 7 个字留。
    static func timeToRead(_ notice: String) -> Duration { .seconds(max(4, notice.count / 7)) }

    init(model: RemoteSessionModel, screenView: NSView, noticeLifetime: @escaping (String) -> Duration, system: System = System()) {
        self.model = model
        self.screenView = screenView
        self.system = system
        self.noticeLifetime = noticeLifetime
        state.magnifier = (screenView as? RemoteScreenView)?.magnifier
        overlay = RemoteOverlayView(rootView: RemoteOverlay(model: model, window: state, areas: ClickableAreas()))
        toolbar = RemoteToolbar(model: model, window: state)

        let stage = NSViewController()
        stage.view = NSView(frame: NSRect(x: 0, y: 0, width: 1120, height: 700))
        stage.view.wantsLayer = true
        stage.view.layer?.backgroundColor = .black
        for view in [screenView, overlay] {
            view.frame = stage.view.bounds
            view.autoresizingMask = [.width, .height]
            stage.view.addSubview(view)
        }
        let picture = NSSplitViewItem(viewController: stage)
        picture.minimumThickness = 340
        let files = NSHostingController(rootView: FilePanel(model: model))
        // 面板从宽度 0 展开，那一刻文字挤成一竖条，不关掉这个就会按那个高度把窗口撑大。
        files.sizingOptions = []
        // 不用系统的「检查器」：它按紧贴窗口右上角来画圆角，这里上面还隔着工具栏。
        filePanel = NSSplitViewItem(viewController: files)
        filePanel.minimumThickness = 280
        filePanel.maximumThickness = 460
        // 窗口变大时，多出来的给画面。
        filePanel.holdingPriority = .defaultLow + 1
        filePanel.canCollapse = true
        filePanel.isCollapsed = true

        let root = DropAreaController()
        root.split.splitViewItems = [picture, filePanel]
        // 不用 fullSizeContentView：那样工具栏会盖住画面顶上的一条，正好是那台 Mac 的菜单栏。
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1120, height: 700), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: true)
        window.contentViewController = root
        window.toolbarStyle = .unified
        window.toolbar = toolbar.toolbar
        // 名字相同的工具栏，新的会照着旧的来：另一个窗口正在全屏、藏着工具栏时，这一个也会没有。
        toolbar.toolbar.isVisible = true
        // 装上工具栏时系统会把内容撑高一截，所以大小在它后面定。
        window.setContentSize(NSSize(width: 1120, height: 700))
        window.contentMinSize = RemoteWindowLayout.smallest
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.tabbingMode = .disallowed
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.center()
        super.init(window: window)
        // 错开摆放会把记住的位置挪走。
        shouldCascadeWindows = false
        let bar = FullScreenBar(content: FullScreenBarContent(model: model, window: state) { [weak self] in self?.perform($0) }, stage: stage.view, system: system.bar)
        // 控制器接手窗口时会把窗口自己记的名字清掉，所以在它之后才定位置。
        layout = RemoteWindowLayout(window: window, model: model, bar: bar, system: system.layout) { [weak self] in self?.changeMini() }
        desktopSize = DesktopSizeFollower(window: window, picture: screenView, model: model, layout: layout, system: system.desktopSize)
        let screen = screenView as? RemoteScreenView
        screen?.onShortcut = { [weak self] in self?.perform($0) }
        screen?.onPrefixChange = { [weak bar] in bar?.isPrefixHeld = $0 }
        bar.onChange = { [weak screen, weak bar, state] in
            screen?.coverChanged()
            // 提示要让到胶囊下面去。
            state.showsCapsule = bar?.isShown == true
        }
        // 定位置时窗口已经在动了，那时还没有 `layout` 可问。
        window.delegate = self

        // 设置是存下来的。上次要是在最小化时退出，存的就是「不看画面」，照着它新窗口会一直黑着。
        if !model.request.isWatching { model.request.isWatching = true }
        state.close = { [weak self] in self?.disconnect() }
        state.localScreenShape = { [weak self] in LocalScreen(self?.window?.screen ?? .main).shape }
        state.windowShape = { [weak desktopSize] in desktopSize?.desktopShape }
        prepareDropping(on: root.area)
        collapsing = filePanel.observe(\.isCollapsed) { [weak self] _, _ in MainActor.assumeIsolated { self?.noticeCollapsing() } }
        followers = [ModelFollower { [weak self] in self?.showTitle() }, ModelFollower { [weak self] in self?.showOverlay() }, ModelFollower { [weak self] in self?.handOverKeyboard() },
                     ModelFollower { [weak self] in self?.showFilePanel() }, ModelFollower { [weak self] in self?.fadeNotice() }]
        layout.follow()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    public override func showWindow(_ sender: Any?) {
        if window?.isMiniaturized == true { window?.deminiaturize(sender) }
        super.showWindow(sender)
        layout.windowShown()
        // 要在开会话之前：那边一上来就建成窗口现在的大小，不用先照上次的建一遍。
        desktopSize.matchDesktopToWindow()
    }

    // MARK: 跟着模型变

    private func showTitle() {
        window?.title = model.hostName.asLabel
        window?.subtitle = subtitle
    }

    private var subtitle: String { RemoteStatusWording(model: model, window: state).subtitle }

    private func showOverlay() {
        let isSaying = RemoteStatusWording(model: model, window: state).card != nil || state.tips.current != nil
        overlay.setNeeded(isSaying || state.isReceivingDrop || model.showsStatistics && !model.isMini)
    }

    private func handOverKeyboard() {
        let hasPicture = model.phase == .connected && model.hasPicture
        guard hasPicture != self.hasPicture else { return }
        self.hasPicture = hasPicture
        overlay.takesKeyboard = !hasPicture
        // 正在文件面板里打字的不抢，点回画面就接上。
        if (window?.firstResponder as? NSView)?.isDescendant(of: filePanel.viewController.view) != true { returnKeyboard() }
    }

    private func returnKeyboard() { window?.makeFirstResponder(overlay.takesKeyboard ? overlay : screenView) }

    private func showFilePanel() {
        // 小窗里放不下，先收着，回到大窗口再打开。
        let files = model.files, isShown = files.isShown && model.features.contains(.files) && !model.isMini
        if filePanel.isCollapsed == isShown { filePanel.isCollapsed = !isShown }
        // 只在刚需要的那一刻要一次。打不开时由人点「重试」，不能自己一直重试。
        let needed = isShown && model.phase == .connected && files.path.isEmpty
        if needed, !needsHomeFolder { files.perform(.open(path: nil)) }
        needsHomeFolder = needed
    }

    /// 把分隔线拖到头也会收起来，工具栏上的状态要跟着变。
    private func noticeCollapsing() {
        let files = model.files
        if files.isShown == filePanel.isCollapsed, !model.isMini { files.isShown = !filePanel.isCollapsed }
        // 键盘可能停在文件列表里，收起后不能丢在没人接的地方。
        if filePanel.isCollapsed { returnKeyboard() }
    }

    private func fadeNotice() {
        guard let notice = model.notice else { return }
        fading?.cancel()
        fading = Task { [weak self, lifetime = noticeLifetime(notice)] in
            try? await Task.sleep(for: lifetime)
            if !Task.isCancelled { self?.model.notice = nil }
        }
    }

    // MARK: 拖入文件

    private func prepareDropping(on area: DropArea) {
        area.canReceive = { [weak self] in self.map { $0.model.phase == .connected && $0.model.features.contains(.files) } ?? false }
        area.hover = { [weak self] point in
            guard let self else { return }
            let isOverFolder = point.flatMap(folder(at:)) != nil, isOverPicture = point != nil && !isOverFolder
            if model.files.isReceivingDrop != isOverFolder { model.files.isReceivingDrop = isOverFolder }
            if state.isReceivingDrop != isOverPicture { state.isReceivingDrop = isOverPicture }
            // 停着不动时系统也一直来问，位置变了才算。
            let place = isOverPicture ? point.flatMap(place(at:)) : nil
            guard place != aimed else { return }
            aimed = place
            model.files.perform(.aim(at: place))
        }
        area.receive = { [weak self] urls, point in
            guard let self else { return }
            let folder = folder(at: point)
            model.files.perform(folder == nil ? place(at: point).map { .drop(urls, at: $0) } ?? .send(urls) : .send(urls, into: folder))
        }
        area.receivePictures = { [weak self] pictures, point in
            guard let self else { return }
            let folder = folder(at: point)
            model.files.perform(.sendPictures(pictures, into: folder, at: folder == nil ? place(at: point) : nil))
        }
    }

    /// 见 `aimed`。
    private func place(at point: NSPoint) -> DropPoint? {
        model.abilities.contains(.findsFolderUnderPointer) ? (screenView as? RemoteScreenView)?.picturePosition(at: point) : nil
    }

    /// 松手在文件面板上时，存进面板正开着的那个文件夹。列着各个外接盘的那一层不是能存东西的地方；那台 Mac 不会按文件夹存的话，也照旧。
    private func folder(at point: NSPoint) -> String? {
        let files = model.files
        guard !filePanel.isCollapsed, model.abilities.contains(.storesIntoChosenFolder), !files.path.isEmpty, files.parent != nil || files.path == files.roots.first else { return nil }
        let panel = filePanel.viewController.view
        return panel.bounds.contains(panel.convert(point, from: nil)) ? files.path : nil
    }

    // MARK: ⌃⌥⌘ 开头的快捷键

    /// 快捷键、主菜单和全屏时的胶囊都走这里。
    func perform(_ shortcut: PeaceDeskShortcut) {
        switch shortcut {
        case .releaseKeyboard: model.perform(.stopControlling)
        case .showDisplay(let number): showDisplay(number)
        case .toggleFullScreen: layout.toggleFullScreen()
        case .toggleMini: layout.toggleMini()
        case .toggleFiles: toggleFiles()
        case .openTerminal: openTerminal()
        case .copyPicture: model.perform(.copyPicture)
        case .toggleSound: model.toggleSound().map { model.notice = $0 }
        case .showNextMac: model.perform(.showNextMac)
        case .showWholePicture: state.magnifier?.showWhole()
        case .hideApplication: layout.hideApplication()
        }
    }

    private func showDisplay(_ number: Int) {
        guard model.phase == .connected, model.screenChoices.indices.contains(number - 1) else { return }
        model.chooseScreen(.existing(model.screenChoices[number - 1].id), in: state)
    }

    private func toggleFiles() {
        guard model.features.contains(.files) else { return }
        guard model.isMini else { return model.files.isShown.toggle() }
        layout.toggleMini()
        model.files.isShown = true
    }

    /// 还差什么就先说清楚，和工具栏上的「终端」一样。全屏和小窗没有工具栏，所以从画面上放下来。
    private func openTerminal() {
        if TerminalPanel.canOpenAtOnce(model) { return model.perform(.openTerminal) }
        guard let stage = screenView.superview else { return }
        popover.behavior = .transient
        popover.contentViewController = NSHostingController(rootView: TerminalPanel(model: model) { [weak popover] in popover?.close() }.frame(width: 300))
        system.showPopover(popover, stage)
    }

    private func changeMini() {
        if model.isMini {
            miniCover.magnifier = state.magnifier
            miniCover.frame = screenView.frame
            screenView.superview?.addSubview(miniCover, positioned: .above, relativeTo: screenView)
        } else {
            miniCover.removeFromSuperview()
            state.magnifier?.pointerLeft()
        }
        showFilePanel()
    }

    // MARK: 主菜单

    /// 控制时，除了 ⌃⌥⌘ 开头的，菜单快捷键都不能动。
    var isControlling: Bool { model.isControlling }
    /// ⌘Tab 切回来，手还没离开 ⌘ 就接着按 W、Q，也是按给那台 Mac 的。
    var isAboutToControl: Bool { (screenView as? RemoteScreenView)?.isAboutToControl == true }
    /// 主菜单里「屏幕」的内容，和工具栏上的是同一份。只有一块屏时没有。
    func makeScreenMenu() -> NSMenu? { model.hasSeveralScreens ? NSHostingMenu(rootView: ScreenChoices(model: model, window: state)) : nil }

    /// 和断线卡片上的回车、Esc 一样，过一秒才认。
    var hasJustLostConnection: Bool { if case .reconnecting(let since) = model.phase { Date.now.timeIntervalSince(since) < 1 } else { false } }

    @objc func performShortcut(_ item: NSMenuItem) { (item.representedObject as? PeaceDeskShortcut).map(perform) }

    /// 做不了的变灰，正开着的打勾。
    public func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard let shortcut = item.representedObject as? PeaceDeskShortcut else { return true }
        // 正问着「还有东西没传完」，先答完：那张还挂着，窗口缩不小，也退不出全屏。
        guard window?.attachedSheet == nil else { return false }
        let isConnected = model.phase == .connected
        var isOn = false
        defer { item.state = isOn ? .on : .off }
        switch shortcut {
        case .releaseKeyboard: return isControlling
        case .toggleMini:
            isOn = model.isMini
            return model.isMini || model.hasPicture
        case .toggleFiles:
            isOn = model.files.isShown && !model.isMini
            return isConnected && model.features.contains(.files)
        case .openTerminal: return model.terminal != nil
        case .copyPicture: return model.showsCurrentPicture
        case .showWholePicture: return state.magnifier?.isMagnified == true
        case .toggleSound:
            let sendsSound = model.features.contains(.sound)
            isOn = sendsSound && model.request.playsSound
            return isConnected && sendsSound
        case .showDisplay, .toggleFullScreen, .hideApplication, .showNextMac: return true
        }
    }

    // MARK: NSWindowDelegate

    public func windowWillEnterFullScreen(_ notification: Notification) { layout.willEnterFullScreen() }
    public func windowDidEnterFullScreen(_ notification: Notification) { layout.didEnterFullScreen() }
    public func windowDidFailToEnterFullScreen(_ window: NSWindow) { layout.didFailToEnterFullScreen() }
    public func windowWillExitFullScreen(_ notification: Notification) { layout.willExitFullScreen() }
    public func windowDidExitFullScreen(_ notification: Notification) { layout.didExitFullScreen() }
    public func windowDidFailToExitFullScreen(_ window: NSWindow) { layout.didFailToExitFullScreen() }
    public func windowDidBecomeKey(_ notification: Notification) { layout.focusChanged() }
    public func windowDidResignKey(_ notification: Notification) { layout.focusChanged() }
    public func windowDidMove(_ notification: Notification) { layout.windowMoved() }
    public func windowDidResize(_ notification: Notification) { layout.windowMoved() }
    public func windowDidMiniaturize(_ notification: Notification) { model.request.isWatching = false }
    public func windowDidDeminiaturize(_ notification: Notification) { model.request.isWatching = true }

    /// 断开就是关窗口，不留一张「已断开」。
    func disconnect() { if let window, windowShouldClose(window) { window.close() } }

    /// 还有文件没传完时先问一句：窗口一关就停在半路了。
    public func windowShouldClose(_ sender: NSWindow) -> Bool {
        let unfinished = model.unfinishedFiles
        guard !unfinished.isEmpty else { return true }
        // 已经在问了，不再叠一张。
        guard sender.attachedSheet == nil else { return false }
        system.askAboutTransfers(sender, unfinished) { [weak self, weak sender] choice in
            switch choice {
            case .minimize: self?.layout.miniaturize()
            case .disconnect: if self != nil { sender?.close() }
            case .cancel: break
            }
        }
        return false
    }

    private static func askAboutTransfers(in window: NSWindow, unfinished: UnfinishedFiles, answer: @escaping @MainActor (TransferChoice) -> Void) {
        // 从「我的 Mac」点的断开，窗口可能在别的后面，也可能缩在程序坞里。
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        transferAlert(unfinished: unfinished).beginSheetModal(for: window) { response in
            let index = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
            // 这时这张还挂在窗口上，窗口退不出全屏，也缩不进程序坞。等它收好。
            DispatchQueue.main.async { answer(TransferChoice.allCases.indices.contains(index) ? TransferChoice.allCases[index] : .cancel) }
        }
    }

    static func transferAlert(unfinished: UnfinishedFiles) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = String(localized: "还有东西没传完")
        alert.informativeText = String(localized: "关掉窗口就停了。\(unfinished.afterStopping)")
        for title in [String(localized: "最小化，继续传"), String(localized: "断开"), String(localized: "取消")] { alert.addButton(withTitle: title) }
        alert.buttons[2].keyEquivalent = "\u{1B}"
        return alert
    }

    public func windowWillClose(_ notification: Notification) {
        // 应用在 `onClose` 里多半会再关一次窗口，系统又会问到这里。
        guard !isClosing else { return }
        isClosing = true
        defer { isClosing = false }
        fading?.cancel()
        layout.windowClosed()
        onClose()
    }

    /// 小窗的绿色按钮是回到大窗口。
    public func windowShouldZoom(_ window: NSWindow, toFrame newFrame: NSRect) -> Bool {
        guard model.isMini else { return true }
        layout.toggleMini()
        return false
    }

    /// 全屏时菜单栏和程序坞完全不出来：自动隐藏的话，鼠标去点那台 Mac 的菜单栏和程序坞时，本机的会弹出来挡住。
    public func window(_ window: NSWindow, willUseFullScreenPresentationOptions proposedOptions: NSApplication.PresentationOptions) -> NSApplication.PresentationOptions {
        [.fullScreen, .hideMenuBar, .hideDock]
    }
}

extension RemoteSessionModel {
    /// 按 ⌃⌥⌘S 开关那台的声音，返回要说的一句：不用打开菜单看有没有打勾。没连着时说不准它会不会，不动。
    func toggleSound() -> String? {
        guard phase == .connected else { return nil }
        guard features.contains(.sound) else { return String(localized: "那台 Mac 还不能传声音") }
        request.playsSound.toggle()
        return RemoteTips.soundSwitched(isOn: request.playsSound)
    }
}

import AppKit
import PeaceDeskCore
import SwiftUI

/// 全屏时从顶边正中滑出来的胶囊。
///
/// 按住 ⌃⌥⌘，或者把鼠标推到顶边正中停一下就出来，松开、离开就收起。键盘不在那台 Mac 上时一直留着：全屏里别的什么都没有，总要看得见怎么出去。
/// 收起后整个从窗口里拿掉。画面上只要盖着一层，系统就不能把它直接送上屏幕，会多出延迟。
@MainActor final class FullScreenBar: NSResponder {
    /// 时间、鼠标和键盘。测试时换成替身。
    @MainActor struct System {
        var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
        /// 屏幕坐标。
        var pointer: () -> NSPoint = { NSEvent.mouseLocation }
        var isButtonDown: () -> Bool = { NSEvent.pressedMouseButtons != 0 }
        /// 按着的修饰键。问的是键盘本身：开着菜单时松开，窗口收不到。
        var modifiers: () -> ModifierFlags = { ModifierFlags(rawValue: UInt32(truncatingIfNeeded: CGEventSource.flagsState(.hidSystemState).rawValue)) }
        var isFocused: (NSWindow) -> Bool = { $0.isKeyWindow }
        var reducesMotion: () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    }

    /// 一件事从什么时候起一直成立。
    private struct Span {
        private(set) var start: TimeInterval?
        mutating func note(_ holds: Bool, at now: TimeInterval) { start = holds ? start ?? now : nil }
        func hasLasted(_ seconds: TimeInterval, at now: TimeInterval) -> Bool { start.map { now - $0 >= seconds } ?? false }
    }

    private static let margin = 8.0
    /// 离开它这么远才算离开，手抖一下不收。
    private static let slack = 20.0

    /// 出来了，或者收干净了。
    var onChange: () -> Void = {}
    /// 键盘不在那台 Mac 上。
    var isIdle = false { didSet { if isIdle != oldValue { check() } } }
    /// 正按着 ⌃⌥⌘。
    var isPrefixHeld = false { didSet { if isPrefixHeld != oldValue { check() } } }
    private(set) var isShown = false

    /// 画面和盖着它的东西都在里面。
    private let stage: NSView
    private let view: BarView
    private let system: System
    private var top: NSLayoutConstraint?
    /// 只在全屏时有。
    private var tracking: NSTrackingArea?
    private var timer: Timer?
    private var clicks: Any?
    private var prefix = Span(), resting = Span(), idle = Span()
    /// 鼠标在这一块附近就不收，屏幕坐标。
    private var home = NSRect.zero

    init(content: FullScreenBarContent, stage: NSView, system: System) {
        (self.stage, self.system) = (stage, system)
        view = BarView(rootView: content)
        super.init()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    /// 进了全屏。
    func start() {
        guard tracking == nil else { return }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        stage.addTrackingArea(area)
        tracking = area
        check()
    }

    /// 要出全屏了，或者窗口关了。
    func stop() {
        tracking.map(stage.removeTrackingArea)
        tracking = nil
        rest()
        (prefix, resting, idle, isPrefixHeld) = (Span(), Span(), Span(), false)
        isShown = false
        if view.superview != nil { takeAway() }
    }

    // MARK: 什么时候出来

    override func mouseMoved(with event: NSEvent) { if timer == nil, isAtTopEdge(system.pointer()) { check() } }
    /// 有刘海的屏幕，窗口上面还有一条，鼠标顶到头时已经在窗口外面了。
    override func mouseExited(with event: NSEvent) { mouseMoved(with: event) }

    /// 有什么变了。看一眼，还要接着看就每 50 毫秒看一次。
    func check() {
        guard tracking != nil, timer == nil else { return }
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.look() } }
        // 只放进平常的模式：开着菜单时主线程在别的模式里，胶囊就停在那里等。
        RunLoop.main.add(timer, forMode: .default)
        self.timer = timer
        look()
    }

    private func rest() {
        timer?.invalidate()
        timer = nil
    }

    func look() {
        guard tracking != nil, let window = stage.window else { return rest() }
        let now = system.now(), pointer = system.pointer(), isFocused = system.isFocused(window)
        prefix.note(isFocused && isPrefixHeld && PeaceDeskShortcut.holdsPrefix(system.modifiers()), at: now)
        resting.note(isFocused && !system.isButtonDown() && landing.contains(pointer) && isOnThisScreen(pointer), at: now)
        idle.note(isFocused && isIdle, at: now)
        if isShown {
            if Self.isNear(place, pointer) { home = place }
            if prefix.start == nil, idle.start == nil, !(Self.isNear(home, pointer) && isOnThisScreen(pointer)) { hide() }
        } else if prefix.hasLasted(0.3, at: now) || resting.hasLasted(0.5, at: now) || idle.hasLasted(0.5, at: now) {
            show()
        }
        // 键盘不在那边时一直留着，不用看。没出来，也没有要等的，也不用看。
        let isWaiting = isShown ? idle.start == nil : prefix.start != nil || idle.start != nil || isAtTopEdge(pointer)
        if !isWaiting { rest() }
    }

    /// 画面在屏幕上的位置。
    private var picture: NSRect { stage.window?.convertToScreen(stage.convert(stage.bounds, to: nil)) ?? .zero }

    /// 鼠标停在这里会叫出来：顶边正中三分之一。没有上限，见 `mouseExited`。
    private var landing: NSRect {
        let picture = picture
        return NSRect(x: picture.midX - picture.width / 6, y: picture.maxY - 3, width: picture.width / 3, height: .greatestFiniteMagnitude)
    }

    /// 胶囊停稳时的位置。
    private var place: NSRect {
        let picture = picture, size = view.frame.size
        return NSRect(x: picture.midX - size.width / 2, y: picture.maxY - Self.margin - size.height, width: size.width, height: size.height)
    }

    private func isAtTopEdge(_ pointer: NSPoint) -> Bool { pointer.y >= picture.maxY - 3 && isOnThisScreen(pointer) }

    /// 不能用 contains：它不算最上面一行。
    private func isOnThisScreen(_ pointer: NSPoint) -> Bool { stage.window?.screen.map { NSMouseInRect(pointer, $0.frame, false) } ?? true }

    /// 往上不算离开，上面就是屏幕的边。
    private static func isNear(_ place: NSRect, _ pointer: NSPoint) -> Bool {
        pointer.y >= place.minY - slack && (place.minX - slack...place.maxX + slack).contains(pointer.x)
    }

    // MARK: 滑出来，收回去

    private func show() {
        isShown = true
        if view.superview == nil {
            view.translatesAutoresizingMaskIntoConstraints = false
            stage.addSubview(view)
            let top = view.topAnchor.constraint(equalTo: stage.topAnchor, constant: Self.margin)
            NSLayoutConstraint.activate([top, view.centerXAnchor.constraint(equalTo: stage.centerXAnchor), view.widthAnchor.constraint(lessThanOrEqualTo: stage.widthAnchor, constant: -2 * Self.margin)])
            self.top = top
            stage.layoutSubtreeIfNeeded()
            (top.constant, view.alphaValue) = (-view.frame.height, 0)
            stage.layoutSubtreeIfNeeded()
            clicks = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] event in self?.withoutPrefix(event) ?? event }
        }
        // 是鼠标叫出来的，就先把它停着的那一条也算上，好让它走得到胶囊上。
        home = prefix.start == nil && idle.start == nil ? NSRect(x: landing.minX, y: place.minY, width: landing.width, height: place.height) : place
        slide(to: Self.margin, alpha: 1, seconds: 0.2, .easeOut)
        onChange()
    }

    private func hide() {
        isShown = false
        slide(to: -view.frame.height, alpha: 0, seconds: 0.15, .easeIn) { [weak self] in
            // 收到一半又要出来，就留着。
            guard let self, !isShown, view.superview != nil else { return }
            takeAway()
        }
    }

    private func takeAway() {
        view.removeFromSuperview()
        clicks.map(NSEvent.removeMonitor)
        clicks = nil
        onChange()
    }

    /// 胶囊多半是按着 ⌃⌥⌘ 叫出来的，点它的时候手还没松开，而 ⌃ 加点击算右键。所以点在它上面的，都当成没按着。
    func withoutPrefix(_ event: NSEvent) -> NSEvent {
        guard event.windowNumber == stage.window?.windowNumber, view.frame.contains(stage.convert(event.locationInWindow, from: nil)) else { return event }
        return NSEvent.mouseEvent(with: event.type, location: event.locationInWindow, modifierFlags: event.modifierFlags.subtracting([.control, .option, .command]), timestamp: event.timestamp,
                                  windowNumber: event.windowNumber, context: nil, eventNumber: event.eventNumber, clickCount: event.clickCount, pressure: event.pressure) ?? event
    }

    private func slide(to constant: CGFloat, alpha: CGFloat, seconds: TimeInterval, _ timing: CAMediaTimingFunctionName, then done: @escaping @MainActor () -> Void = {}) {
        guard !system.reducesMotion() else {
            top?.constant = constant
            view.alphaValue = alpha
            return done()
        }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = seconds
            context.timingFunction = CAMediaTimingFunction(name: timing)
            top?.animator().constant = constant
            view.animator().alphaValue = alpha
        }, completionHandler: { MainActor.assumeIsolated(done) })
    }
}

/// 装着胶囊的那一层。
private final class BarView: NSHostingView<FullScreenBarContent> {
    required init(rootView: FullScreenBarContent) {
        super.init(rootView: rootView)
        safeAreaRegions = []
        sizingOptions = [.intrinsicContentSize]
        // 画面什么颜色都有可能，字一直用白的。
        appearance = NSAppearance(named: .darkAqua)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    /// 按钮之间的空当也算胶囊的，不能漏到下面的画面上。
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) ?? (frame.contains(point) ? self : nil) }
    /// 点一下胶囊，键盘还在那台 Mac 上。
    override var acceptsFirstResponder: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// 胶囊里的内容：屏幕、文件、终端、更多、退出全屏。
struct FullScreenBarContent: View {
    let model: RemoteSessionModel
    let window: RemoteWindowState
    let perform: @MainActor (PeaceDeskShortcut) -> Void

    var body: some View {
        let isConnected = model.phase == .connected
        HStack(spacing: 2) {
            // 全屏没有标题栏，这句没有别的地方说。
            if isConnected, model.hasPicture, !model.isControlling {
                Text("点一下画面继续").foregroundStyle(.secondary).padding(.horizontal, 10)
                Divider().frame(height: 16)
            }
            if isConnected, model.hasSeveralScreens {
                Menu { ScreenChoices(model: model, window: window) } label: { Label("屏幕", systemImage: "display.2") }.help("换一块屏幕看")
            }
            if isConnected, model.features.contains(.files) {
                Button { perform(.toggleFiles) } label: { Label("文件", systemImage: model.files.isShown ? "folder.fill" : "folder") }
                    .help(model.files.isShown ? "收起文件面板" : "浏览和收发文件")
            }
            Button { perform(.openTerminal) } label: { Label("终端", systemImage: "terminal") }.disabled(model.terminal == nil).help("打开那台 Mac 的终端")
            if isConnected {
                Menu {
                    Menu("显示") { DisplayMenu(model: model, window: window) }
                    MoreMenu(model: model, window: window)
                } label: { Label("更多", systemImage: "ellipsis") }.help("显示、剪贴板、锁屏和其他")
            }
            Divider().frame(height: 16)
            Button { perform(.toggleFullScreen) } label: { Label("退出全屏", systemImage: "arrow.down.right.and.arrow.up.left") }
        }
        .labelStyle(.titleAndIcon).labelIconToTitleSpacing(5)
        .menuStyle(.button).menuIndicator(.hidden)
        .buttonStyle(BarButtonStyle())
        .fixedSize()
        .padding(8)
        .glassEffect(in: .capsule)
    }
}

/// 系统现成的样式，带菜单的和不带菜单的画法不一样，图标离字有远有近，字也发灰。
private struct BarButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Look(configuration: configuration) }

    private struct Look: View {
        let configuration: ButtonStyleConfiguration
        @Environment(\.isEnabled) private var isEnabled
        @State private var isHovered = false

        var body: some View {
            let highlight = !isEnabled ? AnyShapeStyle(.clear) : configuration.isPressed ? AnyShapeStyle(.tertiary) : isHovered ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear)
            configuration.label
                .foregroundStyle(isEnabled ? AnyShapeStyle(.white) : AnyShapeStyle(.tertiary))
                .padding(.horizontal, 10).frame(height: 24)
                .background(highlight, in: .capsule)
                .contentShape(.capsule)
                .onHover { isHovered = $0 }
        }
    }
}

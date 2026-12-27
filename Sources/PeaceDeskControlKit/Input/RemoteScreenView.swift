import AppKit
import Carbon
import PeaceDeskCore
import PeaceDeskShare
import Synchronization

/// 显示被控机的画面，并把这上面的键鼠变成 `InputEvent`。
///
/// 窗口在最前面、键盘没在别处用着，就自动开始控制。窗口失去焦点、应用切走、最小化或视图移出窗口时停一停，回来接着控制；
/// 按 ⌃⌥⌘⎋ 是人自己停下的，点一下画面才再开始。停下时让被控机抬起所有键。
///
/// 没在控制时，鼠标停在画面上也能滚。键盘在同一台的另一个画面那里时，鼠标到了这边也跟着，点一下就换过来。
///
/// 中文在被控机上组字，本机的输入法不能介入，所以不实现 NSTextInputClient，也不调用 interpretKeyEvents。
public final class RemoteScreenView: NSView {
    /// 要问系统、要系统做的事。测试时换成替身：不截获真的键盘，也不动大写锁定和输入法。
    struct System {
        var isFocused: @MainActor (NSWindow) -> Bool
        var isKeyPressed: @MainActor (UInt16) -> Bool
        /// 每个鼠标键一位，左键是最低位。
        var pressedButtons: @MainActor () -> Int
        var isSecureInputActive: @MainActor () -> Bool
        /// 本机正开着菜单，键盘归它用。
        var isMenuOpen: @MainActor () -> Bool = { RunLoop.main.currentMode == .eventTracking }
        var isCaptureAllowed: @MainActor () -> Bool
        var isLimitedToChosenApps: @MainActor () -> Bool = { false }
        var startCapture: @MainActor (_ receive: @escaping @MainActor (KeySignal) -> Void) -> KeyboardCapture?
        var localKeyboard: @MainActor () -> LocalKeyboard
        var restoreLocalKeyboard: @MainActor (LocalKeyboard) -> Void
        /// 这个应用看得见的窗口，最上面的在前。缩起来的、在别的桌面上的不算。
        var visibleWindows: @MainActor () -> [NSWindow] = { NSApp.orderedWindows.filter { $0.occlusionState.contains(.visible) } }
        /// 屏幕的这一点上，看得见的是哪个窗口。是别的应用的就是 nil。
        var topWindow: @MainActor (NSPoint) -> NSWindow? = { NSApp.window(withWindowNumber: NSWindow.windowNumber(at: $0, belowWindowWithWindowNumber: 0)) }
        var bringToFront: @MainActor (NSWindow) -> Void = { $0.makeKeyAndOrderFront(nil) }
    }

    /// 按键从哪来：截获到的，还是 AppKit 交给视图的。
    private enum Route { case capture, view }

    /// 位置的编号，所有视图共用：界面随时会重建视图，从头数的话，被控端会把新的移动当成旧的丢掉。
    private static var sequence: UInt32 = 0

    public var onInput: (InputEvent) -> Void = { _ in }
    /// 归一化到 0...1，左上角为原点。编号读 `pointerSequence`。
    public var onPointerMove: (_ x: Float, _ y: Float) -> Void = { _, _ in }
    public var onControllingChange: (Bool) -> Void = { _ in }
    /// 一个键要发出去之前先问一声，返回 true 就扣下，以后补不补由答的人管。第二个参数是该带着的修饰键。
    var holdsBack: (KeySignal, _ modifiers: ModifierFlags) -> Bool = { _, _ in false }
    /// 按着左键移动了一步，已经送给被控机了。
    var onLeftDrag: (NSEvent) -> Void = { _ in }
    /// 系统快捷键为什么留在本机，nil 表示没有这回事。只在控制期间报。
    public var onHint: (InputHint?) -> Void = { _ in }
    /// 控制着的时候窗口失去了焦点，那一刻是不是还按着 ⌘。
    var onLeave: (_ holdingCommand: Bool) -> Void = { _ in }
    /// 按了 ⌃⌥⌘ 开头的快捷键。收回键盘在这里就做完了，不报。
    var onShortcut: (PeaceDeskShortcut) -> Void = { _ in }
    /// 控制期间按住了、放开了 ⌃⌥⌘。又按了别的键，从按下那个键起就算放开。
    var onPrefixChange: (Bool) -> Void = { _ in }
    /// 现在能不能控制。没连着时画面停在最后一帧，点它不能把键盘从「立即重连」那里拿走，也不能截获系统快捷键。
    public var canControl: () -> Bool = { true }
    /// 人要不要控制这台。自己停下的，切走再回来也不自动开始。
    var wantsControl = true
    /// 放大画面看小字。小窗里是盖着画面的那一层交给它。
    var magnifier: PictureMagnifier? { didSet { magnifier?.onMove = { [weak self] in self?.pictureMoved(under: $0) } } }

    /// 画面是那台 Mac 的哪块屏。0 是会话正在看的那块。
    var display: UInt32 = 0
    /// 同一台 Mac 开在别的窗口里的画面。光标和要不要截获都跟着一起变，按住鼠标能从一个拖到另一个。
    var siblings: () -> [RemoteScreenView] = { [] }
    var everyPicture: [RemoteScreenView] { [self] + siblings() }

    /// 最近一次位置的编号。移动、点击、滚动共用，被控端靠它丢掉比点击更早的移动。
    public var pointerSequence: UInt32 { pointer.sequence }
    /// 最近一次位置在哪块屏上，算法同 `display`。
    var pointerDisplay: UInt32 { pointer.display }

    /// 人自己开始和停止。窗口不在前面时先记着，等它到前面来。
    public var isControlling: Bool {
        get { isActive }
        set {
            wantsControl = newValue
            if newValue { startControlling() } else { pauseControlling() }
        }
    }

    /// 键盘正要过去，只等修饰键松开、菜单收起来。
    var isAboutToControl: Bool { waiting != nil }

    /// 要不要把 ⌘Tab 这类系统快捷键也送给被控机。需要「辅助功能」授权。
    public var capturesSystemShortcuts = true {
        didSet {
            updateCapture()
            for view in siblings() where view.capturesSystemShortcuts != capturesSystemShortcuts { view.capturesSystemShortcuts = capturesSystemShortcuts }
        }
    }

    /// 被控机的光标。控制期间鼠标在画面上时显示它。
    public var cursor: CursorState? {
        didSet {
            guard cursor != oldValue else { return }
            pictureCursor = .remote(cursor)
            refreshCursor()
            for view in siblings() { view.cursor = cursor }
        }
    }

    private let pictureRect: @MainActor () -> CGRect
    private let system: System
    private(set) var pictureCursor = NSCursor.arrow

    private var isActive = false
    /// 最近一次控制从什么时候到什么时候，和事件的时刻是同一个钟。
    private var startedAt = TimeInterval.infinity, stoppedAt = TimeInterval.infinity
    /// 等修饰键松开、菜单收起来，好开始控制。
    private var waiting: Task<Void, Never>?
    private var monitor: Any?
    private var timer: Timer?

    private var pointer = PointerPosition(sequence: 0, x: 0.5, y: 0.5)
    /// 鼠标在另一个画面上时，光标矩形没有跟着排，见 `refreshCursor`，回来了要补上。
    private var isPointerOnPicture = false { didSet { if isPointerOnPicture, !oldValue { refreshCursor() } } }
    /// 鼠标正在盖着画面的东西上，例如全屏时的工具条。
    private var isPointerCovered = false { didSet { if isPointerCovered != oldValue { refreshCursor() } } }
    private var heldButtons: Set<UInt8> = [] { didSet { if heldButtons.isEmpty { dragTarget = nil } } }
    /// 按住鼠标拖到了哪个画面上。nil 就是这一个。
    private weak var dragTarget: RemoteScreenView?
    /// 滚动进行到一半时，用来收尾的那一次。
    private var scrollEnding: ScrollDelta?
    /// 没在控制时，眼下这一次滑动是从这个画面上开始的。
    private var hasScrollBegunHere = false

    private var relay: KeyboardRelay
    private var capture: KeyboardCapture?
    /// 本机开着菜单，方向键和 Esc 要给它用。
    private var isMenuOpen = false
    private var hint: InputHint? { didSet { if hint != oldValue { onHint(hint) } } }
    private var isPrefixHeld = false { didSet { if isPrefixHeld != oldValue { onPrefixChange(isPrefixHeld) } } }
    /// 最近处理过的按下，和它们从哪条路来。所有窗口共用：换到下一台 Mac 以后，另一条路上的同一次会到那边的窗口里去，再算一次就又换走了。
    private static var recentPresses: [(route: Route, signal: KeySignal)] = []

    /// 本机键盘原来的样子，和上次核对时看到的样子。
    private var localKeyboard = LocalKeyboard(isCapsLockOn: false, inputSource: nil), lastSeenKeyboard: LocalKeyboard?
    /// 按过大写锁定键，正等着核对本机有没有跟着变。
    private var restoration: Task<Void, Never>?
    /// 系统会不会把大写锁定键的按下和抬起给我们看，见过一次才知道。
    private var seesCapsLockKey = false

    /// - Parameters:
    ///   - picture: 显示画面的视图，铺满，不接事件。
    ///   - pictureRect: 整块画面在本视图坐标里的位置。四周可能有黑边，放大着看时伸到视图外面。
    public convenience init(picture: NSView, pictureRect: @escaping @MainActor () -> CGRect) {
        self.init(picture: picture, pictureRect: pictureRect, system: .live)
    }

    init(picture: NSView, pictureRect: @escaping @MainActor () -> CGRect, system: System) {
        self.pictureRect = pictureRect
        self.system = system
        relay = KeyboardRelay(isPressed: system.isKeyPressed)
        super.init(frame: .zero)
        picture.frame = bounds
        picture.autoresizingMask = [.width, .height]
        addSubview(picture)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
        for name in [NSWindow.didResignKeyNotification, NSWindow.willMiniaturizeNotification, NSApplication.didResignActiveNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(focusWasLost), name: name, object: nil)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(focusCame), name: NSWindow.didBecomeKeyNotification, object: nil)
        for name in [NSMenu.didBeginTrackingNotification, NSMenu.didEndTrackingNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(menuChanged), name: name, object: nil)
        }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    // MARK: 开始和停止

    /// 让被控机抬起所有键，不停止控制。
    public func releaseAll() {
        endScroll()
        relay.forgetAll()
        heldButtons.removeAll()
        onInput(.releaseAll)
    }

    /// 滚动停在了半路上：补上收尾的那一次，不然那边以为手指还在上面。
    private func endScroll() {
        if let scrollEnding { onInput(.scroll(scrollEnding, at: nextPosition(), flags: [])) }
        (scrollEnding, hasScrollBegunHere) = (nil, false)
    }

    /// 能开始就自动开始：画面刚出来、窗口刚到最前面、键盘刚从文件面板回来时都来问一次。人自己停下的除外。
    ///
    /// ⌘Tab 切回来的那一刻 ⌘ 还按着，现在开始的话它会漏过去。所以等修饰键全松开，菜单也收起来。
    func takeControlWhenReady() {
        waiting?.cancel()
        waiting = nil
        guard wantsControl, !isActive, canControl(), let window, system.isFocused(window), window.firstResponder === self || window.firstResponder === window else { return }
        guard system.isMenuOpen() || ModifierKey.sided.contains(where: { system.isKeyPressed($0.code) }) else { return startControlling() }
        waiting = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(30))
            if !Task.isCancelled { self?.takeControlWhenReady() }
        }
    }

    private func startControlling() {
        // 窗口不在前面就截获，会把打在别的应用里的字送走。
        guard !isActive, canControl(), let window, system.isFocused(window), window.makeFirstResponder(self) else { return }
        waiting?.cancel()
        waiting = nil
        isActive = true
        (startedAt, stoppedAt) = (ProcessInfo.processInfo.systemUptime, .infinity)
        localKeyboard = system.localKeyboard()
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyUp, .systemDefined]) { [weak self] event in
            self?.takesFromMonitor(event) == true ? nil : event
        }
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.check() } }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        updateCapture()
        refreshCursor()
        onControllingChange(true)
    }

    /// 停一停，人没说不控制了。
    func pauseControlling() {
        waiting?.cancel()
        waiting = nil
        endScroll()
        guard isActive else { return letGoOfPointer() }
        isActive = false
        stoppedAt = ProcessInfo.processInfo.systemUptime
        isPrefixHeld = false
        updateCapture()
        timer?.invalidate()
        timer = nil
        monitor.map(NSEvent.removeMonitor)
        monitor = nil
        if let restoration {
            restoration.cancel()
            system.restoreLocalKeyboard(localKeyboard)
        }
        restoration = nil
        // 鼠标也可能正停在同一台的另一个画面上。
        for view in everyPicture { view.letGoOfPointer() }
        refreshCursor()
        releaseAll()
        onControllingChange(false)
    }

    @objc private func focusWasLost(_ notification: Notification) {
        if let window = notification.object as? NSWindow, window !== self.window { return }
        // 系统在松开 ⌘ 的那一刻才切走，应用看不到这一下松开，所以按记着的算，不问键盘。⌃⌥⌘ 是 PeaceDesk 自己的，不算。
        if isActive { onLeave(relay.outgoing([]).contains(.command) && !relay.holdsPrefix([])) }
        pauseControlling()
    }

    @objc private func focusCame(_ notification: Notification) {
        if let window, notification.object as? NSWindow === window { takeControlWhenReady() }
    }

    /// 键盘从文件面板这类地方回来了。这时系统还没换完；要是点画面引起的，也要让那一下点击先过去，免得它被送给那台 Mac。
    public override func becomeFirstResponder() -> Bool {
        DispatchQueue.main.async { [weak self] in self?.takeControlWhenReady() }
        return super.becomeFirstResponder()
    }

    /// 视图或者它的上层被藏起来时也会走到这里。
    public override func resignFirstResponder() -> Bool {
        pauseControlling()
        return super.resignFirstResponder()
    }

    /// 窗口销毁时也会走到这里。截获要是还在而视图没了，按键就会被吞掉却没人处理。
    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        pauseControlling()
        super.viewWillMove(toWindow: newWindow)
    }

    @objc private func menuChanged(_ notification: Notification) {
        isMenuOpen = notification.name == NSMenu.didBeginTrackingNotification
        // 菜单开着时松开的键，这里看不到。全屏的工具条多半是按着 ⌃⌥⌘ 叫出来的，等下一次核对的话，这几秒里打的字都会被当成快捷键。
        if !isMenuOpen, !system.isSecureInputActive() { (relay.releaseMissing() + relay.releaseMissing()).forEach(onInput) }
        updateCapture()
    }

    /// 控制期间每两秒一次：事件和通知都可能漏掉，漏了就会有键一直按着。
    func check() {
        guard isActive else { return }
        isMenuOpen = isMenuOpen && system.isMenuOpen()
        guard let window, system.isFocused(window) else { return pauseControlling() }
        // 安全输入开着时问不到键盘的真实状态，会把还按着的当成松开了。
        if !system.isSecureInputActive() { relay.releaseMissing().forEach(onInput) }
        let pressed = system.pressedButtons()
        for button in heldButtons where pressed >> button & 1 == 0 {
            heldButtons.remove(button)
            onInput(.button(button, isDown: false, clickCount: 1, at: nextPosition(), flags: []))
        }
        updateCapture()
        // 这期间用户自己在菜单栏里换了输入法，以后就恢复成新的。连着两次一样才算：也可能是大写锁定键刚弄乱，事件还没到。
        let current = system.localKeyboard()
        if restoration == nil, current == lastSeenKeyboard { localKeyboard = current }
        lastSeenKeyboard = current
    }

    // MARK: 鼠标

    /// 点一下时，系统先问这个再把点击交过来。
    public override var acceptsFirstResponder: Bool { canControl() }
    public override var mouseDownCanMoveWindow: Bool { false }
    /// 从别处点过来，把窗口带到最前面的那一下不交过来：它可能正好落在那台 Mac 的一个按钮上。在同一台的几个画面之间换，第一下就算数。
    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { event.map(comesFromSibling) ?? false }

    /// 按下这一下的时候，人正在同一台 Mac 的另一个画面里控制。
    ///
    /// 要拿按下的时刻去比：系统先换窗口再来问，问到时那边已经停下了。从别的应用点回来，系统还可能先把键盘交给原来那个窗口，那不算。
    private func comesFromSibling(_ event: NSEvent) -> Bool {
        canControl() && siblings().contains { $0.startedAt <= event.timestamp && event.timestamp <= $0.stoppedAt }
    }

    /// 画面视图即使忘了让开，事件也归这里，否则第一次点击收不到。
    public override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }

    public override func mouseDown(with event: NSEvent) { pressButton(event) }
    public override func rightMouseDown(with event: NSEvent) { pressButton(event) }
    public override func otherMouseDown(with event: NSEvent) { pressButton(event) }
    public override func mouseUp(with event: NSEvent) { releaseButton(event) }
    public override func rightMouseUp(with event: NSEvent) { releaseButton(event) }
    public override func otherMouseUp(with event: NSEvent) { releaseButton(event) }
    public override func mouseDragged(with event: NSEvent) { drag(event) }
    public override func rightMouseDragged(with event: NSEvent) { drag(event) }
    public override func otherMouseDragged(with event: NSEvent) { drag(event) }
    public override func mouseMoved(with event: NSEvent) { follow(event) }
    public override func mouseExited(with event: NSEvent) { follow(event) }

    private func pressButton(_ event: NSEvent) {
        guard isOnPicture(event) else { return }
        isPointerOnPicture = true
        if !isActive {
            // 没在控制时，点画面的这一下只用来接管。没记进 `heldButtons`，抬起也就不会发。
            guard comesFromSibling(event) else { return isControlling = true }
            takeOverFromSibling()
        }
        guard isActive, let button = button(of: event) else { return }
        heldButtons.insert(button)
        sendPosition(of: event)
        onInput(.button(button, isDown: true, clickCount: UInt8(clamping: event.clickCount), at: nextPosition(), flags: flags(of: event)))
    }

    /// 点到了同一台的另一个画面上，这一下马上就要送过去，不能等修饰键松开再开始。
    private func takeOverFromSibling() {
        // 那边先松开，这边才按下。它停下时把光标还给了本机，可是鼠标就在这里。
        siblings().first(where: \.isActive)?.pauseControlling()
        isPointerOnPicture = true
        // 只按着 ⌘ 点、用右键点，系统不把窗口带到前面来。
        if let window, !system.isFocused(window) { system.bringToFront(window) }
        isControlling = true
        // 刚让那台 Mac 全松开了，手上还按着的要重新按下去。
        if isActive { relay.pressHeldModifiers().forEach(onInput) }
    }

    private func releaseButton(_ event: NSEvent) {
        guard let button = button(of: event), heldButtons.contains(button) else { return }
        findDragTarget(under: event)
        sendPosition(of: event)
        heldButtons.remove(button)
        onInput(.button(button, isDown: false, clickCount: UInt8(clamping: event.clickCount), at: nextPosition(), flags: flags(of: event)))
        // 拖到外面才松手的话，光标还是被控机的，它可能是透明的。
        isPointerOnPicture = isOnPicture(event)
        if !isPointerOnPicture {
            NSCursor.arrow.set()
            magnifier?.pointerLeft()
        }
    }

    private func drag(_ event: NSEvent) {
        guard !heldButtons.isEmpty else { return }
        findDragTarget(under: event)
        sendPosition(of: event)
        // 拖到了同一台 Mac 的另一个画面上，这边就不用再往边上挪。
        if (dragTarget ?? self) === self { magnifier?.pointerMoved(to: event.locationInWindow) } else { magnifier?.pointerLeft() }
        if heldButtons.contains(0) { onLeftDrag(event) }
    }

    /// 一次拖动的事件全都送给按下时的那个窗口。鼠标底下是同一台 Mac 的另一个画面时，位置要算在那块屏上；底下哪个都不是，就还夹在刚才那个的边上。
    private func findDragTarget(under event: NSEvent) {
        guard let window else { return }
        let point = window.convertPoint(toScreen: event.locationInWindow), others = siblings().filter { $0.canControl() && $0.showsPicture(at: point) }
        let here = showsPicture(at: point) ? self : nil
        guard !others.isEmpty else { return dragTarget = here ?? dragTarget }
        // 叠在一起时，看得见的是最上面那个。
        let found = others + [here].compactMap(\.self), top = system.visibleWindows().first { window in found.contains { $0.window === window } }
        dragTarget = found.first { $0.window === top } ?? here ?? dragTarget
    }

    func showsPicture(at point: NSPoint) -> Bool { window.map { isMousePoint(convert($0.convertPoint(fromScreen: point), from: nil), in: visiblePicture) } ?? false }

    /// 刚离开画面时也送一次：鼠标划得快，最后一个画面里的点可能离边还远，被控机藏起来的程序坞就碰不到。
    private func follow(_ event: NSEvent) {
        // 窗口在后面，键盘也不在同一台的另一个画面那里：鼠标只是路过。
        guard followsPointer || window.map(system.isFocused) == true else { return }
        isPointerCovered = isCovered(at: event.locationInWindow)
        let isElsewhere = isPointerCovered || isUnderAnotherWindow(at: event.locationInWindow)
        let isOnPicture = isOnPicture(event) && !isElsewhere, hasLeft = isPointerOnPicture && !isOnPicture
        if followsPointer, isOnPicture || hasLeft && !isElsewhere { sendPosition(of: event) }
        if isOnPicture { magnifier?.pointerMoved(to: event.locationInWindow) } else if hasLeft { magnifier?.pointerLeft() }
        isPointerOnPicture = isOnPicture
        // 系统只管最前面那个窗口里的光标，别的窗口上的要自己换。
        guard followsPointer, !isActive else { return }
        if isOnPicture { pictureCursor.set() } else if hasLeft, !siblings().contains(where: \.isPointerOnPicture) { NSCursor.arrow.set() }
    }

    /// 鼠标在这里动，那台的也跟着动。键盘在同一台的另一个画面那里也算，只是不碰键盘。
    private var followsPointer: Bool { isActive || canControl() && siblings().contains(where: \.isActive) }

    /// 几个窗口叠着时，鼠标底下的每一个都可能收到移动，归看得见的那个。刚离开这里时，也可能已经到了同一台的另一个画面上。
    private func isUnderAnotherWindow(at place: NSPoint) -> Bool {
        guard let window, followsPointer else { return false }
        let point = window.convertPoint(toScreen: place), others = siblings().filter { $0.showsPicture(at: point) }
        // 正在控制的只让给同一台的另一个画面：全屏时系统在顶上另放着一个窗口，让给它的话，那台的菜单栏就碰不到了。
        let mustBeOnTop = !isActive && showsPicture(at: point)
        guard mustBeOnTop || !others.isEmpty else { return false }
        let top = system.topWindow(point)
        return mustBeOnTop && top !== window || others.contains { $0.window === top }
    }

    /// 鼠标没动，放大着的画面在它底下挪了：它指着的已经是别的地方，那边的也要跟着动。
    private func pictureMoved(under place: NSPoint) {
        if followsPointer, isPointerOnPicture || !heldButtons.isEmpty { sendPosition(at: place) }
    }

    /// 移动不管上面盖着什么都会送到这里。盖着的地方归盖着的东西，例如全屏时的工具条。
    private func isCovered(at place: NSPoint) -> Bool {
        guard let superview, let index = superview.subviews.firstIndex(of: self) else { return false }
        let point = superview.convert(place, from: nil)
        return superview.subviews[(index + 1)...].contains { !$0.isHidden && $0.hitTest(point) != nil }
    }

    /// 盖着画面的东西出现、收起时调：鼠标没动，光标也要换。
    func coverChanged() {
        if let window { isPointerCovered = isCovered(at: window.mouseLocationOutsideOfEventStream) }
    }

    /// 自然滚动不用管：位移已经按本机的设置算好，被控机只对真实设备再算一次，不会反两次。
    public override func scrollWheel(with event: NSEvent) {
        // 键盘可能在同一台的另一个画面那里，按着什么要问它。
        let keyboard = everyPicture.first(where: \.isActive) ?? self
        if magnifier?.takes(event, isHoldingPrefix: PeaceDeskShortcut.holdsPrefix(keyboard.flags(of: event))) == true {
            // 可能是滑到一半才按下的，那边的滚动要收尾。全屏时按住前缀会叫出胶囊，别让它挡着。
            endScroll()
            return keyboard.isPrefixHeld = false
        }
        // 一次滑动从画面上开始，就送到它结束，惯性还没停时鼠标可能已经移出去了。
        guard isActive || canScrollWithoutControl(event), isOnPicture(event) || scrollEnding != nil, let source = event.cgEvent else { return }
        // NSEvent 的相位和 CGEvent 的数值不同，约定用后者。
        let delta = ScrollDelta(x: Float(event.scrollingDeltaX), y: Float(event.scrollingDeltaY), isPrecise: event.hasPreciseScrollingDeltas,
                                phase: UInt8(truncatingIfNeeded: source.getIntegerValueField(.scrollWheelEventScrollPhase)),
                                momentumPhase: UInt8(truncatingIfNeeded: source.getIntegerValueField(.scrollWheelEventMomentumPhase)))
        if isOnPicture(event) { sendPosition(of: event) }
        // 没在控制时，手上按着的是按给别处的。
        onInput(.scroll(delta, at: nextPosition(), flags: isActive ? flags(of: event) : []))
        scrollEnding = delta.ending
    }

    /// 没在控制也能滚，不用先点。一次滑动要从这个画面上开始才算：切走以后剩下的惯性、在别处滑到一半过来的，都不是冲着它来的。
    private func canScrollWithoutControl(_ event: NSEvent) -> Bool {
        // 没有阶段的是滚轮，每一格都是新的一次。
        if event.momentumPhase.isEmpty, event.phase.isEmpty || !event.phase.isDisjoint(with: [.mayBegin, .began]) {
            if canControl(), isOnPicture(event), !isCovered(at: event.locationInWindow) { hasScrollBegunHere = true } else { endScroll() }
        } else if event.momentumPhase.isEmpty, scrollEnding == nil {
            hasScrollBegunHere = false
        }
        return hasScrollBegunHere && canControl()
    }

    /// 系统只在手势开始时看鼠标在哪，后面的几步都交给同一个视图，所以不会漏掉结束。没在控制时捏一下不算接管。
    public override func magnify(with event: NSEvent) { sendGesture(event) }
    public override func rotate(with event: NSEvent) { sendGesture(event) }
    public override func smartMagnify(with event: NSEvent) { sendGesture(event) }

    private func sendGesture(_ event: NSEvent) {
        guard isActive, let gesture = TrackpadGesture(event) else { return }
        if let place = picturePosition(at: event.locationInWindow) {
            (pointer.x, pointer.y, pointer.display) = (place.x, place.y, display)
        } else if !gesture.isOver { return }
        onInput(.gesture(gesture, at: nextPosition(), flags: flags(of: event)))
    }

    private func button(of event: NSEvent) -> UInt8? {
        switch event.type {
        case .leftMouseDown, .leftMouseUp: 0
        case .rightMouseDown, .rightMouseUp: 1
        // 消息里最多到 31，再大对方会当成坏数据断开。
        default: (2..<32).contains(event.buttonNumber) ? UInt8(event.buttonNumber) : nil
        }
    }

    /// 不能用 CGRect.contains：它不算最上面一行，全屏时把鼠标顶到头就点不到菜单栏。
    private func isOnPicture(_ event: NSEvent) -> Bool { isMousePoint(convert(event.locationInWindow, from: nil), in: visiblePicture) }

    /// 画面看得见的部分。没放大时就是整块。
    private var visiblePicture: CGRect { pictureRect().intersection(bounds) }

    /// 窗口里的这个位置在画面的哪里。不在画面上是 nil。
    func picturePosition(at point: NSPoint) -> DropPoint? {
        let point = convert(point, from: nil)
        guard isMousePoint(point, in: visiblePicture) else { return nil }
        return Self.relativePosition(of: point, in: pictureRect(), isFlipped: isFlipped).map { DropPoint(x: $0.x, y: $0.y) }
    }

    private func flags(of event: NSEvent) -> ModifierFlags {
        relay.outgoing(ModifierFlags(rawValue: UInt32(truncatingIfNeeded: event.modifierFlags.rawValue)))
    }

    private func sendPosition(of event: NSEvent) { sendPosition(at: event.locationInWindow) }

    /// - Parameter place: 本窗口里的位置。
    private func sendPosition(at place: NSPoint) {
        let view = dragTarget ?? self
        var place = place
        if view !== self, let window, let other = view.window { place = other.convertPoint(fromScreen: window.convertPoint(toScreen: place)) }
        var point = view.convert(place, from: nil)
        // 放大着看时，拖到外面的停在看得见的边上，不能一下跑到看不见的地方去。
        let shown = view.visiblePicture
        if !shown.isNull { point = CGPoint(x: min(shown.maxX, max(shown.minX, point.x)), y: min(shown.maxY, max(shown.minY, point.y))) }
        guard let (x, y) = Self.relativePosition(of: point, in: view.pictureRect(), isFlipped: view.isFlipped) else { return }
        (pointer.x, pointer.y, pointer.display) = (x, y, view.display)
        nextPosition()
        onPointerMove(x, y)
    }

    @discardableResult
    private func nextPosition() -> PointerPosition {
        Self.sequence &+= 1
        pointer.sequence = Self.sequence
        return pointer
    }

    /// 画面外的夹到边上；还没有画面时返回 nil。
    static func relativePosition(of point: CGPoint, in picture: CGRect, isFlipped: Bool) -> (x: Float, y: Float)? {
        guard picture.width > 0, picture.height > 0 else { return nil }
        // 鼠标顶到头时停在最后一个点上。被控机的屏更大时，差这一点就碰不到它的边，藏起来的程序坞弹不出来。
        func ratio(_ offset: CGFloat, of length: CGFloat) -> Float { offset >= length - 1 ? 1 : Float(max(0, offset / length)) }
        return (ratio(point.x - picture.minX, of: picture.width),
                ratio(isFlipped ? point.y - picture.minY : picture.maxY - point.y, of: picture.height))
    }

    // MARK: 键盘

    /// 按着 ⌘ 的组合，系统先问视图，再问菜单。不在这里收下，⌘W 就关掉了本机的窗口。
    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // 没在控制时，接着会问到工具栏的菜单。
        takes(event) || PeaceDeskShortcut.isMistakenByMenus(event) || super.performKeyEquivalent(with: event)
    }
    public override func keyUp(with event: NSEvent) { if !takes(event) { super.keyUp(with: event) } }
    public override func flagsChanged(with event: NSEvent) { if !takes(event) { super.flagsChanged(with: event) } }
    public override func keyDown(with event: NSEvent) {
        // 用快捷键停下之后手还没松开，交给系统会一直响提示音。
        if !takes(event), !event.isARepeat { super.keyDown(with: event) }
    }

    /// 有两样按键系统不交给视图：按着 ⌘ 时松开的键，和大写锁定键。
    func takesFromMonitor(_ event: NSEvent) -> Bool {
        event.type == .systemDefined || event.modifierFlags.contains(.command) ? takes(event) : false
    }

    /// 没在控制就返回 false，照常交给系统，⌃⌥⌘ 开头的快捷键除外。
    private func takes(_ event: NSEvent) -> Bool {
        guard let signal = event.cgEvent.flatMap(KeySignal.init) else { return false }
        guard isActive else { return relay.staysHere(signal) && performShortcut(signal, from: .view) }
        receive(signal, from: .view)
        return true
    }

    private func receive(_ signal: KeySignal, from route: Route) {
        guard isActive else {
            // 刚换到同一台的另一个画面：在这边按下的键，截获还会把抬起送到这边来。不转过去，那台 Mac 就一直按着。
            if signal.isRelease { siblings().first(where: \.isActive)?.receive(signal, from: route) }
            return
        }
        guard !isDuplicate(signal, from: route) else { return }
        if relay.staysHere(signal) {
            performShortcut(signal, from: route)
            return
        }
        let isHeldBack = holdsBack(signal, relay.outgoing(signal.flags)), events = isHeldBack ? [] : relay.relay(signal)
        switch signal.kind {
        case .modifier: isPrefixHeld = relay.holdsPrefix(signal.flags)
        // 按着 ⌃⌥⌘ 在那台 Mac 上用的，也不是要叫出工具条。
        case .press: isPrefixHeld = false
        case .capsLock:
            seesCapsLockKey = true
            restoreLocalKeyboardSoon()
        // 我们改回去也会引起翻转，那次不算。
        case .capsLockFlip where !seesCapsLockKey && signal.flags.contains(.capsLock) != localKeyboard.isCapsLockOn:
            restoreLocalKeyboardSoon(onlySawFlip: true)
        default: break
        }
        if isHeldBack || !events.isEmpty { remember(signal, from: route) }
        events.forEach(onInput)
    }

    /// 返回这个键派没派用场。
    @discardableResult private func performShortcut(_ signal: KeySignal, from route: Route) -> Bool {
        guard let shortcut = PeaceDeskShortcut(keyCode: signal.code) else { return false }
        // 按住不放会一直重复，进出小窗却只该有一次。停下控制之后，另一条路上的同一次也还会到。
        guard signal.kind == .press(isRepeat: false), !isDuplicate(signal, from: route) else { return true }
        remember(signal, from: route)
        isPrefixHeld = false
        if shortcut == .releaseKeyboard { isControlling = false } else { onShortcut(shortcut) }
        return true
    }

    private func remember(_ signal: KeySignal, from route: Route) {
        // 一次停顿里打不出这么多字，够认出重复的了。
        if !signal.isRelease { Self.recentPresses = Self.recentPresses.suffix(63) + [(route, signal)] }
    }

    /// 截获的回调停得太久，系统会不等它，把同一个按键照样交给应用，于是两条路各来一次。
    /// 抬起多来一次无害，漏掉却会卡键，所以只挡按下。
    private func isDuplicate(_ signal: KeySignal, from route: Route) -> Bool {
        !signal.isRelease && Self.recentPresses.contains {
            // 时刻可能经过一次浮点换算，差出一点点。
            $0.route != route && $0.signal.code == signal.code && max($0.signal.time, signal.time) - min($0.signal.time, signal.time) < 1_000
        }
    }

    private func updateCapture() {
        let isWanted = isActive && capturesSystemShortcuts, isAllowed = isWanted && !isMenuOpen && system.isCaptureAllowed()
        if let current = capture, !isAllowed || current.hasFailed.load(ordering: .relaxed) {
            current.stop()
            capture = nil
            // 换成从视图来，那边看不看得到这个键要重新认。
            seesCapsLockKey = false
        }
        // 没有授权时不能去建，系统会弹提示。
        if isAllowed, capture == nil {
            capture = system.startCapture { [weak self] in self?.receive($0, from: .capture) }
        }
        // 只是让菜单用一会儿，提示不用跟着变。
        if isWanted, isMenuOpen { return }
        hint = !isWanted ? nil : capture == nil ? (system.isLimitedToChosenApps() ? .onlyChosenAppsAllowed : .shortcutsStayLocal) : system.isSecureInputActive() ? .secureInputActive : nil
    }

    // MARK: 本机的大写锁定和输入法

    /// 短按时马上就变，长按时要过一会儿才锁定，所以核对两次。
    ///
    /// - Parameter onlySawFlip: 只看到锁定翻了，没看到这个键。它的事件可能还在后面，等不到就是系统不给看，当成短按一次。
    private func restoreLocalKeyboardSoon(onlySawFlip: Bool = false) {
        restoration?.cancel()
        restoration = Task { [weak self] in
            for (delay, isTap) in [(0.1, onlySawFlip), (1.4, false)] {
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled, let self else { return }
                if isTap { [.capsLockKey(isDown: true), .capsLockKey(isDown: false)].forEach(onInput) }
                system.restoreLocalKeyboard(localKeyboard)
            }
            self?.restoration = nil
        }
    }

    // MARK: 光标

    public override func resetCursorRects() {
        let area = visiblePicture
        if isActive, !isPointerCovered, !area.isEmpty { addCursorRect(area, cursor: pictureCursor) }
    }

    private func refreshCursor() {
        // 鼠标在同一台的另一个画面上时先不排：最前面的窗口一排，系统看鼠标不在它里面，就把光标换回箭头了。
        if isPointerOnPicture || !siblings().contains(where: \.isPointerOnPicture) { window?.invalidateCursorRects(for: self) }
        // 拖动时系统不理会光标矩形，鼠标就在画面上时直接换掉。
        if isPointerOnPicture { (followsPointer && !isPointerCovered ? pictureCursor : .arrow).set() }
    }

    /// 光标还给本机。以后收不到鼠标的移动了：放大着的画面不能一直挪下去，下次开始控制时它可能也不在画面上了。
    private func letGoOfPointer() {
        magnifier?.pointerLeft()
        if isPointerOnPicture { NSCursor.arrow.set() }
        isPointerOnPicture = false
    }
}

extension RemoteScreenView.System {
    @MainActor static var live: Self {
        Self(
            isFocused: { $0.isKeyWindow },
            // 问的是键盘本身，截获吞掉事件不影响它。
            isKeyPressed: { CGEventSource.keyState(.hidSystemState, key: $0) },
            pressedButtons: { NSEvent.pressedMouseButtons },
            isSecureInputActive: { IsSecureEventInputEnabled() },
            isCaptureAllowed: { AccessibilityPermission.isGranted },
            isLimitedToChosenApps: { AccessibilityPermission.isLimitedToChosenApps },
            startCapture: { receive in
                let capture = KeyboardCapture(receive: receive)
                return capture.start() ? capture : nil
            },
            localKeyboard: { .current() },
            restoreLocalKeyboard: { $0.restore() })
    }
}

private extension ScrollDelta {
    /// 停在这里的话，要补上哪一次才算完整。已经结束的，和没有相位的滚轮，不用补。
    var ending: ScrollDelta? {
        switch (CGScrollPhase(rawValue: UInt32(phase)), CGMomentumScrollPhase(rawValue: UInt32(momentumPhase))) {
        case (_, .begin), (_, .continuous): ScrollDelta(x: 0, y: 0, isPrecise: true, momentumPhase: UInt8(CGMomentumScrollPhase.end.rawValue))
        case (.began, _), (.changed, _), (.mayBegin, _): ScrollDelta(x: 0, y: 0, isPrecise: true, phase: UInt8(CGScrollPhase.ended.rawValue))
        default: nil
        }
    }
}

import AppKit
import PeaceDeskCore
import PeaceDeskLink

/// 远程终端的窗口，一个窗口就是一个标签页。
///
/// 开着的窗口自己留住自己，调用方不用保存。关掉窗口只断开 ssh，被控端上的会话还在，下次打开会接上；要真正结束就在里面输入 `exit`。
public final class TerminalWindowController: NSWindowController, NSWindowDelegate {
    private(set) static var openWindows: Set<TerminalWindowController> = []

    /// 已经开着的那个。有好几个标签页时，是正显示着的那个。
    static func openWindow(to host: DeviceID) -> TerminalWindowController? {
        let windows = openWindows.filter { $0.host == host }
        return NSApplication.shared.orderedWindows.lazy.compactMap { $0.windowController as? TerminalWindowController }.first(where: windows.contains) ?? windows.first
    }

    let screen: RemoteTerminalView
    let connection: TerminalConnection
    let work: WorkWatch
    let session: String
    /// 打开链接之前问用户，测试里换掉。
    lazy var confirmLink: (URL, @escaping (Bool) -> Void) -> Void = { [weak self] address, decide in
        guard let self, let window, window.attachedSheet == nil else { return }
        Self.alert(for: address, from: hostName).beginSheetModal(for: window) { decide($0 == .alertFirstButtonReturn) }
    }

    /// 响铃了，或者程序发来一句话。新开的标签页跟着用这一个。
    var onBell: (_ terminal: TerminalWindowController, _ words: @escaping () -> String) -> Void = { _, _ in }
    /// 里面忙了一阵，停下来了。新开的标签页也跟着用这一个。
    var onStop: (_ terminal: TerminalWindowController) -> Void = { _ in }
    /// 程序给窗口起的标题，没有就是空的。
    private(set) var programTitle = ""

    let host: DeviceID
    let hostName: String
    private let anotherTab: () -> TerminalWindowController
    private let statusBar = StatusBar()
    private let statusLabel = NSTextField(labelWithString: "")
    private let statusButton = NSButton(title: "", target: nil, action: nil)

    /// - Parameters:
    ///   - hostName: 显示在标题里，给人看的。
    ///   - agent: 整个应用共用一个。
    ///   - clock: 用来看里面的活停了没有。这台 Mac 睡着的时间不能算，不然一醒来就会说它停了。
    ///   - allowsClipboardWrite: 远端程序要写剪贴板时问一次，剪贴板同步开着才返回 true。读剪贴板一律不行。
    ///   - openLink: 用户确认之后才会调用，只会是 http 或 https。
    ///   - makeShell: 参数是会话名。每次连接和重连前都会调用，要返回当时最新的地址和授权状态；抛出的错误会显示在窗口里，稍后再试。
    public init(host: DeviceID, hostName: String, agent: SSHAgent, sshPath: String = "/usr/bin/ssh", pasteboard: NSPasteboard = .general, clock: any Clock<Duration> = SuspendingClock(),
                allowsClipboardWrite: @escaping () -> Bool, openLink: @escaping (URL) -> Void = { NSWorkspace.shared.open($0) },
                makeShell: @escaping (_ session: String) throws -> RemoteShell) {
        let used = Self.openWindows.filter { $0.host == host }.map(\.session)
        let session = String((1...).first { !used.contains(String($0)) }!)
        self.host = host
        self.hostName = hostName
        self.session = session
        anotherTab = {
            TerminalWindowController(host: host, hostName: hostName, agent: agent, sshPath: sshPath, pasteboard: pasteboard, clock: clock,
                                     allowsClipboardWrite: allowsClipboardWrite, openLink: openLink, makeShell: makeShell)
        }
        screen = RemoteTerminalView(pasteboard: pasteboard, allowsClipboardWrite: allowsClipboardWrite)
        let feeder = screen.feedSender, work = WorkWatch(clock: clock)
        self.work = work
        connection = TerminalConnection(agent: agent, sshPath: sshPath, makeShell: { try makeShell(session) }) {
            work.received($0.count)
            feeder.feed(byteArray: $0)
        }
        let window = TerminalWindow(contentRect: NSRect(x: 0, y: 0, width: 820, height: 520), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: true)
        super.init(window: window)
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.tabbingMode = .preferred
        window.tabbingIdentifier = "peacedesk.terminal.\(host)"
        window.contentMinSize = NSSize(width: 320, height: 160)
        // 文字离窗口边有一点空，空出来的地方和终端同色。
        window.backgroundColor = .textBackgroundColor
        window.center()
        layOut(in: window)
        showTitle("")
        show(.connecting)
        screen.onInput = { [connection] in connection.send($0) }
        screen.onTyping = { [work] in work.startOver() }
        screen.onResize = { [connection, work] in
            work.willRedraw()
            connection.resize(columns: $0, rows: $1)
        }
        screen.onTitle = { [weak self] in self?.showTitle($0) }
        screen.onBell = { [weak self] words in if let self { onBell(self, words) } }
        screen.onLink = { [weak self] address in self?.confirmLink(address) { if $0 { openLink(address) } } }
        connection.onStatus = { [weak self] in self?.show($0) }
        work.onStop = { [weak self] in if let self { onStop(self) } }
        connection.resize(columns: screen.terminalDimensions.cols, rows: screen.terminalDimensions.rows)
        Self.openWindows.insert(self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("不从 nib 加载") }

    public override func showWindow(_ sender: Any?) {
        // 关过的窗口不再绘制，会话号也可能给了别的标签页，所以换一个新的。
        guard Self.openWindows.contains(self) else { return makeTab().showWindow(sender) }
        if window?.isMiniaturized == true { window?.deminiaturize(sender) }
        super.showWindow(sender)
        window?.makeFirstResponder(screen)
        connection.connect()
    }

    public func windowWillClose(_ notification: Notification) {
        connection.stop()
        work.startOver()
        screen.updateUiClosed()
        Self.openWindows.remove(self)
    }

    /// 走开之前正看着。那时已经停了的，不用再告诉他。
    public func windowDidResignMain(_ notification: Notification) { work.personKnows() }

    // MARK: 标签页

    func makeTab() -> TerminalWindowController {
        let tab = anotherTab()
        tab.onBell = onBell
        tab.onStop = onStop
        tab.screen.font = screen.font
        return tab
    }

    /// 标签栏上的加号、⌘T，以及主菜单里动作是 `newWindowForTab:` 的项都会走到这里。
    public override func newWindowForTab(_ sender: Any?) {
        let tab = makeTab()
        if let window, let added = tab.window { window.addTabbedWindow(added, ordered: .above) }
        tab.showWindow(sender)
    }

    // MARK: 快捷键和滑动

    /// 在窗口里处理，不依赖主菜单里有没有这几项。
    fileprivate func performShortcut(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control]), key = event.charactersIgnoringModifiers
        guard modifiers == .command || (modifiers == [.command, .shift] && key == "+") else { return false }
        let isTyping = window?.firstResponder === screen
        switch key {
        // 焦点在查找栏里时不能抢，否则剪贴板的内容会发到远端去。
        case "c" where isTyping: screen.copy(self)
        case "v" where isTyping: screen.paste(self)
        case "a" where isTyping: screen.selectAll(self)
        case "t": newWindowForTab(self)
        case "w": window?.performClose(self)
        case "=", "+": setFontSize(screen.font.pointSize + 1)
        case "-": setFontSize(screen.font.pointSize - 1)
        case "0": setFontSize(RemoteTerminalView.defaultFontSize)
        default: return false
        }
        return true
    }

    fileprivate func scrollTmux(_ event: NSEvent) -> Bool {
        window?.contentView?.hitTest(event.locationInWindow)?.isDescendant(of: screen) == true && screen.scrollTmux(with: event)
    }

    private func setFontSize(_ size: CGFloat) {
        TerminalFont.shared.setSize(size)
        Self.applyFont()
    }

    // MARK: 显示

    var statusText: String? { statusBar.isHidden ? nil : statusLabel.stringValue }
    var statusButtonTitle: String? { statusBar.isHidden || statusButton.isHidden ? nil : statusButton.title }

    private func show(_ status: TerminalConnection.Status) {
        // 断开了不是停下来，刚接上时的整屏重画也不是在忙。
        work.startOver()
        // 断着的时候打的字都丢了，「回到最下面」也在里面。自己连回去以后那边还翻着，接着打的一行会只有后半截到得了 shell。
        if status == .connecting { screen.isLookingBack = true }
        let (text, action): (String, String?) = switch status {
        case .connecting: (String(localized: "正在连接…"), nil)
        case .connected: ("", nil)
        case .waiting(let reason, let seconds): (String(localized: "\(reason)，\(seconds) 秒后重连"), String(localized: "立即重连"))
        case .stopped(let reason): (reason, String(localized: "重新连接"))
        }
        statusBar.isHidden = status == .connected
        statusLabel.stringValue = text
        statusLabel.toolTip = text
        statusButton.isHidden = action == nil
        statusButton.title = action ?? ""
    }

    @objc private func reconnect(_ sender: Any?) { connection.connect() }

    /// 始终带上是哪台 Mac：后半段远端能改，不能让它冒充本机的窗口。
    private func showTitle(_ title: String) {
        programTitle = title
        window?.title = "\(hostName) — \(title.isEmpty ? String(localized: "终端 \(session)") : title)"
    }

    private func layOut(in window: NSWindow) {
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        statusButton.target = self
        statusButton.action = #selector(reconnect)
        statusButton.controlSize = .small
        // 点完按钮，按键还应该进终端。
        statusButton.refusesFirstResponder = true
        statusBar.addArrangedSubview(statusLabel)
        statusBar.addArrangedSubview(statusButton)
        // 文字占满剩下的宽度，按钮就靠右。
        statusBar.distribution = .fill
        statusLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        statusBar.edgeInsets = NSEdgeInsets(top: 6, left: 12, bottom: 6, right: 12)

        let content = NSView()
        for view in [screen, statusBar] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            screen.topAnchor.constraint(equalTo: content.topAnchor, constant: 4),
            screen.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 6),
            screen.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -2),
            screen.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -4),
            // 盖在终端上面而不是挤它：一挤行数就变，断线重连时画面会跟着跳。
            statusBar.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            statusBar.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            statusBar.bottomAnchor.constraint(equalTo: content.bottomAnchor)
        ])
        window.contentView = content
        window.initialFirstResponder = screen
        window.layoutIfNeeded()
    }

    /// 地址完整显示，放在能滚动的框里，再长也不会把按钮挤出屏幕。
    static func alert(for address: URL, from hostName: String) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = String(localized: "在这台 Mac 上打开这个链接？")
        alert.informativeText = String(localized: "链接来自「\(hostName)」的终端，显示的文字和实际地址可能不一样，请核对下面的地址。")
        let scroll = NSTextView.scrollableTextView()
        scroll.frame = NSRect(x: 0, y: 0, width: 420, height: 72)
        scroll.borderType = .bezelBorder
        if let text = scroll.documentView as? NSTextView {
            text.string = address.absoluteString
            text.isEditable = false
            text.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        }
        alert.accessoryView = scroll
        alert.addButton(withTitle: String(localized: "打开"))
        alert.addButton(withTitle: String(localized: "取消"))
        return alert
    }
}

/// 窗口底部的提示条。
private final class StatusBar: NSStackView {
    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        bounds.fill()
        NSColor.separatorColor.setFill()
        NSRect(x: 0, y: bounds.maxY - 1, width: bounds.width, height: 1).fill(using: .sourceOver)
    }
}

/// SwiftTerm 的视图不让子类改快捷键和滑动的处理，所以在窗口这一层先拦下来。
private final class TerminalWindow: NSWindow {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        (windowController as? TerminalWindowController)?.performShortcut(event) == true || super.performKeyEquivalent(with: event)
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .scrollWheel, (windowController as? TerminalWindowController)?.scrollTmux(event) == true { return }
        super.sendEvent(event)
    }
}

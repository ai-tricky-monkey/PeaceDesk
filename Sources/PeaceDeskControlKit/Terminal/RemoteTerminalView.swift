import AppKit
import PeaceDeskCore
import SwiftTerm

/// 显示远端画面。远端输出的内容不可信，凡是会碰到这台 Mac 的控制序列都在这里拦下。
///
/// 不用 SwiftTerm 现成的 `LocalProcessTerminalView`：它会把系统剪贴板的内容交给远端，而且不能在子类里改。
final class RemoteTerminalView: TerminalView, TerminalViewDelegate {
    /// 要发给远端的字节：用户的输入，以及终端对查询的应答。
    var onInput: (ArraySlice<UInt8>) -> Void = { _ in }
    /// 人敲了键、粘贴了东西，或者在 tmux 里翻了前面的输出。终端自己的应答不算。
    var onTyping: () -> Void = {}
    var onResize: (_ columns: Int, _ rows: Int) -> Void = { _, _ in }
    var onTitle: (String) -> Void = { _ in }
    /// 响铃了，或者程序发来一句话。只是响铃就是空的。话要用到时才清理：远端一秒能发几万句，都在主线程上清理，界面就动不了了。
    var onBell: (_ words: @escaping () -> String) -> Void = { _ in }
    /// 用户点了网页链接。还没有问过用户。
    var onLink: (URL) -> Void = { _ in }

    static let defaultFontSize: CGFloat = 13

    private let pasteboard: NSPasteboard
    private let allowsClipboardWrite: () -> Bool
    /// 现在是在我们开的 tmux 里。
    private(set) var isInTmux = false
    private var tmuxNotices: TerminalOscObservation?
    /// 那边可能正翻着前面的输出：往上翻过，或者重新连过，还没有打过字。
    var isLookingBack = false
    /// 触控板一次只挪几个点，攒够一行才翻。
    private var pendingLines: CGFloat = 0

    init(pasteboard: NSPasteboard, allowsClipboardWrite: @escaping () -> Bool) {
        self.pasteboard = pasteboard
        self.allowsClipboardWrite = allowsClipboardWrite
        var options = TerminalOptions.default
        // 能逐格把屏幕读回去。SwiftTerm 的调试版默认开着。
        options.enableRectangularAreaChecksum = false
        // 图片协议都关掉：tmux 和 screen 本来就不转发，留着只是多一处解析不可信数据的代码。
        options.enableSixelReported = false
        options.kittyGraphics.storageLimitBytesPerScreen = 0
        options.inlineImages.maximumPixelDimension = 0
        options.kittyClipboardPolicy = []
        options.featureReport = nil
        options.maximumOscBytes = 1 << 20
        options.scrollback = TerminalScrollback.limit
        super.init(frame: .zero, font: TerminalFont.shared.current, options: options)
        terminalDelegate = self
        tmuxNotices = observeOscEvents(codes: [TerminalScrollback.noticeCode]) { [weak self] notice in
            DispatchQueue.main.async { [weak self] in self?.isInTmux = !notice.payload.isEmpty }
        }
        // 默认会响系统提示音，远端可以一直响。
        bellStyle = .visual
        // 终端的 16 种颜色是给一种底色配的，换一种底色，亮黄、深蓝这些就看不清了。
        minimumContrastRatio = 4.5
        useSystemColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("不从 nib 加载") }

    // MARK: 深浅色

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        useSystemColors()
    }

    /// SwiftTerm 刚建好时固定是灰字黑底。给它系统的动态颜色，它也只记住当时算出来的那个值，所以每次切换都要重设。
    private func useSystemColors() { effectiveAppearance.performAsCurrentDrawingAppearance(configureNativeColors) }

    // MARK: 往上翻

    /// 在 tmux 里滑动。不归它管的返回 false，由 SwiftTerm 自己来：没有占着整个屏幕的，翻留在这边的输出；程序要鼠标的，交给程序。
    func scrollTmux(with event: NSEvent) -> Bool {
        guard isInTmux, let state = terminalInputStateSnapshot(), state.isAlternateBuffer, state.mouseMode == .off else { return false }
        var lines = event.scrollingDeltaY
        if event.hasPreciseScrollingDeltas {
            pendingLines += lines / (getOptimalFrameSize().height / CGFloat(state.dimensions.rows))
            lines = pendingLines.rounded(.towardZero)
            pendingLines -= lines
        } else {
            // 鼠标滚轮慢慢拨一格不到一行，也不能没有动静。
            lines.round(.awayFromZero)
        }
        guard lines != 0 else { return true }
        // 翻一下那边就重画一屏，翻上去以后里面出的又传不过来：看里面的活停没停，要从头数起。
        onTyping()
        if lines > 0 { isLookingBack = true }
        press(lines > 0 ? .back : .forward, times: Int(abs(lines)))
        return true
    }

    private func press(_ key: TerminalScrollback.TmuxKey, times: Int = 1) { onInput(Array(String(repeating: key.bytes, count: times).utf8)[...]) }

    // MARK: 用户的复制和粘贴

    override func copy(_ sender: Any) {
        guard let text = getSelection(), !text.isEmpty else { return }
        writeToPasteboard(text)
    }

    override func paste(_ sender: Any) {
        // `pasteText` 会去掉控制字符，并按远端的要求加上粘贴标记。
        guard let text = pasteboard.string(forType: .string), !text.isEmpty else { return }
        // SwiftTerm 把粘贴的当成终端自己发的，不经过下面那个 `send`。
        startTyping()
        pasteText(text)
    }

    private func writeToPasteboard(_ text: String) {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    // MARK: 远端的控制序列

    /// 一律不答。答了，远端任何程序都能读到刚在这台 Mac 上复制的内容。
    func clipboardRead(source: TerminalView) -> Data? { nil }

    func clipboardCopy(source: TerminalView, content: Data) {
        guard allowsClipboardWrite(), let text = String(data: content, encoding: .utf8), !text.isEmpty else { return }
        writeToPasteboard(text)
    }

    func setTerminalTitle(source: TerminalView, title: String) { onTitle(Self.cleaned(title, limit: 80)) }

    /// 去掉控制字符和看不见的格式字符：它们能把文字倒过来显示，冒充别的内容。
    nonisolated static func cleaned(_ text: some StringProtocol, limit: Int) -> String {
        String(text.unicodeScalars.lazy.filter { ![.control, .format].contains($0.properties.generalCategory) }.prefix(limit).map(Character.init))
    }

    /// 只多说一声，画面照样自己闪。
    func bell(source: TerminalView, style: BellStyle) { onBell { "" } }

    /// 两段都是程序写的，合成一句。
    func notification(source: TerminalView, title: String, body: String) { onBell { [title, body].map(Self.oneLine).filter { !$0.isEmpty }.joined(separator: String(localized: "：")) } }

    /// 换行先变成空格再清理：直接去掉的话，前后两行会粘在一起。
    private nonisolated static func oneLine(_ text: String) -> String {
        String(text.unicodeScalars.prefix(4_000).map { $0.properties.isWhitespace ? " " : Character($0) }).asLabel.split(separator: " ").joined(separator: " ")
    }

    // MARK: 链接

    func requestOpenLink(source: TerminalView, request: TerminalLinkRequest) {
        if let address = Self.webAddress(request.link) { onLink(address) }
    }

    /// 只认 http 和 https。带用户名的也不要，「https://apple.com@evil.com」其实是去 evil.com。
    static func webAddress(_ link: String) -> URL? {
        guard link.utf8.count <= 4_096, let parts = URLComponents(string: link), ["http", "https"].contains(parts.scheme?.lowercased()),
              parts.user == nil, parts.password == nil, let host = parts.host, !host.isEmpty else { return nil }
        return parts.url
    }

    override func pointerShowsHand(overLink link: String, isExplicit: Bool) -> Bool { Self.webAddress(link) != nil }

    /// 远端的路径在这台 Mac 上没有意义，也不能让远端借此打开本机文件。
    override func resolveLocalLink(_ link: String, shellDirectory: URL?) -> TerminalLocalLinkResolution { .blocked }

    // MARK: 转交

    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        startTyping()
        onInput(data)
    }

    /// 翻着的时候打字，先回到最下面。不然这些字是给 tmux 的命令，到不了 shell。
    private func startTyping() {
        onTyping()
        guard isLookingBack, isInTmux else { return }
        isLookingBack = false
        press(.leave)
    }

    /// 终端自己发的：对查询的应答、鼠标、得到和失去焦点。SwiftTerm 默认把它们也交给上面那个，就分不出是不是人敲的了。
    nonisolated override func send(source: Terminal, data: ArraySlice<UInt8>) {
        let answer = Array(data)
        DispatchQueue.main.async { [weak self] in self?.onInput(answer[...]) }
    }

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) { onResize(newCols, newRows) }
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func scrolled(source: TerminalView, position: Double) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
}

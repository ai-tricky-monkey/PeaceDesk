import AppKit
import PeaceDeskCore
import PeaceDeskLink
import SwiftUI

/// 「我的 Mac」：配对过的、附近还没配对的，配对也在这里做。大小跟着内容走，不让人自己拉。
@MainActor public final class ControllerWindowController: NSWindowController, NSWindowDelegate {
    let state: DevicesWindowState
    private let privateNetworkAddresses: () -> [String]
    private var follower: ModelFollower?
    private var pairingFollower: ModelFollower?
    private var isWatchingReach = false

    public convenience init(model: ControllerModel) { self.init(model: model, privateNetworkAddresses: LocalNetwork.privateNetworkAddresses) }

    init(model: ControllerModel, privateNetworkAddresses: @escaping () -> [String], isAppInFront: @escaping () -> Bool = { NSApp.isActive }) {
        let state = DevicesWindowState(model: model, isAppInFront: isAppInFront)
        self.state = state
        self.privateNetworkAddresses = privateNetworkAddresses
        let window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView], backing: .buffered, defer: true)
        let content = NSHostingController(rootView: ControllerView(state: state))
        // 内容变高变矮，系统会按它改窗口，顶边不动。
        content.sizingOptions = .preferredContentSize
        window.contentViewController = content
        // 刚装上时窗口是 0×0，给个大小排一次，内容才说得出自己要多大。等系统来改就晚了：窗口会先显示成别的样子再跳一下。
        window.setContentSize(NSSize(width: 420, height: 420))
        window.layoutIfNeeded()
        window.setContentSize(content.preferredContentSize)
        window.title = String(localized: "我的 Mac")
        window.titlebarSeparatorStyle = .none
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        // 菜单里本来就有一项专门打开它。
        window.isExcludedFromWindowsMenu = true
        window.center()

        let add = NSTitlebarAccessoryViewController(), button = Button { state.pairByAddress() } label: { Image(systemName: "plus") }
        add.view = NSHostingView(rootView: button.buttonStyle(.accessoryBar).help("配对另一台 Mac").accessibilityLabel("配对另一台 Mac").padding(.trailing, 8))
        add.view.setFrameSize(add.view.fittingSize)
        add.layoutAttribute = .trailing
        window.addTitlebarAccessoryViewController(add)
        super.init(window: window)
        window.delegate = self
        shouldCascadeWindows = false
        windowFrameAutosaveName = "PeaceDeskDevices"
        follower = ModelFollower { [weak window, weak add] in
            // 只有一台时像「关于本机」，标题栏里什么都不写。排成行时内容会滚到标题底下，标题栏要有底。
            window?.titleVisibility = state.page == .list ? .visible : .hidden
            window?.titlebarAppearsTransparent = state.page != .list
            add?.view.isHidden = state.page == .searching || state.page == .pairing
        }
        pairingFollower = ModelFollower { state.connectIfPairedInFront() }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    public override func showWindow(_ sender: Any?) {
        if window?.isMiniaturized == true { window?.deminiaturize(sender) }
        super.showWindow(sender)
    }

    public func windowDidBecomeKey(_ notification: Notification) {
        state.isOnPrivateNetwork = !privateNetworkAddresses().isEmpty
        watchReach(true)
    }

    public func windowDidResignKey(_ notification: Notification) {
        watchReach(false)
        state.linkProblem = nil
    }

    /// 配到一半关了窗口，就是不配了。
    public func windowWillClose(_ notification: Notification) {
        watchReach(false)
        state.closePairing()
        state.linkProblem = nil
    }

    /// 窗口在前面时才去试连不连得上，看不见的时候不费网络。
    private func watchReach(_ watches: Bool) {
        guard watches != isWatchingReach else { return }
        isWatchingReach = watches
        state.model.perform(.watchReach(watches))
    }
}

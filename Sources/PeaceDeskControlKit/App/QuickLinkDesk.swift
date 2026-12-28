import AppKit
import PeaceDeskCore
import PeaceDeskLink

/// 点开的快捷网址都送到这里：找到是哪一台，问一句，再去连。
@MainActor final class QuickLinkDesk {
    enum Answer { case cancelled, agreed(trusts: Bool) }

    /// 名单读出来之前就到的。点网址启动应用时，网址比「启动完成」先到。
    private var waiting: [URL] = []
    private var model: ControllerModel?
    private var isAsking = false
    private let ask: (QuickLinkQuestion, @escaping @MainActor (Answer) -> Void) -> Void
    private let hasOpenWindow: () -> Bool
    private let showDevices: (_ problem: String?) -> Void

    /// - Parameter showDevices: 把「我的 Mac」带到前面，有话就写在它顶上。
    init(ask: @escaping (QuickLinkQuestion, @escaping @MainActor (Answer) -> Void) -> Void = { $0.ask($1) },
         hasOpenWindow: @escaping () -> Bool = { QuickLinkDesk.hasOpenWindow() }, showDevices: @escaping (_ problem: String?) -> Void) {
        self.ask = ask
        self.hasOpenWindow = hasOpenWindow
        self.showDevices = showDevices
    }

    /// 有没有人看得到、或者能从程序坞里放出来的窗口。
    static func hasOpenWindow() -> Bool { NSApp.windows.contains { $0.isMiniaturized || $0.isVisible && $0.canBecomeMain } }

    /// 名单读出来了，把等着的办掉。返回有没有等着的：有就是点网址打开的应用，开哪个窗口由网址定，不能再去连平常那台。
    @discardableResult func start(_ model: ControllerModel) -> Bool {
        self.model = model
        let early = waiting
        waiting = []
        open(early)
        return !early.isEmpty
    }

    /// 这一份不往下跑了，等着的都交出去。
    func takeWaiting() -> [URL] {
        defer { waiting = [] }
        return waiting
    }

    func open(_ links: [URL]) {
        guard let model else { return waiting += links }
        for link in links { open(link, in: model) }
    }

    private func open(_ url: URL, in model: ControllerModel) {
        // 网页一秒能打开几百个。眼前这句还没答，后来的都不算，不然会叠起来，还可能答错了那个。
        guard !isAsking else { return }
        guard let link = QuickLink(url) else { return showDevices(String(localized: "看不懂这个快捷网址。") + (model.hosts.isEmpty ? "" : String(localized: "\n从那台 Mac 的「⋯」里再拷一次。"))) }
        let hosts = link.hosts(in: model.hosts)
        guard let host = hosts.first else {
            // 没配对过的可能就列在同一个窗口里，不能说没有这台 Mac。
            return showDevices(String(localized: "配对过的 Mac 里没有叫「\(link.target.shortened(to: 40))」的。") + (model.hosts.isEmpty ? "" : String(localized: "\n改过名，或者重新配对过，就从它的「⋯」里再拷一次快捷网址。")))
        }
        guard hosts.count == 1 else { return showDevices(String(localized: "有 \(hosts.count) 台 Mac 都叫「\(host.name.asLabel.shortened(to: 40))」，在下面选一台。\n从「⋯」里拷的快捷网址不会认错。")) }
        // 不再问的，只有从「⋯」里拷出去的那种，里面写的是编号。名字谁都猜得中，网页上的陌生人也能写一个「Mac mini」。
        let isCopied = link.names(host.id)
        guard !(isCopied && host.trustsQuickLinks == true), !isOpen(link.action, on: host.id, in: model) else { return go(link.action, on: host.id, in: model) }
        isAsking = true
        ask(QuickLinkQuestion(action: link.action, hostName: host.name, canBeTrusted: isCopied)) { [self] answer in
            isAsking = false
            guard case .agreed(let trusts) = answer else { return showDevicesIfNothingIsOpen() }
            if trusts { model.perform(.setTrustsQuickLinks(host.id, true)) }
            go(link.action, on: host.id, in: model)
        }
    }

    /// 已经开着的只是带到前面，谁也不会被顶掉，不用问。
    private func isOpen(_ action: QuickLink.Action, on host: DeviceID, in model: ControllerModel) -> Bool {
        switch action {
        case .terminal: TerminalWindowController.openWindow(to: host) != nil
        case .connect:
            switch model.sessions[host]?.phase {
            case .connecting, .connected, .reconnecting: true
            case .ended, nil: false
            }
        }
    }

    private func go(_ action: QuickLink.Action, on host: DeviceID, in model: ControllerModel) {
        switch action {
        case .connect: model.perform(.connect(host))
        case .terminal: model.perform(.openTerminal(host))
        }
        showDevicesIfNothingIsOpen()
    }

    /// 应用可能就是这个网址打开的。人取消了，或者窗口没开成，屏幕上就什么都没有，像是坏了。
    private func showDevicesIfNothingIsOpen() { if !hasOpenWindow() { showDevices(nil) } }
}

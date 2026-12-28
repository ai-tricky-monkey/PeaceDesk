import AppKit
import PeaceDeskCore

/// 菜单栏图标点开的菜单。
///
/// 菜单开着的时候，每一项的位置不变，只改文字和能不能点。那台 Mac 可能正好自己断开，如果这时少了一项、下面的顶上来，
/// 正要点「断开」的人就会点到「停止接受连接」；人在外面时，这等于把自己关在门外。
@MainActor final class HostMenu: NSObject, NSMenuDelegate {
    let menu = NSMenu()
    private(set) var header: NSMenuItem!
    private var disconnect: NSMenuItem!
    private var accepting: NSMenuItem!
    private var uninstall: NSMenuItem!
    private let checkForUpdates: NSMenuItem?

    private let model: HostModel
    private let now: () -> Date
    private var timer: Timer?
    private lazy var continueTerminal = ContinueTerminalItem(model: model)

    init(model: HostModel, now: @escaping () -> Date = { .now }, openWindow: @escaping (HostPage) -> Void) {
        self.model = model
        self.now = now
        checkForUpdates = model.updates.map { updates in MenuAction(updates.menuTitle) { updates.checkAndTell() } }
        super.init()
        header = MenuAction("") { openWindow(.home) }
        disconnect = MenuAction(String(localized: "断开")) { model.perform(.disconnectController) }
        disconnect.subtitle = String(localized: "想再连，要在那台 Mac 上点「连接」")
        accepting = MenuAction("") { model.perform(model.isAccepting ? .stopAccepting : .resumeAccepting) }
        let pairing = MenuAction(String(localized: "配对新的 Mac…")) {
            model.startPairing()
            openWindow(.pairing)
        }
        uninstall = MenuAction(String(localized: "卸载 PeaceDeskHost…")) { model.perform(.uninstall) }
        menu.items = [header, .separator(), disconnect, accepting, pairing, .separator(), MenuAction(String(localized: "打开 PeaceDeskHost")) { openWindow(.home) }] + [checkForUpdates].compactMap(\.self)
            // 和「退出」隔开：想点它时手一滑，不能点到「卸载」。
            + [uninstall, .separator(), MenuAction(String(localized: "退出 PeaceDeskHost")) { model.perform(.quit) }]
        menu.autoenablesItems = false
        menu.insertItem(continueTerminal, at: menu.index(of: pairing) + 1)
        menu.delegate = self
        menuNeedsUpdate(menu)
    }

    func refresh() {
        var standing = HostStanding(model)
        header.toolTip = standing.title
        if case .controlled(var controller) = standing {
            controller.name = controller.name.asName(upTo: 20)
            standing = .controlled(controller)
        }
        header.title = standing.title
        let extra = [model.controller?.duration(at: now()), model.issuesNotice].compactMap { $0 }
        header.subtitle = extra.isEmpty ? nil : extra.joined(separator: " · ")
        disconnect.isEnabled = model.controller != nil
        // 正在从外面控制的人点得到这个菜单。他一卸，就再也连不回来了。
        uninstall.isEnabled = model.controller == nil
        uninstall.toolTip = uninstall.isEnabled ? nil : String(localized: "断开以后，到这台 Mac 前面再卸载")
        accepting.title = model.isAccepting ? String(localized: "停止接受连接") : String(localized: "恢复接受连接")
        if let updates = model.updates, let checkForUpdates {
            (checkForUpdates.title, checkForUpdates.isEnabled) = (updates.menuTitle, updates.status != .checking)
        }
    }

    /// 「断开」只在被控制时才有。有没有它在打开的那一刻定下来，开着的时候不再变。
    func menuNeedsUpdate(_ menu: NSMenu) {
        disconnect.isHidden = model.controller == nil
        continueTerminal.update(at: now())
        refresh()
    }

    func menuWillOpen(_ menu: NSMenu) {
        // 刚开的终端可能还没查到。这次不变，下次打开就有了。
        model.perform(.lookForTerminals)
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.refresh() } }
        // 菜单开着时运行循环在另一种模式里，默认模式的定时器不走。
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func menuDidClose(_ menu: NSMenu) {
        timer?.invalidate()
        timer = nil
    }
}

/// 点了就运行一段代码的菜单项。
private final class MenuAction: NSMenuItem {
    private let run: () -> Void

    init(_ title: String, run: @escaping () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
    }

    @available(*, unavailable) required init(coder: NSCoder) { fatalError() }

    @objc private func fire() { run() }
}

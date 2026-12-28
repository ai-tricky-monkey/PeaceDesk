import AppKit
import PeaceDeskCore

/// 应用的主菜单。
@MainActor public enum ControllerMenu {
    /// 做好后交给 `install`。
    /// - Parameter showDevices: 把「我的 Mac」带到前面。
    public static func make(model: ControllerModel, showDevices: @escaping @MainActor () -> Void) -> NSMenu {
        let menu = GuardedMenu()
        menu.showNextMac = { [unowned menu] in
            if let remote = menu.keyWindow()?.windowController as? any ControllingWindow { remote.perform(.showNextMac) } else { model.perform(.showNextMac) }
        }
        // 「连接」里的几样，管的是最前面那个远程窗口连着的那台。
        let connected = { [unowned menu] in menu.session.flatMap { $0.phase == .connected ? $0 : nil } }
        menu.items = [
            submenu("PeaceDesk", [
                NSMenuItem(title: String(localized: "关于 PeaceDesk"), action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
            ] + updateItem(model.updates) + [
                .separator(), ClosureItem(String(localized: "设置…"), key: ",") { model.perform(.showSettings) }, .separator(),
                NSMenuItem(title: String(localized: "隐藏 PeaceDesk"), action: #selector(NSApplication.hide(_:)), keyEquivalent: "h"),
                NSMenuItem(title: String(localized: "隐藏其他"), action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h").with([.command, .option]),
                NSMenuItem(title: String(localized: "全部显示"), action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: ""), .separator(),
                NSMenuItem(title: String(localized: "退出 PeaceDesk"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
            ]),
            submenu(String(localized: "文件（菜单）", defaultValue: "文件"), [
                // 只有终端窗口认它，别的窗口在前面时系统会把它变灰。
                NSMenuItem(title: String(localized: "新建终端标签页"), action: #selector(NSResponder.newWindowForTab(_:)), keyEquivalent: "t"),
                NSMenuItem(title: String(localized: "关闭窗口"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
            ]),
            // 没有这一份，输入框里就不能拷贝粘贴。
            submenu(String(localized: "编辑"), [
                NSMenuItem(title: String(localized: "撤销"), action: Selector(("undo:")), keyEquivalent: "z"), NSMenuItem(title: String(localized: "重做"), action: Selector(("redo:")), keyEquivalent: "z").with([.command, .shift]), .separator(),
                NSMenuItem(title: String(localized: "剪切"), action: #selector(NSText.cut(_:)), keyEquivalent: "x"), NSMenuItem(title: String(localized: "拷贝"), action: #selector(NSText.copy(_:)), keyEquivalent: "c"),
                NSMenuItem(title: String(localized: "粘贴"), action: #selector(NSText.paste(_:)), keyEquivalent: "v"), NSMenuItem(title: String(localized: "全选"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"), .separator(),
                shortcut(String(localized: "拷贝这个画面"), .copyPicture, "c")
            ]),
            submenu(String(localized: "显示（菜单）", defaultValue: "显示"), [
                menu.screens, fullScreen("\r", PeaceDeskShortcut.menuPrefix), fullScreen("f", [.command, .control]).hidden(),
                shortcut(String(localized: "小窗"), .toggleMini, "m"), shortcut(String(localized: "画面回到原来大小"), .showWholePicture, "0"), shortcut(String(localized: "文件面板"), .toggleFiles, "f"), .separator(),
                // 这两项也只有终端窗口认。
                NSMenuItem(title: String(localized: "终端字体…"), action: #selector(TerminalWindowController.chooseTerminalFont(_:)), keyEquivalent: ""),
                NSMenuItem(title: String(localized: "用回系统字体"), action: #selector(TerminalWindowController.useSystemFont(_:)), keyEquivalent: "")
            ]),
            // 名字和工具栏上的「更多」里一样。电源那几样点错了收不回来，只放在那里。
            submenu(String(localized: "连接（菜单）", defaultValue: "连接"), [
                shortcut(String(localized: "打开终端"), .openTerminal, "t"), shortcut(String(localized: "把键盘收回来"), .releaseKeyboard, "\u{1B}"), .separator(),
                ClosureItem(String(localized: "共用剪贴板"), isOn: { [unowned menu] in menu.session.map(\.sharesClipboard) ?? false }, canRun: { connected()?.features.contains(.clipboard) == true }) { connected()?.toggleClipboardSharing() },
                shortcut(String(localized: "听那台 Mac 的声音"), .toggleSound, "s"),
                ClosureItem(String(localized: "切换那台的输入法"), canRun: { connected() != nil }) { connected()?.perform(.switchInputSource) }, .separator(),
                ClosureItem(String(localized: "锁屏"), canRun: { connected() != nil }) { connected()?.perform(.lockScreen) },
                ClosureItem(String(localized: "断开"), canRun: { [unowned menu] in menu.session?.hasEnded == false }) { [unowned menu] in menu.session?.perform(.disconnect) }
            ]),
            submenu(String(localized: "窗口"), [
                NSMenuItem(title: String(localized: "最小化"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m"), NSMenuItem(title: String(localized: "缩放"), action: #selector(NSWindow.performZoom(_:)), keyEquivalent: ""), .separator(),
                ClosureItem(String(localized: "我的 Mac"), key: "0", run: showDevices),
                ClosureItem(String(localized: "换到下一台 Mac"), key: "`", canRun: { model.canShowNextMac() }) { [unowned menu] in menu.showNextMac() }.with(PeaceDeskShortcut.menuPrefix),
                NSMenuItem(title: String(localized: "藏起所有 PeaceDesk 窗口"), action: #selector(NSApplication.hide(_:)), keyEquivalent: "h").with(PeaceDeskShortcut.menuPrefix), .separator(),
                NSMenuItem(title: String(localized: "前置全部窗口"), action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
            ]),
            submenu(String(localized: "帮助"), [
                ClosureItem(String(localized: "使用说明")) { model.perform(.openWebPage(.guide)) }, ClosureItem(String(localized: "常见问题")) { model.perform(.openWebPage(.commonQuestions)) }, .separator(),
                ClosureItem(String(localized: "反馈问题…")) { model.perform(.reportProblem) }
            ])
        ]
        (menu.windows, menu.help) = (menu.items.dropLast().last?.submenu, menu.items.last?.submenu)
        menu.screens.menu?.delegate = menu
        return menu
    }

    private static func updateItem(_ updates: UpdateWatch?) -> [NSMenuItem] {
        guard let updates else { return [] }
        return [ClosureItem(updates.menuTitle, currentTitle: { updates.menuTitle }, canRun: { updates.status != .checking }) { updates.checkAndTell() }]
    }

    /// 换上这份菜单，再告诉系统哪一栏是做什么的：它会把开着的窗口列在「窗口」的末尾，在「帮助」的开头放一个搜索框，别的菜单项也搜得到。
    public static func install(_ menu: NSMenu) {
        NSApp.mainMenu = menu
        guard let menu = menu as? GuardedMenu else { return }
        (NSApp.windowsMenu, NSApp.helpMenu) = (menu.windows, menu.help)
    }

    /// ⌃⌥⌘ 开头的。写在这里是给人找的，真正按的时候远程窗口的画面先收下。
    private static func shortcut(_ title: String, _ shortcut: PeaceDeskShortcut, _ key: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(RemoteWindowController.performShortcut(_:)), keyEquivalent: key).with(PeaceDeskShortcut.menuPrefix)
        item.representedObject = shortcut
        return item
    }

    /// 终端窗口也用它，所以交给最前面的窗口自己。
    private static func fullScreen(_ key: String, _ modifiers: NSEvent.ModifierFlags) -> NSMenuItem {
        NSMenuItem(title: String(localized: "进入全屏幕"), action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: key).with(modifiers)
    }

    private static func submenu(_ title: String, _ items: [NSMenuItem]) -> NSMenuItem {
        let item = NSMenuItem(), menu = NSMenu(title: title)
        menu.items = items
        item.submenu = menu
        return item
    }

    /// 控制那台 Mac 时不抢按键。
    ///
    /// 带 ⌘ 的按键，系统先问窗口里的画面，画面没收下才问主菜单，都不认就当普通按键再交给画面。所以远程窗口在最前面、又正在控制时，
    /// 整个菜单都说「不是我的」：画面哪怕漏掉一个 ⌘Q，也不会退掉本机的应用。例外是 ⌃⌥⌘ 开头的：都不认的话窗口会把它扔掉，人就出不来了。
    /// 刚断线的那一下也不收：人正在给那台 Mac 按 ⌘W、⌘Q，收了就会关掉远程窗口，或者退出整个应用。
    final class GuardedMenu: NSMenu, NSMenuDelegate {
        var keyWindow: @MainActor () -> NSWindow? = { NSApp.keyWindow }
        fileprivate var windows: NSMenu?, help: NSMenu?
        fileprivate var showNextMac: @MainActor () -> Void = {}
        /// 最前面那个远程窗口连着的那台 Mac。
        @MainActor fileprivate var session: RemoteSessionModel? { (keyWindow()?.windowController as? any ControllingWindow)?.model }
        /// 那台 Mac 有几块屏，要到打开菜单时才知道。
        fileprivate let screens = NSMenuItem(title: String(localized: "屏幕"), action: nil, keyEquivalent: "")

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            if PeaceDeskShortcut.isMistakenByMenus(event) { return false }
            let modifiers = ModifierFlags(rawValue: UInt32(truncatingIfNeeded: event.modifierFlags.rawValue))
            let shortcut = PeaceDeskShortcut.holdsPrefix(modifiers) ? PeaceDeskShortcut(keyCode: event.keyCode) : nil, isRepeat = event.isARepeat, keyWindow = keyWindow, showNextMac = showNextMac
            // 系统只在主线程上问菜单，只是没有标出来。
            let isOurs: Bool? = MainActor.assumeIsolated {
                guard let remote = keyWindow()?.windowController as? any ControllingWindow else {
                    // 「我的 Mac」和终端在前面时也能换。系统认的是字符，这里照位置认，没得换时也不响提示音。
                    guard shortcut == .showNextMac else { return nil }
                    if !isRepeat { showNextMac() }
                    return true
                }
                if let shortcut {
                    if !isRepeat { remote.perform(shortcut) }
                    return true
                }
                return remote.isControlling || remote.isAboutToControl || remote.hasJustLostConnection ? false : nil
            }
            if let isOurs { return isOurs }
            // 「屏幕」里还是上次打开菜单时最前面的那台，⌃⌥⌘1 不能在背后换它的屏幕。
            screens.submenu = nil
            return super.performKeyEquivalent(with: event)
        }

        @MainActor func menuNeedsUpdate(_ menu: NSMenu) {
            screens.submenu = (keyWindow()?.windowController as? RemoteWindowController)?.makeScreenMenu()
            screens.isHidden = screens.submenu == nil
        }
    }

    /// 点了就运行一段代码的菜单项。
    final class ClosureItem: NSMenuItem, NSMenuItemValidation {
        private let run: () -> Void
        private let currentTitle: (() -> String)?
        /// nil 是只开着一部分，打横线。
        private let isOn: () -> Bool?
        private let canRun: () -> Bool

        init(_ title: String, key: String = "", currentTitle: (() -> String)? = nil, isOn: @escaping () -> Bool? = { false }, canRun: @escaping () -> Bool = { true }, run: @escaping () -> Void) {
            self.run = run
            self.currentTitle = currentTitle
            self.isOn = isOn
            self.canRun = canRun
            super.init(title: title, action: #selector(fire), keyEquivalent: key)
            target = self
        }

        @available(*, unavailable) required init(coder: NSCoder) { fatalError() }

        @objc private func fire() { run() }

        /// 菜单打开前系统会来问一次，顺便把文字和勾更新掉。
        func validateMenuItem(_ item: NSMenuItem) -> Bool {
            if let currentTitle { title = currentTitle() }
            state = isOn().map { $0 ? .on : .off } ?? .mixed
            return canRun()
        }
    }
}

private extension NSMenuItem {
    func with(_ modifiers: NSEvent.ModifierFlags) -> NSMenuItem {
        keyEquivalentModifierMask = modifiers
        return self
    }

    /// 不列出来，快捷键照样管用。
    func hidden() -> NSMenuItem {
        (isHidden, allowsKeyEquivalentWhenHidden) = (true, true)
        return self
    }
}

private extension PeaceDeskShortcut {
    static let menuPrefix: NSEvent.ModifierFlags = [.control, .option, .command]
}

private extension RemoteSessionModel {
    var hasEnded: Bool { if case .ended = phase { true } else { false } }

    /// 只开着一个方向时是 nil。再点一下就两个方向都开，和工具栏上的一样。
    var sharesClipboard: Bool? {
        guard features.contains(.clipboard) else { return false }
        return sendsClipboard == receivesClipboard ? sendsClipboard : nil
    }

    func toggleClipboardSharing() {
        let shares = sharesClipboard != true
        (sendsClipboard, receivesClipboard) = (shares, shares)
    }
}

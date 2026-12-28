import AppKit
import PeaceDeskCore
import SwiftUI

/// 远程窗口的工具栏，只有图标，悬停有说明。常用的直接放外面，少用的收进「显示」和「更多」。没有「断开」：关掉窗口就是断开。
@MainActor final class RemoteToolbar: NSObject, NSToolbarDelegate {
    let toolbar = NSToolbar(identifier: "PeaceDeskRemote")

    private let model: RemoteSessionModel
    private let popover = NSPopover()
    private var items: [NSToolbarItem] = []
    private var screens, display, files, terminal, more: NSToolbarItem!
    private var followers: [ModelFollower] = []

    init(model: RemoteSessionModel, window: RemoteWindowState) {
        self.model = model
        super.init()
        screens = menu(String(localized: "屏幕"), "display.2", String(localized: "换一块屏幕看"), NSHostingMenu(rootView: ScreenChoices(model: model, window: window)))
        display = menu(String(localized: "显示"), "slider.horizontal.3", String(localized: "全屏、小窗、省流量和帧率"), NSHostingMenu(rootView: DisplayMenu(model: model, window: window)))
        files = button(String(localized: "文件"), #selector(toggleFiles))
        terminal = button(String(localized: "终端"), #selector(openTerminal))
        more = menu(String(localized: "更多"), "ellipsis", String(localized: "剪贴板、声音、锁屏和电源"), NSHostingMenu(rootView: MoreMenu(model: model, window: window)))
        items = [screens, display, files, terminal, more]
        dress(terminal, "terminal", String(localized: "打开那台 Mac 的终端"))
        popover.behavior = .transient
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsDisplayModeCustomization = false
        followers = [ModelFollower { [weak self] in self?.refresh() }, ModelFollower { [weak self] in self?.showTransfers() }]
    }

    private func refresh() {
        let isConnected = model.phase == .connected
        for item in [screens, display, more] { item?.isEnabled = isConnected }
        // 终端走系统的「远程登录」。PeaceDeskHost 坏了、画面断了的时候，正要靠它进去。还不知道怎么连时点了也没用。
        terminal.isEnabled = model.terminal != nil
        screens.isHidden = !model.hasSeveralScreens
        files.isHidden = !model.features.contains(.files)
    }

    /// 文件面板收着的时候，也看得出传了多少、有没有没传成的。
    private func showTransfers() {
        let panel = model.files
        let hasFailed = panel.transfers.contains { if case .failed = $0.state { true } else { false } }
        if let progress = panel.progress {
            files.image = NSImage(systemSymbolName: "arrow.up.arrow.down.circle", variableValue: progress, accessibilityDescription: nil)?.withSymbolConfiguration(.init(variableValueMode: .draw))
            files.toolTip = String(localized: "正在传文件，已经传了 \(Int(progress * 100))%")
        } else {
            dress(files, panel.isShown ? "folder.fill" : "folder", hasFailed ? String(localized: "有文件没传成") : panel.isShown ? String(localized: "收起文件面板") : String(localized: "浏览和收发文件"))
        }
        if panel.progress != nil || hasFailed { files.image = files.image.map { Self.draw($0, hasOrangeDot: hasFailed) } }
    }

    /// 工具栏只给普通的单色图标上色：带进度的在深色外观下黑得看不见，橙点换不了颜色。这两种自己画，大小和粗细照旁边的来。
    private static func draw(_ symbol: NSImage, hasOrangeDot: Bool) -> NSImage {
        let look = NSImage.SymbolConfiguration(pointSize: NSFont.systemFontSize, weight: .medium, scale: .large).applying(.init(paletteColors: [.labelColor]))
        let solid = symbol.withSymbolConfiguration(symbol.symbolConfiguration.applying(look)) ?? symbol
        return NSImage(size: solid.size, flipped: false) { frame in
            guard hasOrangeDot else {
                solid.draw(in: frame)
                return true
            }
            let dot = NSRect(x: frame.maxX - 6, y: frame.maxY - 6, width: 6, height: 6), aroundDot = NSBezierPath(rect: frame)
            aroundDot.appendOval(in: dot.insetBy(dx: -1.5, dy: -1.5))
            aroundDot.windingRule = .evenOdd
            NSGraphicsContext.saveGraphicsState()
            aroundDot.addClip()
            solid.draw(in: frame)
            NSGraphicsContext.restoreGraphicsState()
            NSColor.systemOrange.setFill()
            NSBezierPath(ovalIn: dot).fill()
            return true
        }
    }

    // MARK: 按钮

    @objc private func toggleFiles() { model.files.isShown.toggle() }

    @objc private func openTerminal() {
        if TerminalPanel.canOpenAtOnce(model) { return model.perform(.openTerminal) }
        popover.contentViewController = NSHostingController(rootView: TerminalPanel(model: model) { [weak popover] in popover?.close() }.frame(width: 300))
        popover.show(relativeTo: terminal)
    }

    private func button(_ name: String, _ action: Selector) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: NSToolbarItem.Identifier(name))
        item.target = self
        item.action = action
        return prepare(item, name)
    }

    private func menu(_ name: String, _ symbol: String, _ tip: String, _ menu: NSMenu) -> NSToolbarItem {
        let item = NSMenuToolbarItem(itemIdentifier: NSToolbarItem.Identifier(name))
        item.menu = menu
        dress(item, symbol, tip)
        return prepare(item, name)
    }

    private func prepare(_ item: NSToolbarItem, _ name: String) -> NSToolbarItem {
        // 窗口太窄、收进溢出菜单时，靠它认。
        item.label = name
        item.isBordered = true
        // 能不能点由模型说了算，系统的自动检查会把它改回来。
        item.autovalidates = false
        return item
    }

    private func dress(_ item: NSToolbarItem, _ symbol: String, _ tip: String) {
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        item.toolTip = tip
    }

    // MARK: NSToolbarDelegate

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { items.map(\.itemIdentifier) }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { items.map(\.itemIdentifier) }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        items.first { $0.itemIdentifier == identifier }
    }
}

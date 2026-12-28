import AppKit
import PeaceDeskCore
import SwiftUI

/// 被控端的窗口。平时只有菜单栏图标，要看的时候才建。
@MainActor public final class HostWindowController: NSObject, NSWindowDelegate {
    private let model: HostModel
    let state = HostWindowState()
    private var window: NSWindow?
    var isOpen: Bool { window?.isVisible ?? false }

    /// - Parameters:
    ///   - reportText: 将要导出的全文，用户名和公网地址已经隐去。导出前原样给人过目。
    ///   - problemReportText: 「反馈问题…」要拷的全文。
    public init(model: HostModel, reportText: @escaping () -> String = { "" }, problemReportText: @escaping () -> String = { "" }) {
        self.model = model
        super.init()
        (state.reportText, state.problemReportText) = (reportText, problemReportText)
        state.confirm = { [weak self] in
            guard let window = self?.window else { return false }
            return await $0.alert.beginSheetModal(for: window) == .alertSecondButtonReturn
        }
    }

    public func show(_ page: HostPage) {
        state.page = page
        if NSApp.mainMenu == nil { NSApp.mainMenu = Self.shortcuts }
        let window = window ?? NSWindow()
        if self.window == nil {
            self.window = window
            fill(window)
            window.center()
            // 旧版的窗口宽得多，不接着用它记下的位置。
            window.setFrameAutosaveName("PeaceDeskHost 1.2")
        }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        // 由系统自启动拉起时没有人点过它，系统可能不让它激活，窗口至少要露出来。
        window.orderFrontRegardless()
    }

    func close() { window?.close() }

    /// 刚在系统设置里改完回来，或者隔了很久才打开，这时看到的不能是旧的。
    public func windowDidBecomeKey(_ notification: Notification) {
        model.perform(.refreshChecks)
        // 多半是在另一台 Mac 上又试了一次，回来看为什么没连上。
        if state.page == .connectionHistory { model.perform(.refreshConnectionHistory) }
    }

    /// 没人看着窗口时不留着配对入口，下次打开也不停在上次的结果上。
    public func windowWillClose(_ notification: Notification) {
        if model.pairing != .closed { model.perform(.closePairing) }
    }

    /// 放进内容和标题栏，还不显示。
    func fill(_ window: NSWindow) {
        let content = NSHostingController(rootView: HostWindowView(model: model, state: state))
        content.sceneBridgingOptions = .title
        // 窗口能拉到多大由内容说：直接给窗口设的，下一圈运行循环就被它盖掉。
        content.sizingOptions = [.minSize, .maxSize]
        window.styleMask = [.titled, .closable, .resizable, .fullSizeContentView]
        window.titlebarAppearsTransparent = true
        window.contentViewController = content
        window.setContentSize(HostWindowView.initialSize)
        window.collectionBehavior = .moveToActiveSpace
        window.isReleasedWhenClosed = false
        window.delegate = self
    }

    /// 菜单栏应用没有自己的菜单，窗口里的 ⌘C、⌘W 就没有着落。
    /// 不给 ⌘Q：想关窗口时顺手一按，整台 Mac 就再也连不上了，要退出得到菜单里点。
    static var shortcuts: NSMenu {
        let edit = NSMenu(title: String(localized: "编辑"))
        edit.addItem(withTitle: String(localized: "复制"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: String(localized: "全选"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let window = NSMenu(title: String(localized: "窗口"))
        window.addItem(withTitle: String(localized: "关闭"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        let main = NSMenu()
        for menu in [edit, window] { main.addItem(withTitle: menu.title, action: nil, keyEquivalent: "").submenu = menu }
        return main
    }
}

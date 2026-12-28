import AppKit

/// 查完说的话：一个提示框。
struct UpdateNotice: Equatable, Sendable {
    let title: String
    let detail: String
    /// 「去下载」打开的页面。没有新版时是 nil。
    let page: URL?

    /// - Returns: 还在查的时候没什么可说，是 nil。
    init?(about status: UpdateWatch.Status, current: AppVersion, app: UpdateWatch.App) {
        switch status {
        case .checking: return nil
        case .upToDate: (title, detail, page) = (String(localized: "已经是最新的"), String(localized: "这台 Mac 上装的是 \(String(describing: current)) 版。"), nil)
        case .newer(let release):
            // 先换被控端：换它会断开十几秒，得趁还连得上的时候做。
            let order = app == .host ? String(localized: "两台 Mac 都要换，先换这台。") : String(localized: "两台 Mac 都要换，先换那台。换的时候最好有人在它前面。")
            (title, detail, page) = (String(localized: "有新版 \(String(describing: release.version))"), release.summary.isEmpty ? order : "\(release.summary)\n\n\(order)", release.page)
        case .failed(let problem): (title, detail, page) = (String(localized: "没查成"), problem.explanation, nil)
        }
    }

    @MainActor func makeAlert() -> NSAlert {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        if page == nil {
            alert.addButton(withTitle: String(localized: "好"))
        } else {
            alert.addButton(withTitle: String(localized: "去下载"))
            alert.addButton(withTitle: String(localized: "以后再说")).keyEquivalent = "\u{1B}"
        }
        // 框开着时，系统默认不许应用退出：没有人答的话，这台 Mac 就注销、重启不了。
        alert.window.preventsApplicationTerminationWhenModal = false
        return alert
    }

    /// 点的是「去下载」。
    func wantsPage(_ response: NSApplication.ModalResponse) -> Bool { page != nil && response == .alertFirstButtonReturn }

    /// 只能从事件循环里调，见 `MainRunLoop`。
    @MainActor func ask() -> Bool {
        let alert = makeAlert()
        NSApp.activate()
        return wantsPage(alert.runModal())
    }
}

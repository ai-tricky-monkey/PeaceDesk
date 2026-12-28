import AppKit
import PeaceDeskCore
import SwiftUI

/// 「反馈问题」的小窗，不挡着别的窗口：人可能要对着远程画面写。
@MainActor final class ProblemReportWindowController: NSWindowController {
    init(text: String, copyAndOpen: @escaping () -> Void) {
        let window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: true)
        let content = NSHostingController(rootView: ProblemReportView(text: text) { [weak window] in
            window?.close()
            copyAndOpen()
        } cancel: { [weak window] in window?.close() })
        content.sizingOptions = []
        window.contentViewController = content
        window.setContentSize(ProblemReportView.size)
        // 内容里已经有这几个字了，标题只留给「窗口」菜单。
        window.title = String(localized: "反馈问题")
        (window.titleVisibility, window.titlebarAppearsTransparent) = (.hidden, true)
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        // 远程窗口在全屏时，出现在它上面，不把人带到别的桌面去。
        window.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        window.center()
        super.init(window: window)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
}

import AppKit
import PeaceDeskCore

/// 从快捷网址去连一台 Mac 之前问的那句话。
///
/// 网址谁都能发，任何网页都能让浏览器打开它，而连上会把正在用那台 Mac 的人顶掉。所以要人自己答应，勾过不再问的除外。
struct QuickLinkQuestion: Equatable {
    var action: QuickLink.Action
    var hostName: String
    /// 从「⋯」里拷出去的那种网址，别人猜不出来，可以不再问。
    var canBeTrusted: Bool

    @MainActor func makeAlert() -> NSAlert {
        let alert = NSAlert(), host = String(localized: "「\(hostName.asLabel)」")
        switch action {
        case .connect:
            alert.messageText = String(localized: "连上\(host)？")
            alert.informativeText = String(localized: "不是你点的，就取消。\n连上以后，别的 Mac 会和它断开。")
            alert.addButton(withTitle: String(localized: "连接"))
        case .terminal:
            alert.messageText = String(localized: "打开\(host)的终端？")
            alert.informativeText = String(localized: "不是你点的，就取消。")
            alert.addButton(withTitle: String(localized: "打开"))
        }
        // 人可能正在打字，那一下回车不能算作答应。过一会儿才认，见 `ask`。
        alert.buttons[0].keyEquivalent = ""
        alert.addButton(withTitle: String(localized: "取消")).keyEquivalent = "\u{1B}"
        if canBeTrusted {
            alert.showsSuppressionButton = true
            alert.suppressionButton?.title = String(localized: "以后打开这个快捷网址时不再问")
        } else {
            alert.informativeText += String(localized: "\n想以后不再问，就从它的「⋯」里拷一个快捷网址来用。")
        }
        // 带复选框的框默认不许应用退出：没有人答的话，这台 Mac 就注销、重启不了。
        alert.window.preventsApplicationTerminationWhenModal = false
        return alert
    }

    /// 等人答完再回话。要从事件循环里弹，见 `MainRunLoop`。
    @MainActor func ask(_ answer: @escaping @MainActor (QuickLinkDesk.Answer) -> Void) {
        MainRunLoop.perform {
            let alert = makeAlert(), agreeing = alert.buttons[0]
            // 框开着的时候，只有定时器一定会走。
            let timer = Timer(timeInterval: 1, repeats: false) { _ in MainActor.assumeIsolated { agreeing.keyEquivalent = "\r" } }
            RunLoop.main.add(timer, forMode: .common)
            defer { timer.invalidate() }
            NSApp.activate()
            answer(alert.runModal() == .alertFirstButtonReturn ? .agreed(trusts: canBeTrusted && alert.suppressionButton?.state == .on) : .cancelled)
        }
    }
}

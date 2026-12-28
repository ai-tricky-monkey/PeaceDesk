import AppKit
import PeaceDeskCore

/// 回不了头的事，做之前先问一句。
struct RemoteQuestion {
    var title: String
    var detail: String
    /// 做这件事的那个按钮。
    var action: String
    var proceed: @MainActor () -> Void

    @MainActor func makeAlert() -> NSAlert {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        let proceed = alert.addButton(withTitle: action)
        proceed.hasDestructiveAction = true
        // 人可能还在给那台 Mac 打字，那一下回车不能算作答应。
        proceed.keyEquivalent = ""
        alert.addButton(withTitle: String(localized: "取消")).keyEquivalent = "\u{1B}"
        return alert
    }

    @MainActor func ask(on window: NSWindow) {
        makeAlert().beginSheetModal(for: window) { [proceed] answer in if answer == .alertFirstButtonReturn { proceed() } }
    }
}

extension RemoteQuestion {
    /// 人在远处时，点一下就会把自己关在门外的几件。关掉屏幕碰一下就亮，不用问。
    @MainActor init?(about command: PowerCommand, model: RemoteSessionModel) {
        let host = model.hostName.asLabel
        switch command {
        case .sleepDisplay: return nil
        case .sleep: (title, detail, action) = (String(localized: "让「\(host)」睡眠？"), String(localized: "睡着以后多半叫不醒，要人碰一下它。"), String(localized: "睡眠"))
        case .restart: (title, detail, action) = (String(localized: "重启「\(host)」？"), String(localized: "重启以后，要先在它那边解锁磁盘、登录一次，这里才连得回来。人在外面多半进不去：它登录之前，私有网络也没连上。"), String(localized: "重启"))
        case .shutDown: (title, detail, action) = (String(localized: "把「\(host)」关机？"), String(localized: "关机后没法从这里再打开。"), String(localized: "关机"))
        }
        proceed = { model.carryOut(command) }
    }
}

extension RemoteSessionModel {
    func carryOut(_ command: PowerCommand) {
        // 上一回走到哪一步不算数了。这回要是也没做成，得再说一遍。
        powerProgress = nil
        perform(.power(command))
    }
}

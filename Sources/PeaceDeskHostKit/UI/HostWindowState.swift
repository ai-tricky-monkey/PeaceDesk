import AppKit
import PeaceDeskCore
import Observation

/// 窗口自己的状态：停在哪页、是不是正在预览要导出、要拷走的内容。
///
/// 贴在窗口上的提问也从这里走。视图不直接碰系统，测试时换成替身。
@MainActor @Observable final class HostWindowState {
    var page: HostPage = .home
    var isPreviewingReport = false
    var isReportingProblem = false
    /// 第一次设置里点过「跳过」的几步。
    var skipped: Set<SetupStep> = []
    /// 没接上时一律当作没同意。
    @ObservationIgnored var confirm: (Confirmation) async -> Bool = { _ in false }
    @ObservationIgnored var reportText: () -> String = { "" }
    @ObservationIgnored var problemReportText: () -> String = { "" }

    /// 「锁屏试一遍」：同意了才开始。做到哪一步、怎么停、结果，都在「出门前看一眼」里。
    func rehearse(_ model: HostModel) {
        Task {
            guard await confirm(.rehearsing) else { return }
            page = .departure
            model.perform(.runProbe)
        }
    }
}

/// 做之前要再问一次的事。
struct Confirmation: Equatable {
    var title: String
    var message: String
    var action: String
    var refusal = String(localized: "取消")
    var isDeletion = false
    /// 应用自己做不了、要人到「终端」里运行的。
    var command: String?

    static func removing(_ device: PairedDevice) -> Confirmation {
        Confirmation(title: String(localized: "取消和「\(device.name.asName())」的配对？"), message: String(localized: "会马上断开它，删掉它登录终端的钥匙，结束它开着的终端。想再连，要重新配对。"), action: String(localized: "取消配对"), refusal: String(localized: "保留"), isDeletion: true)
    }

    /// 停下来就只能在这台 Mac 上恢复。
    static func closingTheDoor(action: String) -> Confirmation {
        Confirmation(title: String(localized: "停下之后，从外面就再也连不进来了"), message: String(localized: "要有人到这台 Mac 前面重新打开。你要是正在远处操作，别点。"), action: action)
    }

    static let clearingConnectionHistory = Confirmation(title: String(localized: "清空连接记录？"), message: String(localized: "这些记录会从这台 Mac 上删掉，找不回来。配对过的 Mac 不受影响，照样能连。"), action: String(localized: "清空"), isDeletion: true)

    static let rehearsing = Confirmation(title: String(localized: "先把没保存的东西存好"), message: String(localized: "会锁屏约两分钟，窗口可能会挪动一下。这期间别碰键盘和鼠标，做完要自己输密码解锁。"), action: String(localized: "开始"))

    /// 回车和 Esc 都是不做，要做只能去点，免得顺手一按就做了。
    @MainActor var alert: NSAlert {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        let refusal = alert.addButton(withTitle: refusal), action = alert.addButton(withTitle: action)
        action.hasDestructiveAction = isDeletion
        action.keyEquivalent = ""
        // 系统认得「取消」，会把它的快捷键从回车换成 Esc；不认得「保留」，按 Esc 就没有反应。一个按钮只能有一个快捷键，再垫一个看不见的。
        refusal.keyEquivalent = "\r"
        let escape = NSButton(title: "", target: refusal, action: #selector(NSButton.performClick(_:)))
        (escape.keyEquivalent, escape.isTransparent, escape.frame) = ("\u{1b}", true, .zero)
        escape.setAccessibilityElement(false)
        alert.window.contentView?.addSubview(escape)
        if let command { alert.accessoryView = CommandRow(command) }
        // 那台 Mac 前面常常没有人，框会一直开着。这时也要能重启、关机。
        alert.window.preventsApplicationTerminationWhenModal = false
        return alert
    }

    @MainActor func isAgreed() -> Bool {
        NSApp.activate()
        return alert.runModal() == .alertSecondButtonReturn
    }
}

extension HostModel {
    /// 已经在配对时什么都不做：重新开始会让两边正在比对的数字作废。
    func startPairing() { if !pairing.isUnderway { perform(.openPairing) } }
}

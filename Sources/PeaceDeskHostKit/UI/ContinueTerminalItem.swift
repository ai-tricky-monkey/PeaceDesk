import AppKit
import PeaceDeskCore

/// 「在这里接着用远程终端」。一个都没有时点不了；只有一个时，点了就接；有好几个时，列出来挑。
@MainActor final class ContinueTerminalItem: NSMenuItem {
    private let model: HostModel

    init(model: HostModel) {
        self.model = model
        super.init(title: String(localized: "在这里接着用远程终端"), action: nil, keyEquivalent: "")
    }

    @available(*, unavailable) required init(coder: NSCoder) { fatalError() }

    /// 只在菜单打开的那一刻调。有几个、点了接哪一个，开着的时候都不变。
    func update(at now: Date) {
        let choices = model.terminals.compactMap { choice(for: $0, at: now) }, only = choices.count == 1 ? choices[0] : nil
        isEnabled = !choices.isEmpty
        submenu = nil
        (target, action, representedObject, toolTip) = (self, #selector(continueTerminal), only?.representedObject, only?.toolTip)
        subtitle = only.map { [$0.title, $0.subtitle].compactMap(\.self).joined(separator: " · ") }
        guard choices.count > 1 else { return }
        let list = NSMenu()
        list.items = choices
        submenu = list
    }

    private func choice(for terminal: RunningTerminal, at now: Date) -> NSMenuItem? {
        // 刚取消配对的，会话正在结束。
        guard let name = model.devices.first(where: { $0.id == terminal.device })?.name else { return nil }
        let item = NSMenuItem(title: String(localized: "「\(name.asName(upTo: 20))」的终端 \(terminal.number)"), action: #selector(continueTerminal), keyEquivalent: "")
        (item.target, item.representedObject, item.subtitle, item.toolTip) = (self, terminal, terminal.idle(at: now), name.asName())
        return item
    }

    @objc private func continueTerminal(_ item: NSMenuItem) {
        if let terminal = item.representedObject as? RunningTerminal { model.perform(.continueTerminal(terminal)) }
    }
}

extension RunningTerminal {
    /// 多久没人用过。
    func idle(at now: Date) -> String? {
        guard let lastUsedAt else { return nil }
        let minutes = max(0, Int(now.timeIntervalSince(lastUsedAt))) / 60
        return switch minutes {
        case 0: String(localized: "刚刚用过")
        case ..<60: String(localized: "\(minutes) 分钟没动")
        case ..<1_440: String(localized: "\(minutes / 60) 小时没动")
        default: String(localized: "\(minutes / 1_440) 天没动")
        }
    }
}

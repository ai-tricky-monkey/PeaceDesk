import AppKit
import PeaceDeskCore
import SwiftUI

/// 「设置…」的窗口。大小照内容来，不让人自己拉。
@MainActor final class SettingsWindowController: NSWindowController {
    init(model: ControllerModel) {
        let window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: true)
        let content = NSHostingController(rootView: WholePoints { SettingsView(model: model) })
        content.sizingOptions = .preferredContentSize
        window.contentViewController = content
        // 刚装上时窗口是 0×0，给个大小排一次，内容才说得出自己要多大。
        window.setContentSize(NSSize(width: SettingsView.width, height: 400))
        window.layoutIfNeeded()
        window.setContentSize(content.preferredContentSize)
        window.title = "设置"
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        // 远程窗口在全屏时，出现在它上面，不把人带到别的桌面去。
        window.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        window.center()
        super.init(window: window)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
}

/// 一年动不了几次的几个开关。跟着某一台 Mac 走的不在这里，在它的窗口和「⋯」里。
struct SettingsView: View {
    static let width: CGFloat = 460
    let model: ControllerModel

    var body: some View {
        Form {
            Section { shortcuts }
            Section("通知") {
                toggle("终端响铃时通知我", "远程终端里的程序做完了，或者在等你回话。", isOn: model.notifies.whenTerminalRings) { _ in
                    model.perform(.setNotifies(model.notifies.toggling(\.whenTerminalRings)))
                }
                toggle("终端停下来时通知我", "不响铃的程序，忙了一阵又没动静的时候。", isOn: model.notifies.whenTerminalStops) { _ in
                    model.perform(.setNotifies(model.notifies.toggling(\.whenTerminalStops)))
                }
                toggle("文件传完时通知我", "传得久，你又在看别处的时候。", isOn: model.notifies.whenFilesFinish) { _ in
                    model.perform(.setNotifies(model.notifies.toggling(\.whenFilesFinish)))
                }
            }
            if let updates = model.updates {
                Section {
                    toggle("每天自动检查更新", "只问 GitHub 最新的是哪一版。", isOn: updates.dailyChecks == .on) { updates.setChecksDaily($0) }
                }
            }
            Section {} footer: { Text("剪贴板、声音、断开后锁屏，每台 Mac 各记各的，\n在远程窗口右上角的「更多」里。") }
        }
        .formStyle(.grouped).scrollDisabled(true).fixedSize(horizontal: false, vertical: true).frame(width: Self.width)
    }

    /// 开关是蓝的，⌘Tab 却留在这台 Mac 上：差的是授权，要在这里说出来，再给个去处。
    private var shortcuts: some View {
        let title = "系统快捷键发给那台 Mac", needsPermission = model.capturesSystemShortcuts && !model.isAccessibilityGranted
        return LabeledContent {
            HStack {
                if needsPermission { Button("去打开") { model.perform(.openAccessibilitySettings) } }
                // 不写明的话，在 LabeledContent 里会画成方框。大小照下面几个的来。
                Toggle(title, isOn: Binding { model.capturesSystemShortcuts } set: { model.perform(.setCapturesSystemShortcuts($0)) })
                    .labelsHidden().toggleStyle(.switch).controlSize(.mini)
            }
        } label: {
            Text(title)
            Text(needsPermission ? Wording.whyShortcutsStayLocal(on: RemoteTips.rules.systemVersion, onlyChosenAppsAllowed: model.isAccessibilityLimitedToChosenApps) : "⌘Tab、⌘空格这些，控制的时候在那边起作用。")
        }
    }

    /// 第二个 Text 是下面的一行小字。
    private func toggle(_ title: String, _ detail: String, isOn: Bool, set: @escaping (Bool) -> Void) -> some View {
        Toggle(isOn: Binding { isOn } set: { set($0) }) {
            Text(title)
            Text(detail)
        }
    }
}

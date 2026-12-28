import PeaceDeskCore
import SwiftUI

/// 点「终端」时，还不能直接打开才弹出来的一块：要不要免密码，或者先去哪里打开「远程登录」。
struct TerminalPanel: View {
    let model: RemoteSessionModel
    let close: () -> Void
    /// 等那台 Mac 说授权好了。
    var patience = Duration.seconds(5)
    @State private var isAuthorizing = false

    /// 没有要问的，点一下就能开。授权要那台 Mac 来做，没连着时只能输密码。
    static func canOpenAtOnce(_ model: RemoteSessionModel) -> Bool {
        guard let access = model.terminal, access.isRemoteLoginOn else { return false }
        return access.isKeyAuthorized || model.phase != .connected
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if model.terminal == nil {
                say(String(localized: "还没连上过那台 Mac"), String(localized: "连上一次，以后不连着也能开它的终端。"))
            } else if model.terminal?.isRemoteLoginOn != true {
                say(String(localized: "那台 Mac 没打开「远程登录」"), String(localized: "到它的「系统设置 → 通用 → 共享」里打开，只允许你自己的账号。"))
            } else if model.terminal?.isKeyAuthorized == true, !isAuthorizing {
                say(String(localized: "可以开终端了"), String(localized: "不用输密码。"))
                buttons { Button("打开终端", action: open).keyboardShortcut(.defaultAction) }
            } else {
                say(String(localized: "以后开终端不用输密码？"), String(localized: "钥匙只在这台 Mac 上，随时能收回。"))
                buttons {
                    Button("这次输密码", action: open)
                    Button("不用输密码", action: authorizeThenOpen).keyboardShortcut(.defaultAction)
                }
                .disabled(isAuthorizing)
            }
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func say(_ title: String, _ detail: String) -> some View {
        Text(verbatim: title).font(.headline)
        Text(verbatim: detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func buttons(@ViewBuilder _ content: () -> some View) -> some View { HStack(spacing: 8) { content() }.frame(maxWidth: .infinity, alignment: .trailing).padding(.top, 8) }

    private func open() {
        close()
        model.perform(.openTerminal)
    }

    /// 人点了别处，弹出来的这块就没了，但终端还是要照他说的打开，所以不能跟着这块界面一起停。
    private func authorizeThenOpen() {
        isAuthorizing = true
        model.perform(.authorizeTerminal)
        Task { [model, close, patience] in
            let end = ContinuousClock.now + patience
            while model.terminal?.isKeyAuthorized != true, ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(50)) }
            // 等的时候人把窗口关了，就是不要了。
            guard model.phase != .ended(.disconnected) else { return }
            if model.terminal?.isKeyAuthorized != true { model.notice = String(localized: "没授权成，这次先输密码") }
            close()
            model.perform(.openTerminal)
        }
    }
}

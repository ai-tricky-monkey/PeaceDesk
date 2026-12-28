import PeaceDeskCore
import SwiftUI

/// 「在新窗口打开」里的「只打开一个应用」：那台 Mac 上开着的窗口，选一个单独拿过来。它还不会的，就不出现。
struct AppWindowsSection: View {
    let model: RemoteSessionModel

    var body: some View {
        if model.offersToOpenApps {
            // 小标题上放不了角标，「试验」只能写在名字后面。
            Section("只打开一个应用（试验）") {
                if let reason = reasonForNoWindows {
                    Text(reason)
                } else {
                    ForEach(AppWindowChoice.all(model.appWindows ?? [])) { choice in
                        Button { model.perform(.openAppWindow(choice.window)) } label: { Text(verbatim: choice.label) }
                    }
                }
            }
        }
    }

    private var reasonForNoWindows: String? {
        if let reason = model.reasonNotToOpenApp { return reason }
        if let windows = model.appWindows, !windows.isEmpty { return nil }
        if model.screen != .unlocked { return String(localized: "那台 Mac 锁着，解锁以后才看得到") }
        return model.appWindows == nil ? String(localized: "正在问那台 Mac…") : String(localized: "那台 Mac 上没有开着的窗口")
    }
}

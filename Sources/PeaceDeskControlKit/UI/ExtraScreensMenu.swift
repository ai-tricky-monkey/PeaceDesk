import PeaceDeskCore
import SwiftUI

/// 「显示」里的「在新窗口打开」：那台 Mac 的另一块屏、另建的一块，或者只要一个应用。那台 Mac 的 PeaceDeskHost 还不会的，就不出现。
struct ExtraScreensMenu: View {
    let model: RemoteSessionModel
    let window: RemoteWindowState

    var body: some View {
        let screens = model.screensToOpen
        if !screens.isEmpty || model.offersToAddScreen {
            Menu("在新窗口打开") {
                ForEach(screens) { screen in
                    Button { model.perform(.openScreen(screen.id)) } label: { Text(verbatim: model.label(of: screen)) }
                }
                if model.offersToAddScreen {
                    Divider()
                    Button("另建一块，在新窗口打开") { model.perform(.addScreen(window.localScreenShape())) }.disabled(!model.canAddScreen)
                }
                // 应用有多有少，还要问了那台 Mac 才知道，放在最后，上面的不会跟着挪。
                AppWindowsSection(model: model)
            }
        }
    }
}

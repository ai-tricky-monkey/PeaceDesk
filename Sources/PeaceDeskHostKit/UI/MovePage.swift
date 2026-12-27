import SwiftUI

/// 不在「应用程序」里时，别的都还不能做：授权记的是路径，挪了位置要重新给。
struct MovePage: View {
    let model: HostModel

    var body: some View {
        CenteredPage {
            MachinePicture(model: model.macModel)
            switch model.move.progress {
            case .ready:
                CenteredHeading(title: model.move.installedVersion == nil ? "先把 PeaceDeskHost 放进「应用程序」" : "换成新的 PeaceDeskHost", detail: explanation)
                move("移到「应用程序」并重新打开")
            case .moving:
                CenteredHeading(title: "正在移过去…", detail: "好了会自己重新打开。")
                ProgressView().controlSize(.small).frame(height: 28)
            case .failed(let reason):
                CenteredHeading(title: "没有移成", detail: reason)
                move("再试一次")
                VStack(alignment: .leading, spacing: 8) {
                    Text("也可以自己动手：")
                    NumberedSteps(steps: stepsByHand)
                    Button("打开「应用程序」文件夹") { model.perform(.showApplicationsFolder) }.padding(.top, 4)
                }
                .foregroundStyle(.secondary)
            }
        }
    }

    private var stepsByHand: [String] {
        // 没移成时会把旧的叫回来，它还在跑，访达换不掉。
        (model.move.installedVersion == nil ? [] : ["点菜单栏里 PeaceDeskHost 的图标，选「退出 PeaceDeskHost」。你要是正在远处操作，别这么做：退了就连不上了。"])
            + ["打开「应用程序」文件夹。", "把 PeaceDeskHost 拖进去。问要不要替换，就点「替换」。", "从「应用程序」里打开它。"]
    }

    private var explanation: String {
        guard let old = model.move.installedVersion else { return "放好以后，它才能在登录时自动打开。" }
        let versions = old == model.version ? "「应用程序」里已经有一份 \(old) 版" : "「应用程序」里现在是 \(old) 版" + (model.version.map { "，会换成 \($0) 版" } ?? "")
        return versions + "。旧的放进废纸篓。" + (model.move.interruptsControl ? "\n会断开十几秒，然后自己连回来。" : "")
    }

    private func move(_ title: String) -> some View {
        Button(title) { model.perform(.moveToApplications) }.keyboardShortcut(.defaultAction).controlSize(.large)
    }
}

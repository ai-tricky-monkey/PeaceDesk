import PeaceDeskCore
import SwiftUI

/// 首页最下面「帮助」里的东西。
struct HelpMenu: View {
    let model: HostModel
    let state: HostWindowState

    var body: some View {
        Button("使用说明") { model.perform(.openWebPage(.guide)) }
        Button("常见问题") { model.perform(.openWebPage(.commonQuestions)) }
        Divider()
        Button("反馈问题…") { state.isReportingProblem = true }
    }
}

/// 贴在窗口上。给人看的和拷走的是同一份。
struct ProblemReportSheet: View {
    private let model: HostModel
    private let state: HostWindowState
    private let text: String

    init(model: HostModel, state: HostWindowState) {
        self.model = model
        self.state = state
        text = state.problemReportText()
    }

    var body: some View {
        ProblemReportView(text: text) {
            state.isReportingProblem = false
            model.perform(.copy(text))
            model.perform(.openWebPage(.newIssue))
        } cancel: { state.isReportingProblem = false }
    }
}

import PeaceDeskCore
import SwiftUI

/// 出门前看一眼：值得先做的，把锁屏真的试一遍，再是应用自己查不出来的几件事。
struct DeparturePage: View {
    let model: HostModel
    let state: HostWindowState
    /// 想再测一次时先回到说明。
    @State private var startsOver = false
    /// 点过「停止」了。手上这一步收拾好才会真的停，有时要几秒。
    @State private var isStopping = false
    @State private var showsPassed = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button("返回", systemImage: "chevron.left") { state.page = .home }.keyboardShortcut(.cancelAction).disabled(isRunning)
                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.top, 4)
            ScrollViewReader { list in
                Form {
                    let worthDoing = model.worthDoing
                    if !worthDoing.isEmpty {
                        Section("值得先做的") {
                            ForEach(worthDoing) { NoticeRow(check: $0, perform: model.perform, isBusy: model.isBusy(with: $0), isCalm: true) }
                        }
                    }
                    Section("出门前实测") { rehearsal }
                    Section("这台 Mac 自己查不出来的") {
                        ForEach(model.checks.filter { $0.status == .lookYourself }) { NoticeRow(check: $0, perform: model.perform) }
                    }
                    Section {} footer: {
                        HStack {
                            Button("导出检查结果…") { state.isPreviewingReport = true }.buttonStyle(.link).font(.subheadline)
                            Spacer()
                        }
                    }
                }
                .formStyle(.grouped)
                // 上面要做的多时，进度和「停止」会在窗口外面。留一点空，这一段的标题才不会被顶出去。
                .onChange(of: isRunning, initial: true) { if isRunning { list.scrollTo(Self.progress, anchor: UnitPoint(x: 0.5, y: 0.15)) } }
            }
        }
        .onChange(of: model.probe) {
            startsOver = false
            isStopping = false
        }
    }

    private static let progress = "progress"
    private var isRunning: Bool { if case .running = model.probe { true } else { false } }

    @ViewBuilder private var rehearsal: some View {
        switch model.probe {
        case .running(let step, _):
            line(isStopping ? String(localized: "正在停止…") : String(localized: "正在试：\(step)"), isStopping ? String(localized: "把手上这一步收拾好就停。") : String(localized: "系统弹窗来问就点「允许」，别的时候别碰键盘和鼠标。")) {
                ProgressView().controlSize(.small)
                Button("停止") {
                    isStopping = true
                    model.perform(.cancelProbe)
                }
                .disabled(isStopping)
            }
        case .finished(let results) where !startsOver:
            let failed = results.filter { $0.status == .needsAttention }
            // 没有别的要说时，「没有做完」就是结论，不再列一遍。
            let unfinished = failed.isEmpty ? results.first { $0.title == HostProbe.unfinishedTitle } : nil
            let unclear = results.filter { $0.status == .unknown && $0 != unfinished }, others = results.filter { ![.needsAttention, .unknown].contains($0.status) }
            line(verdict(failed: failed.count, unclear: unclear.count, unfinished), unfinished?.detail) { Button("再测一次") { startsOver = true } }
            ForEach(failed + unclear) { NoticeRow(check: $0, perform: model.perform) }
            if !others.isEmpty {
                DisclosureGroup(isExpanded: $showsPassed) {
                    ForEach(others) { NoticeRow(check: $0, perform: model.perform) }
                } label: { Text(failed.isEmpty && unclear.isEmpty ? "测了 \(others.count) 项" : "其余 \(others.count) 项").foregroundStyle(.secondary) }
            }
        case .notRun, .finished:
            // 有人正在远程操作时不能开始：锁屏会让他突然失去画面，模拟的按键也会和他的混在一起。
            let blocker = model.controller.map { String(localized: "「\($0.name.asName())」正在控制这台 Mac，断开以后才能开始。") }
            line(String(localized: "锁屏试一遍"), blocker ?? String(localized: "会锁屏约两分钟，看锁屏后还能不能控制。")) {
                Button("开始…") { state.rehearse(model) }.disabled(blocker != nil)
            }
        }
    }

    /// 锁屏后能不能用，正是人出门前想确认的，没试出来就不能说没有问题。
    private func verdict(failed: Int, unclear: Int, _ unfinished: HostCheck?) -> String {
        if failed > 0 { return String(localized: "有 \(failed) 件事要处理") }
        if let unfinished { return unfinished.title }
        return unclear > 0 ? String(localized: "有 \(unclear) 件没有试出来") : String(localized: "测过了，没有发现问题")
    }

    private func line(_ title: String, _ detail: String?, @ViewBuilder actions: () -> some View) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).fixedSize(horizontal: false, vertical: true)
                if let detail { Text(detail).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 8, content: actions).fixedSize().padding(.vertical, -4)
        }
        .padding(.vertical, 2)
        .id(Self.progress)
    }
}

/// 导出前先看全文，确认里面没有不想给别人看的内容。
struct ReportPreview: View {
    private let model: HostModel
    private let state: HostWindowState
    private let text: String

    init(model: HostModel, state: HostWindowState) {
        self.model = model
        self.state = state
        text = state.reportText()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("导出前看一遍").font(.title2.weight(.semibold))
                Text("下面是要导出的全部内容。用户名和公网地址已经隐去。").foregroundStyle(.secondary)
            }
            ScrollView {
                Text(text).font(.callout).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(12)
            }
            .background(Color(nsColor: .textBackgroundColor), in: .rect(cornerRadius: 10))
            .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(.separator) }
            HStack {
                Spacer()
                Button("取消") { state.isPreviewingReport = false }.keyboardShortcut(.cancelAction)
                Button("导出…") {
                    state.isPreviewingReport = false
                    model.perform(.exportReport)
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 440, height: 400)
    }
}

extension ProbeProgress {
    var results: [HostCheck] {
        switch self {
        case .notRun: []
        case .running(_, let finished): finished
        case .finished(let results): results
        }
    }
}

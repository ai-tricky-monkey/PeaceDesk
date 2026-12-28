import SwiftUI

struct HostWindowView: View {
    static let initialSize = CGSize(width: 480, height: 560)
    /// 标题栏不算在内。
    static let minimumHeight: CGFloat = 390

    let model: HostModel
    @Bindable var state: HostWindowState

    var body: some View {
        page
            // 只能拉高拉矮：一页到底，再宽也没有东西可放。
            .frame(width: Self.initialSize.width)
            .frame(minHeight: Self.minimumHeight, maxHeight: .infinity)
            .navigationTitle(state.page.title)
            .sheet(isPresented: $state.isPreviewingReport) { ReportPreview(model: model, state: state) }
            .sheet(isPresented: $state.isReportingProblem) { ProblemReportSheet(model: model, state: state) }
            // 配对只等两分钟，数字一出来就翻过去，别让人自己找。
            .onChange(of: model.pairing) { _, pairing in
                if case .comparing = pairing { state.page = .pairing }
            }
    }

    @ViewBuilder private var page: some View {
        if model.installation == .notInApplications {
            MovePage(model: model)
        } else if state.page == .pairing {
            PairingPage(model: model, state: state)
        } else if model.isFirstSetup {
            SetupPage(model: model, state: state)
        } else if state.page == .departure {
            DeparturePage(model: model, state: state)
        } else if state.page == .connectionHistory {
            ConnectionHistoryPage(model: model, state: state)
        } else {
            HomePage(model: model, state: state)
        }
    }
}

/// 内容不多的一页，居中放。
///
/// 放在滚动视图里，不只是为了窗口很小的时候：会折行的文字按极窄的宽度算出上千点的最小高度，
/// 不能滚动的话，整个窗口的内容都会被它撑出边界。
struct CenteredPage<Content: View>: View {
    /// 内容比窗口矮的时候放在哪里。
    var alignment = UnitPoint.center
    @ViewBuilder var content: Content

    var body: some View {
        ScrollView {
            VStack(spacing: 20) { content }.frame(maxWidth: 360).padding(32).frame(maxWidth: .infinity)
        }
        // 只管内容比窗口矮的时候。比窗口高时要从头看起，不能一打开就停在中间。
        .defaultScrollAnchor(alignment, for: .alignment)
        .scrollBounceBehavior(.basedOnSize)
    }
}

/// 一句标题、一句说明，居中。
struct CenteredHeading: View {
    let title: String
    let detail: String

    var body: some View {
        VStack(spacing: 8) {
            Text(title).font(.title2.weight(.semibold)).lineLimit(3).truncationMode(.middle).help(title)
            Text(detail).foregroundStyle(.secondary)
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// 要人一步步照着做的。
struct NumberedSteps: View {
    let steps: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("\(index + 1).").monospacedDigit()
                    Text(step).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

/// 列表里的一条：标题、说明，按钮在右边，和标题同一行。有两个按钮要选时，放在说明下面。
struct NoticeRow: View {
    let check: HostCheck
    let perform: (HostAction) -> Void
    var isBusy = false
    /// 不急的事。橙色三角一出现，人就以为连不上了。
    var isCalm = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: isCalm ? "exclamationmark.circle" : check.status.symbol).foregroundStyle(isCalm ? .secondary : check.status.tint).frame(width: 18).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(check.title).fixedSize(horizontal: false, vertical: true)
                Text(String.paragraph(check.detail, check.fix)).foregroundStyle(.secondary).font(.callout).fixedSize(horizontal: false, vertical: true)
                if check.buttons.count > 1 { HStack(spacing: 8) { buttons }.padding(.top, 4) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            // 按钮比文字高，不让它撑开标题那一行，有没有按钮的条目才一样紧凑。
            if isBusy { ProgressView().controlSize(.small).padding(.vertical, -4) } else if check.buttons.count == 1 { buttons.padding(.vertical, -4) }
        }
        .padding(.vertical, 2)
    }

    private var buttons: some View {
        ForEach(check.buttons, id: \.title) { button in Button(button.title) { perform(button.action) }.fixedSize() }
    }
}

extension HostCheck.Status {
    var symbol: String {
        switch self {
        case .good: "checkmark.circle.fill"
        case .needsAttention: "exclamationmark.triangle.fill"
        case .lookYourself: "eye"
        case .unknown: "questionmark.circle"
        }
    }

    var tint: Color {
        switch self {
        case .good: .green
        case .needsAttention: .orange
        case .lookYourself, .unknown: .secondary
        }
    }
}

import PeaceDeskCore
import SwiftUI

/// 盖在画面上的一切：卡片、提示、统计、拖入文件时的样子。
struct RemoteOverlay: View {
    fileprivate nonisolated static let space = "PeaceDeskRemoteOverlay"
    /// 让出那台 Mac 的菜单栏。
    static let menuBar = 36.0
    /// 全屏时的胶囊停在离顶边 8 到 48 点的地方。
    private static let belowCapsule = 56.0

    let model: RemoteSessionModel
    let window: RemoteWindowState
    let areas: ClickableAreas
    /// 断线的一瞬间人可能正在给那台 Mac 打字，那一下回车和 Esc 不是对着按钮按的，过这么久才认。
    var keyDelay = Duration.seconds(1)
    @State private var acceptsKeys = false
    @State private var cardSince = Date.now
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    var body: some View {
        let card = RemoteStatusWording(model: model, window: window).card
        GeometryReader { space in
            ZStack {
                if let card {
                    Group {
                        // 旧画面压暗，看得出它不是现在的。
                        Color.black.opacity(0.55)
                        // 看过画面以后，连着的时候键盘归那台 Mac。
                        StatusCard(status: card, since: cardSince, isBrief: model.isMini, notice: model.notice, areas: areas, acceptsKeys: acceptsKeys && !(model.phase == .connected && model.hasPicture))
                            .frame(maxWidth: 360).padding(16)
                    }
                    .transition(fade)
                }
                tipsAndStatistics(in: space.size, showsStatistics: model.showsStatistics && !model.isMini && card == nil)
                if window.isReceivingDrop {
                    DropHint(hostName: model.hostName, destination: model.files.dropDestination, picture: pictureFrame(in: space.size), window: space.size).transition(fade)
                        .animation(animates ? .easeOut(duration: 0.15) : nil, value: model.files.dropDestination)
                }
            }
            .frame(width: space.size.width, height: space.size.height)
            .animation(animates ? .default : nil, value: card == nil)
            .animation(animates ? .default : nil, value: window.tips.current?.id)
            .animation(animates ? .default : nil, value: window.isReceivingDrop)
            .animation(animates ? .default : nil, value: window.showsCapsule)
        }
        .coordinateSpace(.named(Self.space))
        .onChange(of: card?.title) { cardSince = .now }
        .task(id: card?.title) {
            acceptsKeys = false
            try? await Task.sleep(for: keyDelay)
            if !Task.isCancelled { acceptsKeys = true }
        }
    }

    /// - Parameter showsStatistics: 没有画面时，数字都是旧的，不显示。
    @ViewBuilder private func tipsAndStatistics(in size: CGSize, showsStatistics: Bool) -> some View {
        // 窗口最小又开着文件面板时，画面只有三百多点宽，左右摆不下的改成上下摆。
        let row = size.width < 500 ? AnyLayout(VStackLayout(alignment: .trailing, spacing: 8)) : AnyLayout(HStackLayout(alignment: .top, spacing: 12))
        let top = max(0, pictureFrame(in: size).minY) + Self.menuBar
        row {
            ZStack(alignment: .top) {
                if let tip = window.tips.current { StatusTip(tip: tip, areas: areas) { window.tips.close(tip) }.id(tip.id).transition(fade) }
            }
            .frame(maxWidth: .infinity)
            .padding(.top, window.showsCapsule ? max(0, Self.belowCapsule - top) : 0)
            if showsStatistics {
                StatisticsPanel(statistics: model.statistics, chosenFrames: model.request.isFrameRateAutomatic == false ? model.request.framesPerSecond : nil, route: model.route?.kind,
                                isDetailed: Bindable(window).showsStatisticsDetail, areas: areas)
            }
        }
        .padding(.horizontal, 12).padding(.top, top)
        .frame(maxHeight: .infinity, alignment: .top)
    }

    /// 整块画面在哪里。平时居中放着，窗口比它高或比它宽时四周是黑边；放大着看时伸到窗口外面。
    private func pictureFrame(in size: CGSize) -> CGRect {
        if let frame = window.magnifier?.magnifiedPicture { return frame }
        guard let shown = model.displays.first(where: { $0.id == model.showing }), shown.width > 0, shown.height > 0 else { return CGRect(origin: .zero, size: size) }
        let scale = min(size.width / Double(shown.width), size.height / Double(shown.height)), width = Double(shown.width) * scale, height = Double(shown.height) * scale
        return CGRect(x: (size.width - width) / 2, y: (size.height - height) / 2, width: width, height: height)
    }

    /// 打开了「减弱动态效果」就直接出现和消失。
    private var animates: Bool { RemoteTips.rules.fades && !reducesMotion }
    private var fade: AnyTransition {
        animates ? .asymmetric(insertion: .opacity.animation(.easeOut(duration: 0.2)), removal: .opacity.animation(.easeIn(duration: RemoteOverlayView.fadeOut))) : .identity
    }
}

/// 没有画面时，居中的一块。
private struct StatusCard: View {
    let status: RemoteStatus
    /// 这张卡片从什么时候开始说这句话的。
    let since: Date
    /// 小窗放不下，只说出了什么事。说明和别的办法，双击回到大窗口再看。
    let isBrief: Bool
    /// 没有画面时没有提示，一闪而过的通知写在这里。
    let notice: String?
    let areas: ClickableAreas
    let acceptsKeys: Bool

    var body: some View {
        TimelineView(.periodic(from: since, by: 1)) { now in
            let waited = now.date.timeIntervalSince(since), late = waited >= 5 && !isBrief ? status.late : nil
            VStack(spacing: 16) {
                VStack(spacing: 8) {
                    if !isBrief { icon.frame(height: 32) }
                    Text(verbatim: status.title).font(.title2.weight(.semibold))
                    if !isBrief, let detail = late?.detail ?? status.detail { Text(verbatim: detail).foregroundStyle(.secondary) }
                    if let elapsed = elapsed(at: now.date) { Text(verbatim: elapsed).font(.subheadline).foregroundStyle(.secondary).monospacedDigit() }
                }
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                VStack(spacing: 12) {
                    HStack(spacing: 8) { ForEach(status.buttons + (late.map { [$0.button] } ?? []), content: button) }
                    if !isBrief, !status.detours.isEmpty {
                        Menu("其他办法…") { ForEach(status.detours) { Button($0.title, action: $0.press).disabled(!$0.isEnabled) } }
                            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).foregroundStyle(.secondary).fixedSize().clickable(areas)
                    }
                    if !isBrief, let guide = status.guide {
                        Button(guide.title, action: guide.press).buttonStyle(.plain).foregroundStyle(.secondary).fixedSize().clickable(areas)
                    }
                    if let notice { Text(verbatim: notice.asLabel).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true) }
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity)
        }
        .glassEffect(in: .rect(cornerRadius: 22))
    }

    @ViewBuilder private var icon: some View {
        if let symbol = status.symbol { Image(systemName: symbol).font(.system(size: 28)).foregroundStyle(.secondary).accessibilityHidden(true) } else { ProgressView() }
    }

    private func elapsed(at now: Date) -> String? {
        switch status.waiting {
        case .disconnected(let since): String(localized: "已经断开 \(Wording.elapsed(now.timeIntervalSince(since)))")
        // 一下就过去的不用数。
        case .sinceShown where now.timeIntervalSince(since) >= 2: String(localized: "已经 \(Wording.elapsed(now.timeIntervalSince(since)))")
        default: nil
        }
    }

    @ViewBuilder private func button(_ button: RemoteStatus.Button) -> some View {
        let plain = Button(action: button.press) { Text(verbatim: button.title).frame(maxWidth: 160) }.controlSize(.large).buttonBorderShape(.capsule).disabled(!button.isEnabled)
        switch button.role {
        case .recommended: plain.buttonStyle(.borderedProminent).keyboardShortcut(acceptsKeys ? .defaultAction : nil).clickable(areas)
        case .cancel: plain.buttonStyle(.bordered).keyboardShortcut(acceptsKeys ? .cancelAction : nil).clickable(areas)
        case nil: plain.buttonStyle(.bordered).clickable(areas)
        }
    }
}

/// 看得到画面时，顶上的一条。
struct StatusTip: View {
    let tip: RemoteTip
    let areas: ClickableAreas
    let close: () -> Void

    var body: some View {
        Group {
            // 窗口窄、按钮名字又长的时候，字会被挤成一小条，按钮改放到字下面。
            if tip.buttons.isEmpty { row } else { ViewThatFits(in: .horizontal) { row; stacked } }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        // 一两行时正好是整圆角。再高，整圆角就成了鸡蛋。
        .glassEffect(in: .rect(cornerRadius: 26))
        .frame(maxWidth: 620)
    }

    private var row: some View {
        HStack(spacing: 10) {
            icon
            RoomForWords { words }
            buttons
            closeButton
        }
    }

    private var stacked: some View {
        HStack(alignment: .top, spacing: 10) {
            icon
            VStack(alignment: .leading, spacing: 10) {
                words
                HStack(spacing: 10) { buttons }
            }
            closeButton
        }
    }

    private var icon: some View { Image(systemName: tip.symbol).foregroundStyle(.secondary).accessibilityHidden(true) }

    private var words: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(verbatim: tip.title)
            if let detail = tip.detail { Text(verbatim: detail).font(.subheadline).foregroundStyle(.secondary).monospacedDigit() }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var buttons: some View { ForEach(tip.buttons) { Button($0.title, action: $0.press).buttonBorderShape(.capsule).fixedSize().clickable(areas) } }

    @ViewBuilder private var closeButton: some View {
        if tip.stay == .untilClosed {
            Button(action: close) { Image(systemName: "xmark").foregroundStyle(.secondary).frame(width: 20, height: 20).contentShape(.rect) }
                .buttonStyle(.plain).help("关掉这条提示").accessibilityLabel("关掉这条提示").clickable(areas)
        }
    }

    /// 比哪种摆法放得下时，字只算要这么宽：长的本来就要折行，不为它换摆法；短的有多宽算多宽。
    private struct RoomForWords: Layout {
        static let enough: CGFloat = 220

        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            guard proposal.width == nil else { return subviews[0].sizeThatFits(proposal) }
            return subviews[0].sizeThatFits(ProposedViewSize(width: min(subviews[0].sizeThatFits(.unspecified).width, Self.enough), height: proposal.height))
        }

        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) { subviews[0].place(at: bounds.origin, proposal: ProposedViewSize(bounds.size)) }
    }
}

/// 文件拖在画面上时：说清楚松手会存到哪，框住那个文件夹。
private struct DropHint: View {
    let hostName: String
    let destination: DropDestination
    let picture: CGRect
    let window: CGSize

    var body: some View {
        ZStack(alignment: .bottom) {
            if let area = folderArea {
                RoundedRectangle(cornerRadius: 8).fill(.tint.opacity(0.15)).strokeBorder(.tint, lineWidth: 3)
                    .frame(width: area.width, height: area.height).position(x: area.midX, y: area.midY)
            } else {
                RoundedRectangle(cornerRadius: 18).strokeBorder(.tint, style: StrokeStyle(lineWidth: 3, dash: [10, 7])).padding(14)
            }
            if let hint {
                Label { Text(verbatim: hint).lineLimit(1).truncationMode(.middle) } icon: { Image(systemName: "square.and.arrow.down").foregroundStyle(.secondary) }
                    .font(.title3.weight(.medium))
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .glassEffect(in: .capsule)
                    .padding(32)
            }
        }
    }

    /// 那个文件夹露在窗口里的部分：放大着看时，可能只看得见它的一截。
    private var folderArea: CGRect? {
        guard case .folder(let folder) = destination else { return nil }
        let area = CGRect(x: picture.minX + folder.area.minX * picture.width, y: picture.minY + folder.area.minY * picture.height,
                          width: folder.area.width * picture.width, height: folder.area.height * picture.height).intersection(CGRect(origin: .zero, size: window))
        return area.isEmpty ? nil : area
    }

    /// 还没问到的那一小会儿什么都不说，免得说了又改口。
    private var hint: String? {
        switch destination {
        case .asking: nil
        case .receivingFolder: String(localized: "松手就存到「\(hostName.asLabel)」的「下载 → PeaceDesk」")
        case .folder(let folder): String(localized: "松手就存到「\(Wording.folderName(folder.path, home: folder.home))」")
        }
    }
}

// MARK: 点击穿透

/// 盖在画面上的按钮各占哪一块。除了这些地方，点击都要落到画面上。
@MainActor final class ClickableAreas {
    fileprivate var frames: [UUID: CGRect] = [:]
    func contains(_ point: CGPoint) -> Bool { frames.values.contains { $0.contains(point) } }
}

private struct Clickable: ViewModifier {
    let areas: ClickableAreas
    @State private var id = UUID()

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(RemoteOverlay.space)) } action: { areas.frames[id] = $0 }
            .onDisappear { areas.frames[id] = nil }
    }
}

extension View {
    func clickable(_ areas: ClickableAreas) -> some View { modifier(Clickable(areas: areas)) }
}

/// 装着 `RemoteOverlay` 的那一层。系统的承载视图会接住整块地方的点击，这里只让按钮接。
final class RemoteOverlayView: NSHostingView<RemoteOverlay> {
    static let fadeOut = 0.15

    private let areas: ClickableAreas
    /// 画面在的时候不接键盘：点一下提示上的按钮，不能把键盘从画面手里拿走。
    var takesKeyboard = false
    private var hiding: Task<Void, Never>?

    required init(rootView: RemoteOverlay) {
        areas = rootView.areas
        super.init(rootView: rootView)
        safeAreaRegions = []
        sizingOptions = []
        // 底下是黑的舞台或者那台 Mac 的画面，字一直是白的，不跟着这台 Mac 的深浅外观变。
        appearance = NSAppearance(named: .darkAqua)
        let window = rootView.window
        window.tips.follow(rootView.model)
        window.firstPicture.follow(rootView.model)
        window.desktopSize.follow(rootView.model)
        window.network.follow(rootView.model)
        window.ask = { [weak self] question in if let window = self?.window { question.ask(on: window) } }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { takesKeyboard }

    override func hitTest(_ point: NSPoint) -> NSView? { areas.contains(convert(point, from: superview)) ? super.hitTest(point) : nil }

    /// 没东西要说时整层拿掉，不是变透明：画面上面多盖一层，系统就不能把它直接送上屏幕，会多出延迟。
    func setNeeded(_ isNeeded: Bool) {
        hiding?.cancel()
        guard !isNeeded, !isHidden, RemoteTips.rules.fades else { return isHidden = !isNeeded }
        // 最后一条还在淡出。
        hiding = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.fadeOut))
            if !Task.isCancelled { self?.isHidden = true }
        }
    }
}

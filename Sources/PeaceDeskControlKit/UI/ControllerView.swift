import PeaceDeskCore
import PeaceDeskLink
import SwiftUI

/// 「我的 Mac」窗口的内容。窗口跟着它自己的大小走。
struct ControllerView: View {
    let state: DevicesWindowState
    private var model: ControllerModel { state.model }

    var body: some View {
        let page = state.page
        WholePoints {
            VStack(spacing: 0) {
                VStack(spacing: 0) {
                    // 排成行时标题栏有底，贴着它像是被切掉了一截。
                    if page != .pairing || state.linkProblem != nil { notice.padding(.top, page == .list ? 8 : 0).padding(.horizontal, 20) }
                    switch page {
                    case .pairing: PairingView(state: state)
                    case .searching: Searching(isBlocked: model.isLocalNetworkDenied, perform: model.perform) { state.pairByAddress() }.frame(maxHeight: .infinity)
                    case .card, .list:
                        // 放得下就不滚动，剩下的地方用来居中。
                        ViewThatFits(in: .vertical) {
                            macs(on: page)
                            ScrollView { macs(on: page) }
                        }
                    }
                }
                // 不算接在下面的那一行。算在一起的话，它占掉居中剩下的地方，上面的就会动。
                .frame(minHeight: page == .list ? nil : 388)
                if !hasRoomBelow(on: page) { updateNote(on: page) }
            }
            .frame(width: page == .list ? 520 : 420).frame(maxHeight: 608)
            .overlay(alignment: .bottom) { if hasRoomBelow(on: page) { updateNote(on: page) } }
        }
        .sheet(item: Binding { panel } set: { state.sheet = $0 }) { sheet in
            switch sheet {
            case .rename(let id): with(id) { host in RenameSheet(host: host, save: { model.perform(.rename(id, to: $0)) }, close: closeSheet) }
            case .addresses(let id): with(id) { host in AddressSheet(host: host, save: { model.perform(.setAddresses(id, $0)) }, close: closeSheet) }
            case .emergency(let id): with(id) { host in EmergencySheet(host: host, perform: model.perform, close: closeSheet) }
            case .howToUpdate: HowToUpdateSheet(copyAddress: { model.perform(.copyAddress(.guide)) }, close: closeSheet)
            case .remove: EmptyView()
            }
        }
        .alert(Text(verbatim: String(localized: "删除「\(removing?.name.asLabel ?? "")」？")), isPresented: Binding { removing != nil } set: { if !$0 { closeSheet() } }, presenting: removing) { host in
            RemovalChoices { model.perform(.removeHost(host.id)) }
        } message: { _ in Text(RemovalChoices.consequence) }
    }

    @ViewBuilder private func macs(on page: DevicesPage) -> some View {
        let strangers = state.strangers, usual = model.hosts.max { ($0.lastConnectedAt ?? .distantPast) < ($1.lastConnectedAt ?? .distantPast) }?.id
        if page == .card {
            VStack(spacing: 0) {
                Group {
                    if let host = model.hosts.first {
                        SavedMac(host: host, style: .card, isUsual: true, state: state)
                    } else if let stranger = strangers.first {
                        MacEntry(style: .card, name: stranger.name, open: { state.pair(with: stranger) }) { EmptyView() } buttons: {
                            Button("配对") { state.pair(with: stranger) }.keyboardShortcut(.defaultAction)
                        }
                    }
                }
                .padding(.bottom, 32).frame(maxHeight: .infinity)
                if !model.hosts.isEmpty, !strangers.isEmpty { neighbours(strangers).padding([.horizontal, .bottom], 20) }
            }
        } else {
            VStack(spacing: 20) {
                if !model.hosts.isEmpty {
                    VStack(spacing: 8) { ForEach(model.hosts) { SavedMac(host: $0, style: .row, isUsual: $0.id == usual, state: state) } }
                }
                if !strangers.isEmpty { neighbours(strangers) }
            }
            .padding(EdgeInsets(top: 8, leading: 20, bottom: 20, trailing: 20))
        }
    }

    /// 正中间只摆着一台，或者一台都没有，下面本来就空着：放在那里，上面的不会动。别的时候接在最后，窗口往下长一截。
    ///
    /// 一台都没有的那页字多，顶上再多一条，下面就不空了。
    private func hasRoomBelow(on page: DevicesPage) -> Bool { page == .searching && state.linkProblem == nil || page == .card && (model.hosts.isEmpty || state.strangers.isEmpty) }

    @ViewBuilder private func updateNote(on page: DevicesPage) -> some View {
        if page != .pairing, let updates = model.updates { UpdateNote(updates: updates, hasPairedMac: !model.hosts.isEmpty).padding(EdgeInsets(top: 0, leading: 20, bottom: 16, trailing: 20)) }
    }

    /// 好几台时不替人挑，所以都不是默认按钮。
    private func neighbours(_ strangers: [NearbyHost]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("附近的 Mac").font(.headline)
            ForEach(strangers.prefix(50)) { stranger in
                MacEntry(style: .row, name: stranger.name, open: { state.pair(with: stranger) }) { EmptyView() } buttons: { Button("配对") { state.pair(with: stranger) } }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 一次只说一件。人刚点的网址先说；没有「本地网络」授权时，别的都无从说起。
    @ViewBuilder private var notice: some View {
        if let problem = state.linkProblem {
            Notice(text: problem)
        } else if model.isLocalNetworkDenied {
            Notice(text: String(localized: "没给「本地网络」授权，\n附近的 Mac 找不到，也连不上。")) { model.perform(.openLocalNetworkSettings) }
        } else if !state.isOnPrivateNetwork, model.hosts.contains(where: needsPrivateNetwork) {
            Notice(text: String(localized: "不在家的话，先打开 Tailscale 一类的应用。"))
        }
    }

    /// 不在附近，也没从别的路试通，只剩私有网络这一条。
    private func needsPrivateNetwork(_ host: SavedHost) -> Bool {
        let standing = state.standing(of: host)
        return standing.dot == .unknown && standing.step == .connect && ((host.learnedAddresses ?? []) + host.addresses).contains { HostAddress($0)?.isOnPrivateNetwork == true }
    }

    /// 删除用系统的提醒，别的是自己的小窗口。
    private var panel: HostSheet? { if case .remove = state.sheet { nil } else { state.sheet } }

    private var removing: SavedHost? {
        guard case .remove(let id) = state.sheet else { return nil }
        return model.hosts.first { $0.id == id }
    }

    private func closeSheet() { state.sheet = nil }

    @ViewBuilder private func with(_ id: DeviceID, @ViewBuilder content: (SavedHost) -> some View) -> some View {
        if let host = model.hosts.first(where: { $0.id == id }) { content(host) }
    }
}

/// 把大小凑成整点。放进窗口的内容都要经过它。
///
/// 窗口的大小只能是整点。内容带着小数，系统就在两个大小之间来回改，最后抛异常，应用跟着就没了。
struct WholePoints: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let size = subviews[0].sizeThatFits(proposal)
        return CGSize(width: size.width.rounded(.up), height: size.height.rounded(.up))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) { subviews[0].place(at: bounds.origin, proposal: ProposedViewSize(bounds.size)) }
}

/// 窗口顶上的一条：出了什么事，能处理就给按钮。
private struct Notice: View {
    let text: String
    var openSettings: (() -> Void)?

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(verbatim: text).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
            if let openSettings { Button("去打开", action: openSettings).fixedSize() }
        }
        .padding(12).background(.quinary, in: .rect(cornerRadius: 10))
    }
}

/// 配对过的一台。
struct SavedMac: View {
    let host: SavedHost
    let style: MacEntryStyle
    /// 回车对着它。
    let isUsual: Bool
    let state: DevicesWindowState

    var body: some View {
        let standing = state.standing(of: host), menu = HostMenu(host: host, state: state)
        MacEntry(style: style, name: host.name, macModel: host.macModel, addresses: host.addressesAsHelp, open: { go(standing.step) }) {
            VStack(alignment: style == .card ? .center : .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Circle().fill(color(of: standing.dot)).frame(width: 8, height: 8).accessibilityHidden(true)
                    Text(verbatim: standing.text).lineLimit(1)
                }
                if state.model.updates?.isOutdated(host.hostVersion) == true {
                    HStack(spacing: 6) {
                        Text("那台上的 PeaceDeskHost 有新版")
                        // 这几行都是灰的，链接要自己上色才看得出能点。
                        Button("怎么更新…") { state.sheet = .howToUpdate }.buttonStyle(.link).foregroundStyle(.link)
                    }
                    .font(.subheadline)
                }
            }
        } buttons: {
            Button(title(of: standing.step)) { go(standing.step) }.keyboardShortcut(isUsual ? .defaultAction : nil)
            // 用图标的话，按钮会比旁边的矮一截。
            Menu { menu } label: { Text("⋯") }.menuIndicator(.hidden).fixedSize().help("更多").accessibilityLabel("更多")
        }
        .contextMenu { menu }
    }

    private func title(of step: HostStanding.Step) -> String {
        switch step {
        case .connect: String(localized: "连接")
        case .returnToWindow: String(localized: "回到窗口")
        case .pairAgain: String(localized: "配对")
        }
    }

    private func color(of dot: HostStanding.Dot) -> Color {
        switch dot {
        case .good: .green
        case .attention: .orange
        case .unknown: .secondary
        }
    }

    private func go(_ step: HostStanding.Step) {
        switch step {
        case .connect: state.model.perform(.connect(host.id))
        case .returnToWindow: state.model.perform(.showWindow(host.id))
        case .pairAgain:
            if state.isNearby(host.id) { state.pair(with: NearbyHost(id: host.id, name: host.name)) } else { state.pairByAddress(host.systemAddress(isAtHome: true) ?? "") }
        }
    }
}

/// 「⋯」和右键菜单里的几项。
struct HostMenu: View {
    let host: SavedHost
    let state: DevicesWindowState

    var body: some View {
        let model = state.model
        // 被拒也可能是一时的，例如它刚开机、时钟不对。重新配对要两台 Mac 前都有人，人在外面时得能直接再试。
        if state.standing(of: host).step == .pairAgain { Button("再连一次") { model.perform(.connect(host.id)) } }
        // 用哪个用户名、那台 Mac 是不是真的，要连上过一次才知道。
        Button(host.terminal == nil ? "打开终端（先连接一次）" : "打开终端") { model.perform(.openTerminal(host.id)) }.disabled(host.terminal == nil)
        Button("打开屏幕共享") { model.perform(.openScreenSharing(host.id)) }
        // 连过一次，它说过能不能，才知道有没有这一项。
        if host.terminal?.isForwardingAuthorized != nil { Button("端口映射…") { model.perform(.showPorts(host.id)) } }
        Divider()
        Button("改名…") { state.sheet = .rename(host.id) }
        Button("地址…") { state.sheet = .addresses(host.id) }
        if model.hosts.count == 1 { Toggle("打开应用就连接", isOn: Binding { model.connectsOnLaunch } set: { model.perform(.setConnectsOnLaunch($0)) }) }
        // 第二个 Text 是下面的一行小字。
        Button { model.perform(.copyQuickLink(host.id)) } label: {
            Text("拷贝快捷网址")
            Text("放进书签、快捷指令，一点就连上")
        }
        if let trusts = host.trustsQuickLinks { Toggle("打开它的快捷网址时不再问", isOn: Binding { trusts } set: { model.perform(.setTrustsQuickLinks(host.id, $0)) }) }
        Button("连不上时的办法…") { state.sheet = .emergency(host.id) }
        Divider()
        Button("删除…", role: .destructive) { state.sheet = .remove(host.id) }
    }
}

/// 一台都没有时，只说一件事：去另一台上装 PeaceDeskHost。装好它会自己出现，所以填地址只是一行小字。
private struct Searching: View {
    /// 没有「本地网络」授权，等多久都找不到。
    let isBlocked: Bool
    let perform: (ControllerAction) -> Void
    let askAddress: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            MacPicture(size: 128)
            Text(isBlocked ? "现在找不到附近的 Mac" : "先在另一台 Mac 上装 PeaceDeskHost").font(.title2.weight(.semibold)).padding(.top, 4)
            Text(isBlocked ? "打开授权以后，那台 Mac 会自己出现在这里。" : "装在要被控制的那台上。在它上面打开：").foregroundStyle(.secondary).padding(.top, 4)
            if !isBlocked {
                AddressForOtherMac(.guide) { perform(.copyAddress(.guide)) } sendByAirDrop: { perform(.sendAddressByAirDrop(.guide)) }.padding(.top, 12)
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("装好打开以后，它会自己出现在这里")
                }
                .font(.subheadline).foregroundStyle(.secondary).padding(.top, 20)
            }
            Button("用地址配对…", action: askAddress).buttonStyle(.accessoryBar).font(.subheadline).padding(.top, 20)
        }
        .multilineTextAlignment(.center).padding(EdgeInsets(top: 0, leading: 32, bottom: 32, trailing: 32))
    }
}

private extension SavedHost {
    /// 地址平时不出现，鼠标停在这台上面时才显示。
    var addressesAsHelp: String {
        ([lastAddress].compactMap(\.self) + (learnedAddresses ?? []) + addresses).prefix(20).reduce(into: [String]()) { if !$0.contains($1.asLabel) { $0.append($1.asLabel) } }.prefix(5).joined(separator: "\n")
    }
}

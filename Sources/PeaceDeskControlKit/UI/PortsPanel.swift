import AppKit
import PeaceDeskCore
import SwiftUI

/// 「端口映射」窗口，一台 Mac 一个。
@MainActor final class PortsWindowController: NSWindowController, NSWindowDelegate {
    let model: PortsModel
    /// 人看不看得见这个面板。
    var onVisibilityChange: (Bool) -> Void = { _ in }
    private var follower: ModelFollower?

    init(model: PortsModel) {
        self.model = model
        let window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: true), content = NSHostingController(rootView: PortsPanel(model: model))
        // 大小由人定，内容放不下就滚动。
        content.sizingOptions = []
        window.contentViewController = content
        window.setContentSize(NSSize(width: 460, height: 360))
        window.contentMinSize = NSSize(width: 400, height: 260)
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        // 远程窗口在全屏时，出现在它上面，不把人带到别的桌面去。
        window.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        window.center()
        super.init(window: window)
        window.delegate = self
        follower = ModelFollower { [weak window] in window?.title = String(localized: "端口映射 · \(model.hostName.asLabel)") }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func windowDidChangeOcclusionState(_ notification: Notification) { onVisibilityChange(window?.occlusionState.contains(.visible) == true) }
    func windowWillClose(_ notification: Notification) { onVisibilityChange(false) }
}

struct PortsPanel: View {
    let model: PortsModel
    /// 等那台 Mac 说授权好了。
    var patience = Duration.seconds(5)

    var body: some View {
        VStack(spacing: 0) {
            if model.mappings.isEmpty {
                Text("那台 Mac 上跑着的网页和服务，加进来以后，在这台用 localhost 就能打开。")
                    .foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 270).padding(20).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(spacing: 8) {
                        // 换了一步就是另一条，「正在授权」这类状态不带过去。
                        if let notice = model.notice { NoticeBar(notice: notice, patience: patience, perform: model.perform).id(notice.button) }
                        ForEach(model.mappings) { PortRow(model: model, mapping: $0) }
                    }
                    .padding(20)
                }
            }
            Divider()
            PortAdder(model: model).padding(EdgeInsets(top: 12, leading: 20, bottom: 12, trailing: 20))
        }
    }
}

/// 映射用不了的原因，配一个能处理它的按钮。
struct PortsNotice: Equatable {
    var text: String
    var button: String?
    var action: PortsAction?
}

struct PortStatus: Equatable {
    enum Dot: Equatable { case good, attention, unknown }
    var dot: Dot
    var text: String
}

extension PortsModel {
    /// 一次只说一件：差哪一步，或者这条 ssh 怎么了。
    var notice: PortsNotice? {
        guard mappings.contains(where: \.isOn) else { return nil }
        let name = hostName.asLabel
        switch obstacle {
        case .notConnected:
            return PortsNotice(text: String(localized: "先连接一次「\(name)」，让它允许这台 Mac 用它的端口。"), button: String(localized: "连接"), action: .connect)
        case .remoteLoginOff where link == nil:
            return PortsNotice(text: String(localized: "「\(name)」没打开「远程登录」。到它的「系统设置 → 通用 → 共享」里打开，只允许你自己的账号。"))
        case .notAuthorized(opensTerminal: true):
            return PortsNotice(text: String(localized: "以前的授权只能开终端。再授权一次，就能用「\(name)」的端口。"), button: String(localized: "授权"), action: .authorize)
        case .notAuthorized(opensTerminal: false):
            return PortsNotice(text: String(localized: "授权以后，才能用「\(name)」的端口，开它的终端也不用输密码。钥匙只在这台 Mac 上，随时能收回。"), button: String(localized: "授权"), action: .authorize)
        case .noAnswerYet, .remoteLoginOff, nil:
            break
        }
        return switch link {
        case .waiting(let reason, let seconds): PortsNotice(text: String(localized: "\(reason)。\(seconds) 秒后再试。"), button: String(localized: "现在就试"), action: .retry)
        case .stopped(let reason): PortsNotice(text: String(localized: "\(reason)。"), button: String(localized: "再试"), action: .retry)
        case .connecting, .connected, nil: nil
        }
    }

    /// 关着的不说话。
    func status(of mapping: PortMapping) -> PortStatus? {
        guard mapping.isOn else { return nil }
        switch link {
        case .connected: break
        case .connecting: return PortStatus(dot: .unknown, text: String(localized: "正在连"))
        case .waiting, .stopped: return PortStatus(dot: .unknown, text: String(localized: "没连上"))
        case nil: return PortStatus(dot: .unknown, text: obstacle == .noAnswerYet ? String(localized: "正在连") : String(localized: "还没连"))
        }
        return switch answers[mapping.id] {
        case .listening: PortStatus(dot: .good, text: String(localized: "通了"))
        case .nobodyListening: PortStatus(dot: .attention, text: mapping.address.map { String(localized: "\($0) 的 \(mapping.port) 端口没有东西在听") } ?? String(localized: "那台 Mac 的 \(mapping.port) 端口没有东西在听"))
        case .silent: PortStatus(dot: .attention, text: mapping.address.map { String(localized: "\($0) 没有回音") } ?? String(localized: "那台 Mac 没有回音"))
        case .unknownAddress: PortStatus(dot: .attention, text: String(localized: "那台 Mac 找不到 \(mapping.address ?? String(localized: "那台 Mac"))"))
        case .forbidden: PortStatus(dot: .attention, text: String(localized: "那台 Mac 不让用这个端口"))
        case .failed: PortStatus(dot: .attention, text: String(localized: "没接通"))
        case nil: PortStatus(dot: .unknown, text: String(localized: "正在看通不通"))
        }
    }

    /// 现在打开它，多半打得开。
    func canOpen(_ mapping: PortMapping) -> Bool {
        guard mapping.isOn, link == .connected else { return false }
        return switch answers[mapping.id] {
        case .listening, .silent, nil: true
        case .nobodyListening, .unknownAddress, .forbidden, .failed: false
        }
    }

    func localPort(of mapping: PortMapping) -> UInt16 { localPorts[mapping.id] ?? mapping.localPort }

    /// 开发用的网页都是 http，只有这两个端口照惯例是 https。
    func url(of mapping: PortMapping) -> URL? { URL(string: "\([443, 8_443].contains(mapping.port) ? "https" : "http")://localhost:\(localPort(of: mapping))") }
}

private struct PortRow: View {
    let model: PortsModel
    let mapping: PortMapping

    var body: some View {
        let localPort = model.localPort(of: mapping)
        let title = mapping.address.map { String(localized: "\($0) 的 \(mapping.port) → localhost:\(localPort)") } ?? "\(mapping.port) → localhost:\(localPort)"
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: title).monospacedDigit().lineLimit(1).truncationMode(.middle).help(title)
                if let status = model.status(of: mapping) {
                    HStack(spacing: 6) {
                        Circle().fill(color(of: status.dot)).frame(width: 7, height: 7).accessibilityHidden(true)
                        Text(verbatim: status.text).lineLimit(1).truncationMode(.middle).help(status.text)
                    }
                    .font(.subheadline).foregroundStyle(.secondary)
                    if localPort != mapping.localPort {
                        Text(verbatim: String(localized: "这台 Mac 的 \(mapping.localPort) 端口有别的应用在用，换成了 \(localPort)")).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button("打开") { model.url(of: mapping).map { model.perform(.open($0)) } }.disabled(!model.canOpen(mapping))
            Toggle("映射 \(title)", isOn: isOn).toggleStyle(.switch).controlSize(.small).labelsHidden()
            Button { model.perform(.save(model.mappings.filter { $0.id != mapping.id })) } label: { Image(systemName: "trash") }
                .buttonStyle(.borderless).help("删除").accessibilityLabel("删除 \(title)")
        }
        .frame(minHeight: 34).padding(.horizontal, 12).padding(.vertical, 8).background(.quinary, in: .rect(cornerRadius: 10))
    }

    private var isOn: Binding<Bool> {
        Binding { mapping.isOn } set: { isOn in
            model.perform(.save(model.mappings.map {
                var changed = $0
                if changed.id == mapping.id { changed.isOn = isOn }
                return changed
            }))
        }
    }

    private func color(of dot: PortStatus.Dot) -> Color {
        switch dot {
        case .good: .green
        case .attention: .orange
        case .unknown: .secondary
        }
    }
}

private struct NoticeBar: View {
    let notice: PortsNotice
    let patience: Duration
    let perform: (PortsAction) -> Void
    /// 授权是那台 Mac 来做的。成了，这一条就换掉了；过一会儿还在，就是没成。
    @State private var isAsking = false
    @State private var hasFailed = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityHidden(true)
            Text(verbatim: .paragraph(hasFailed ? String(localized: "没授权成。") : nil, notice.text)).monospacedDigit().fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
            if let button = notice.button, let action = notice.action {
                Button(button) { tap(action) }.buttonStyle(.borderedProminent).disabled(isAsking).fixedSize()
            }
        }
        .padding(12).background(.quinary, in: .rect(cornerRadius: 10))
    }

    private func tap(_ action: PortsAction) {
        perform(action)
        guard action == .authorize else { return }
        (isAsking, hasFailed) = (true, false)
        Task {
            try? await Task.sleep(for: patience)
            (isAsking, hasFailed) = (false, true)
        }
    }
}

/// 加一条：填一个数字就行。
private struct PortAdder: View {
    let model: PortsModel
    @State private var draft = PortDraft()
    @State private var showsMore = false
    /// 点了「加上」才说哪里不对，不在人打字的时候挑错。
    @State private var problem: String?
    @FocusState private var isPortFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                TextField("端口", text: $draft.port, prompt: Text("那台 Mac 的端口，例如 3000")).labelsHidden().focused($isPortFocused)
                Button("加上", action: add).disabled(draft.read(besides: model.mappings) == .unfinished)
            }
            DisclosureGroup("在它局域网里的别的设备上", isExpanded: $showsMore) {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 8, verticalSpacing: 8) {
                    GridRow {
                        Text("地址")
                        TextField("地址", text: $draft.address, prompt: Text("例如 nas.local")).labelsHidden()
                    }
                    GridRow {
                        Text("这台 Mac 的端口")
                        TextField("这台 Mac 的端口", text: $draft.localPort, prompt: Text("不填就用同一个")).labelsHidden()
                    }
                }
                .padding(.top, 8)
            }
            if let problem { Text(verbatim: problem).font(.subheadline).foregroundStyle(.secondary) }
        }
        .textFieldStyle(.roundedBorder).onSubmit(add)
        .onChange(of: draft) { problem = nil }
        .onAppear { isPortFocused = true }
    }

    private func add() {
        switch draft.read(besides: model.mappings) {
        case .unfinished: break
        case .problem(let text): problem = text
        case .ready(let mapping):
            model.perform(.save(model.mappings + [mapping]))
            (draft, showsMore, isPortFocused) = (PortDraft(), false, true)
        }
    }
}

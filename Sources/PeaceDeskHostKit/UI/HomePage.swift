import PeaceDeskCore
import SwiftUI

/// 平时看到的那一页，一页到底：这台 Mac 和一句结论、能连它的 Mac、要处理的问题、可以先做的、开关。
struct HomePage: View {
    let model: HostModel
    let state: HostWindowState

    var body: some View {
        Form {
            // 这台 Mac 和第一段的标题放在一起：单独成一段，四周会画出卡片；让那一段空着，下一段的标题又会变成它的脚注。
            Section { devices } header: {
                VStack(alignment: .leading, spacing: 26) {
                    header
                    Text("能连它的 Mac")
                }
            }
            let issues = model.issues
            if !issues.isEmpty {
                Section("要处理的问题") {
                    ForEach(issues) { NoticeRow(check: $0, perform: model.perform, isBusy: model.isBusy(with: $0)) }
                }
            }
            suggestions
            switches
            footer
        }
        .formStyle(.grouped)
    }

    // MARK: 这台 Mac 和结论

    private var header: some View {
        let standing = HostStanding(model)
        return VStack(spacing: 6) {
            MachinePicture(model: model.macModel).padding(.bottom, 10)
            Text(model.hostName).font(.title.weight(.semibold)).lineLimit(1).truncationMode(.middle).help(model.hostName)
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Circle().fill(tint(of: standing)).frame(width: 8, height: 8).accessibilityHidden(true)
                Text(standing.title).lineLimit(3).fixedSize(horizontal: false, vertical: true)
            }
            switch standing {
            case .controlled(let controller):
                TimelineView(.periodic(from: min(controller.since, .now), by: 60)) { context in
                    detail(controller.duration(at: context.date)).help("地址 \(controller.address)")
                }
                Button("断开") { model.perform(.disconnectController) }.padding(.top, 6)
                detail(String(localized: "断开以后，要在那台 Mac 上重新点「连接」。"))
            case .stopped: Button("恢复接受连接") { model.perform(.resumeAccepting) }.keyboardShortcut(.defaultAction).padding(.top, 6)
            case .notListening(let reason): detail(String(localized: "一直这样，就重启这台 Mac。")).help(reason)
            case .offline: detail(String(localized: "连上 Wi-Fi，或者插上网线。"))
            case .troubled, .controlsOnlyChosenApps, .unpaired, .limited, .ready: EmptyView()
            }
        }
        .font(.body)
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
    }

    private func detail(_ text: String) -> some View { Text(text).font(.subheadline).foregroundStyle(.secondary) }

    /// 绿是现在就能连，橙是有事要处理，红是正在被控制。
    private func tint(of standing: HostStanding) -> Color {
        if case .controlled = standing { .red } else if model.needsAttention { .orange } else { .green }
    }

    // MARK: 能连它的 Mac

    @ViewBuilder private var devices: some View {
        ForEach(model.devices) { device in
            HStack(spacing: 8) {
                Text(device.name.asName()).lineLimit(1).truncationMode(.middle).help(device.name.asName())
                Spacer(minLength: 12)
                Text(isInControl(device) ? "正在控制" : device.lastConnectedAt.map { "上次连接 \($0.spoken)" } ?? "还没有连过").font(.subheadline).foregroundStyle(.secondary).fixedSize()
                Menu { DeviceMenu(device: device, model: model, state: state) } label: { Label("更多", systemImage: "ellipsis") }
                    .labelStyle(.iconOnly)
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
            }
        }
        if model.devices.isEmpty {
            HStack {
                Text("配对一次，以后就能直接连过来。").foregroundStyle(.secondary)
                Spacer(minLength: 8)
                pair.keyboardShortcut(.defaultAction)
            }
            history
        } else {
            HStack {
                pair.buttonStyle(.link)
                Spacer(minLength: 12)
                history
            }
        }
    }

    private var pair: some View {
        Button("配对新的 Mac…") {
            model.startPairing()
            state.page = .pairing
        }
    }

    private var history: some View { Button("连接记录…") { state.page = .connectionHistory }.buttonStyle(.link) }

    /// 模型只给了正在控制的那一台的名字。两台同名时分不清是哪台，宁可不标。
    private func isInControl(_ device: PairedDevice) -> Bool {
        device.name == model.controller?.name && model.devices.count { $0.name == device.name } == 1
    }

    // MARK: 不急的

    @ViewBuilder private var suggestions: some View {
        let untriedLock = model.untriedLock, count = model.worthDoing.count
        if untriedLock != nil || count > 0 {
            Section {
                if let untriedLock { NoticeRow(check: untriedLock) { _ in state.rehearse(model) } }
                if count > 0 {
                    Button { state.page = .departure } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "checklist").foregroundStyle(.secondary).frame(width: 18).accessibilityHidden(true)
                            Text("出门前还有 \(count) 件事值得做").frame(maxWidth: .infinity, alignment: .leading)
                            Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary).accessibilityHidden(true)
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    // MARK: 开关

    private var switches: some View {
        Section {
            toggle(String(localized: "接受连接"), isOn: model.isAccepting, warning: String(localized: "没人能连进来，只能在这台 Mac 上恢复。")) { model.perform($0 ? .resumeAccepting : .stopAccepting) }
            toggle(String(localized: "登录时自动打开"), isOn: model.startsAtLogin, warning: String(localized: "重启以后，要有人到这台 Mac 前面打开它，才能再连。")) { model.perform(.setStartsAtLogin($0)) }
            toggle(String(localized: "断开后锁屏"), isOn: model.locksWhenDisconnected, warning: String(localized: "断开以后，桌面会一直敞着。"),
                   note: model.isBlankWhenLocked == true ? String(localized: "这台 Mac 锁屏后从外面看不到画面，要用系统的「屏幕共享」解锁。") : nil) { model.perform(.setLocksWhenDisconnected($0)) }
            if let updates = model.updates {
                toggle(String(localized: "每天自动检查更新"), isOn: updates.dailyChecks == .on, warning: String(localized: "打开后每天问一次 GitHub 最新是哪一版，不说你是谁、装的是哪一版。")) { updates.setChecksDaily($0) }
            }
        }
    }

    /// 关着时才说后果；开着就是平常的样子，不用解释。
    private func toggle(_ title: String, isOn: Bool, warning: String, note: String? = nil, set: @escaping (Bool) -> Void) -> some View {
        Toggle(isOn: Binding { isOn } set: { set($0) }) {
            Text(title)
            if let caption = isOn ? note : warning { Text(caption) }
        }
    }

    private var footer: some View {
        Section {} footer: {
            HStack {
                Button("出门前看一眼…") { state.page = .departure }.buttonStyle(.link)
                Menu("帮助") { HelpMenu(model: model, state: state) }.menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).foregroundStyle(.link).fixedSize()
                Spacer()
                if let updates = model.updates, let newer = updates.newer {
                    Button("有新版 \(newer.version.description)…") { updates.tellAboutNewer() }.buttonStyle(.link)
                } else if let version = model.version {
                    Text("版本 \(version)").foregroundStyle(.secondary)
                }
            }
            .font(.subheadline)
        }
    }
}

/// 「⋯」里的东西。
struct DeviceMenu: View {
    let device: PairedDevice
    let model: HostModel
    let state: HostWindowState

    var body: some View {
        Button("取消配对…") {
            Task {
                if await state.confirm(.removing(device)) { model.perform(.removeDevice(device.id)) }
            }
        }
    }
}

/// 这台 Mac 的真实机型图，和「关于本机」里的一样。
struct MachinePicture: View {
    let model: String?

    var body: some View {
        Group {
            if let picture = model.flatMap(MacModel.picture(of:)).flatMap(Self.trimmed) {
                let scale = 128 / CGFloat(max(picture.width, picture.height))
                Image(decorative: picture, scale: 1).resizable().interpolation(.high).frame(width: CGFloat(picture.width) * scale, height: CGFloat(picture.height) * scale)
            } else {
                Image(systemName: "desktopcomputer").font(.system(size: 72)).foregroundStyle(.secondary)
            }
        }
        .accessibilityHidden(true)
    }

    /// 系统的图四周空着一圈，每种机型不一样宽：Mac mini 上下各空三成，iMac 几乎不空。不裁掉，名字离图就忽远忽近。
    static func trimmed(_ picture: NSImage) -> CGImage? {
        let side = 128
        var whole = CGRect(x: 0, y: 0, width: side * 4, height: side * 4)
        guard let image = picture.cgImage(forProposedRect: &whole, context: nil, hints: nil),
              let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue),
              let alpha = context.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        let drawn = (0..<side * side).filter { alpha[$0] > 16 }, columns = drawn.map { $0 % side }
        guard let top = drawn.first, let bottom = drawn.last, let left = columns.min(), let right = columns.max() else { return nil }
        let rows = top / side...bottom / side, scale = CGFloat(image.width) / CGFloat(side)
        return image.cropping(to: CGRect(x: CGFloat(left) * scale, y: CGFloat(rows.lowerBound) * scale, width: CGFloat(right - left + 1) * scale, height: CGFloat(rows.count) * scale))
    }
}

extension Date {
    /// 「今天 09:05」「2026年3月2日 09:05」。写法跟着界面的语言走，见 `Locale.interface`。
    var spoken: String { Self.spokenFormat.string(from: self) }

    private static let spokenFormat = {
        let format = DateFormatter()
        format.locale = .interface
        format.dateStyle = .medium
        format.timeStyle = .short
        format.doesRelativeDateFormatting = true
        return format
    }()
}

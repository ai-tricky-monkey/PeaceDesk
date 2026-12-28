import PeaceDeskCore
import SwiftUI

struct PairingPage: View {
    /// 数字出来后要过这么久才收「一致」。人可能正在打字，顺手一个回车不能把陌生的 Mac 放进来。
    static let readingTime: TimeInterval = 1

    let model: HostModel
    let state: HostWindowState
    /// 点过「一致」以后模型里就没有数字了，人却还要拿它去和另一台的屏幕对。
    @State private var code: String?
    /// 已经摆出来够久、可以点「一致」的那个数字。
    @State private var readCode: String?
    @State private var showsAddresses = false

    var body: some View {
        CenteredPage { stage }
            .onChange(of: model.pairing, initial: true) { _, pairing in
                switch pairing {
                case .comparing(let code, _): self.code = code
                case .waitingForOther: break
                case .closed, .waiting, .nobodyCame, .paired, .failed: code = nil
                }
            }
            .task(id: code) {
                readCode = nil
                guard let code, (try? await Task.sleep(for: .seconds(Self.readingTime))) != nil else { return }
                readCode = code
            }
    }

    @ViewBuilder private var stage: some View {
        switch model.pairing {
        // 刚点下去，马上就好。
        case .closed:
            ProgressView().controlSize(.small)
            cancel
        case .waiting(let until):
            MachinePicture(model: model.macModel)
            CenteredHeading(title: String(localized: "在另一台 Mac 的 PeaceDesk 里，点「\(model.hostName)」旁边的「配对」"), detail: String(localized: "两台 Mac 要在同一个网络里。"))
            stoppedNotice(String(localized: "已停止接受连接，那边的列表里看不到这台 Mac。"))
            VStack(spacing: 8) {
                Button("列表里没有？") { showsAddresses.toggle() }.buttonStyle(.link)
                if showsAddresses { addresses }
            }
            cancel
            // 从整秒往回数一小时起步，每次刷新正好落在秒数变化的那一刻。
            TimelineView(.periodic(from: until.addingTimeInterval(-3_600), by: 1)) { context in
                let left = max(0, Int(until.timeIntervalSince(context.date).rounded()))
                Text("还等 \(left / 60):\(left % 60 < 10 ? "0" : "")\(left % 60)").font(.subheadline).monospacedDigit().foregroundStyle(.secondary)
            }
        case .nobodyCame:
            symbol("clock.fill", .secondary)
            CenteredHeading(title: String(localized: "还没等到那台 Mac"), detail: String(localized: "在那边点这台旁边的「配对」。"))
            closeOrPairAgain(String(localized: "再等两分钟"))
        case .comparing(let code, let name):
            CenteredHeading(title: String(localized: "「\(name.asName())」想和这台 Mac 配对"), detail: String(localized: "两台 Mac 上的数字一模一样，就都点「一致」。"))
            digits(code)
            HStack(spacing: 12) {
                Button("不一致") { model.perform(.answerPairing(matches: false)) }.keyboardShortcut(.cancelAction)
                Button("一致") { model.perform(.answerPairing(matches: true)) }.keyboardShortcut(.defaultAction).disabled(readCode != code)
            }
            .controlSize(.large)
        case .waitingForOther(let name):
            CenteredHeading(title: String(localized: "在「\(name.asName())」上也点「一致」"), detail: String(localized: "两台都点了才算配好。"))
            if let code { digits(code) }
            HStack(spacing: 12) {
                ProgressView().controlSize(.small)
                cancel
            }
        case .paired(let name):
            symbol("checkmark.circle.fill", .green)
            CenteredHeading(title: String(localized: "已和「\(name.asName())」配对"), detail: .paragraph(model.isAccepting ? String(localized: "在家现在就能连。") : nil, String(localized: "出门前，先在这台上看一眼。")))
            stoppedNotice(String(localized: "已停止接受连接，那台 Mac 还连不上。"))
            HStack(spacing: 12) {
                Button("完成") { close() }.keyboardShortcut(.cancelAction)
                Button("出门前看一眼…") { close(goingTo: .departure) }.keyboardShortcut(.defaultAction)
            }
            .controlSize(.large)
        case .failed(let reason):
            symbol("xmark.circle.fill", .secondary)
            CenteredHeading(title: String(localized: "没有配对成功"), detail: reason)
            closeOrPairAgain(String(localized: "重新配对"))
        }
    }

    private var cancel: some View { Button("取消") { close() }.keyboardShortcut(.cancelAction).controlSize(.large) }

    private func closeOrPairAgain(_ again: String) -> some View {
        HStack(spacing: 12) {
            Button("关闭") { close() }.keyboardShortcut(.cancelAction)
            Button(again) { model.perform(.openPairing) }.keyboardShortcut(.defaultAction)
        }
        .controlSize(.large)
    }

    private func close(goingTo page: HostPage = .home) {
        model.perform(.closePairing)
        state.page = page
    }

    private func symbol(_ name: String, _ tint: Color) -> some View {
        Image(systemName: name).font(.system(size: 44)).foregroundStyle(tint).accessibilityHidden(true)
    }

    private func digits(_ code: String) -> some View {
        Text(code.prefix(3) + " " + code.dropFirst(3))
            .font(.system(size: 48, weight: .semibold))
            .monospacedDigit()
            .accessibilityLabel(code.map(String.init).joined(separator: " "))
    }

    /// 附近的列表是监听的时候广播出去的，停着的话那台 Mac 上根本看不到它。
    @ViewBuilder private func stoppedNotice(_ notice: String) -> some View {
        if !model.isAccepting {
            VStack(spacing: 8) {
                Text(notice).foregroundStyle(.secondary).multilineTextAlignment(.center)
                Button("恢复接受连接") { model.perform(.resumeAccepting) }
            }
        }
    }

    @ViewBuilder private var addresses: some View {
        if model.addresses.isEmpty {
            Text("这台 Mac 没有连上网络。连上 Wi-Fi，或者插上网线。").foregroundStyle(.secondary).multilineTextAlignment(.center)
        } else {
            Text("在那边点「用地址配对…」（那边已经有一台时，点右上角的「+」），填：").foregroundStyle(.secondary).multilineTextAlignment(.center)
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                ForEach(model.addresses.map(HostAddress.init(text:))) { address in
                    GridRow {
                        Text(address.kind).foregroundStyle(.secondary)
                        AddressValue(address: address) { model.perform(.copy(address.text)) }
                    }
                }
            }
        }
    }
}

/// 本机的一个地址，以及什么时候该填它。
struct HostAddress: Identifiable {
    let text: String
    var id: String { text }
    var kind: String { isPrivateNetwork ? String(localized: "私有网络") : String(localized: "同一个网络") }

    /// 模型没有写明种类，这里只认得出 Tailscale 用的两段地址，其他私有网络会被当成局域网。
    var isPrivateNetwork: Bool {
        let parts = text.split(separator: ".")
        if parts.count == 4, parts[0] == "100", let second = Int(parts[1]) { return (64...127).contains(second) }
        return text.lowercased().hasPrefix("fd7a:115c:a1e0:")
    }
}

/// 地址和拷贝按钮，是并排的两格：几个地址一起列出来时，按钮才能对齐成一列。
struct AddressValue: View {
    let address: HostAddress
    let copy: () -> Void
    @State private var isCopied = false

    var body: some View {
        Text(address.text).monospacedDigit().lineLimit(1).truncationMode(.middle).textSelection(.enabled).help(address.text)
        Button(isCopied ? "已拷贝" : "拷贝 \(address.text)", systemImage: isCopied ? "checkmark" : "doc.on.doc") {
            copy()
            isCopied = true
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .frame(width: 18, height: 18)
        .help(isCopied ? "已拷贝" : "拷贝")
        .task(id: isCopied) {
            guard isCopied, (try? await Task.sleep(for: .seconds(2))) != nil else { return }
            isCopied = false
        }
    }
}

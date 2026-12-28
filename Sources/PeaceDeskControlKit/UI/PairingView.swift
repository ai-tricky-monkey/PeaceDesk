import PeaceDeskCore
import PeaceDeskLink
import SwiftUI

/// 配对，在窗口里原地一步步走：连上它，看两台上的数字一样不一样，等那台 Mac 也确认。只有用地址配对时才先填地址。
struct PairingView: View {
    @Bindable var state: DevicesWindowState
    @FocusState private var isTyping: Bool
    private var model: ControllerModel { state.model }
    /// 要配的那台。用地址配时还不知道它叫什么，就写填的地址：填错一个字，也是一直等。
    private var target: String { state.chosen?.name ?? state.typedAddress }

    var body: some View {
        switch model.pairing {
        case .notStarted: askAddress
        case .confirmingOwner: step(of: target) { busy(String(localized: "正在连接…")) } buttons: { cancel }
        case .connecting: waiting
        case .gaveUpWaiting: gaveUp
        case .comparing(let code, let hostName): comparison(code, hostName)
        case .waitingForOther(let hostName): step(of: hostName) { busy(String(localized: "在那台 Mac 上也点「一致」")) } buttons: { cancel }
        case .paired(let id, let hostName): paired(id, hostName)
        case .failed(let reason): failed(reason)
        }
    }

    /// 图和名字在哪一步都待在原处，变的只有下面。
    private func step(of name: String?, macModel: String? = nil, @ViewBuilder content: () -> some View, @ViewBuilder buttons: () -> some View) -> some View {
        VStack(spacing: 0) {
            MacPicture(macModel: macModel, name: name ?? "", size: 128)
            VStack(spacing: 8) {
                if let name { Text(verbatim: name.asLabel).font(.title.weight(.semibold)).lineLimit(1).truncationMode(.middle).help(name.asLabel) }
                content()
            }
            .multilineTextAlignment(.center).padding(.top, 4)
            Spacer(minLength: 20)
            HStack(spacing: 8) { buttons() }.controlSize(.large)
        }
        .padding(EdgeInsets(top: 8, leading: 32, bottom: 32, trailing: 32)).frame(maxWidth: .infinity)
    }

    private var askAddress: some View {
        let typed = state.typedAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        return step(of: nil) {
            Text("用地址配对").font(.title2.weight(.semibold))
            Text("先在那台 Mac 上开始配对，点「列表里没有？」，再把它显示的地址填在这里。").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextField("地址", text: $state.typedAddress, prompt: Text("例如 100.64.0.12")).textFieldStyle(.roundedBorder).labelsHidden().autocorrectionDisabled().frame(width: 260).padding(.top, 4)
                .focused($isTyping).onAppear { isTyping = true }
        } buttons: {
            cancel
            Button("配对") { model.perform(.startPairing(address: typed)) }.keyboardShortcut(.defaultAction).disabled(HostAddress(typed) == nil)
        }
    }

    /// 那台一打开就出现在附近，配对却要有人在它上面点了才开始。已经开始了的话马上就连上，不用说。
    private var waiting: some View {
        AfterAMoment(delay: .seconds(2)) { isTakingLong in
            step(of: target) {
                if isTakingLong {
                    Text(verbatim: state.chosen.map { String(localized: "在「\($0.name.asLabel.shortened(to: 40))」的 PeaceDeskHost 里开始配对") } ?? String(localized: "在那台 Mac 的 PeaceDeskHost 里开始配对")).fixedSize(horizontal: false, vertical: true)
                    busy(String(localized: "那边开始以后，这里会自己接上。")).font(.subheadline)
                    pairByAddress
                } else {
                    busy(String(localized: "正在连接…"))
                }
            } buttons: { cancel }
        }
    }

    private var gaveUp: some View {
        step(of: target) {
            Text("还没等到那台 Mac").font(.title2.weight(.semibold))
            Text("那边已经开始配对的话，\n看看两台 Mac 是不是连着同一个网络。").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            pairByAddress
        } buttons: {
            cancel
            Button("再等一会儿") { state.keepWaiting() }.keyboardShortcut(.defaultAction)
        }
    }

    /// 在附近看得到，不等于它报的地址连得通。
    private var pairByAddress: some View {
        Button("用地址配对…") { state.pairByAddress(state.chosen == nil ? state.typedAddress : "") }.buttonStyle(.accessoryBar).font(.subheadline)
    }

    private func comparison(_ code: String, _ hostName: String) -> some View {
        // 填完地址按了回车，数字可能马上就出来。手快多按一下，等于没看就点了「一致」。
        AfterAMoment(delay: .seconds(1)) { isReady in
            step(of: hostName) {
                HStack(spacing: 16) {
                    Text(verbatim: String(code.prefix(3)))
                    Text(verbatim: String(code.dropFirst(3).prefix(3)))
                }
                .font(.system(size: 48, weight: .semibold)).monospacedDigit().padding(.top, 8)
                .accessibilityElement(children: .ignore).accessibilityLabel(code.map(String.init).joined(separator: " "))
                Text("两台上的数字一样吗？")
            } buttons: {
                Button("不一致") { model.perform(.answerPairing(matches: false)) }.keyboardShortcut(.cancelAction)
                Button("一致") { model.perform(.answerPairing(matches: true)) }.keyboardShortcut(.defaultAction).disabled(!isReady)
            }
        }
        .id(code)
    }

    private func paired(_ id: DeviceID, _ hostName: String) -> some View {
        let host = model.hosts.first { $0.id == id }
        return step(of: hostName, macModel: host?.macModel) {
            Text("配对好了").font(.title2.weight(.semibold))
        } buttons: {
            Button("关闭") { state.closePairing() }.keyboardShortcut(.cancelAction)
            Button("连接") { state.connect(toPaired: id) }.keyboardShortcut(.defaultAction)
        }
    }

    private func failed(_ reason: String) -> some View {
        step(of: target) {
            Text("没有配对成功").font(.title2.weight(.semibold))
            Text(verbatim: reason.asLabel).fixedSize(horizontal: false, vertical: true)
            // 用地址配的，「重试」就会回到填地址那一页。
            if state.chosen != nil { pairByAddress }
        } buttons: {
            cancel
            Button("重试") { state.pairAgain() }.keyboardShortcut(.defaultAction)
        }
    }

    private func busy(_ text: String) -> some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(text).foregroundStyle(.secondary)
        }
    }

    private var cancel: some View { Button("取消") { state.closePairing() }.keyboardShortcut(.cancelAction) }
}

/// 出现一会儿以后，换一种样子。
private struct AfterAMoment<Content: View>: View {
    let delay: Duration
    @ViewBuilder let content: (_ hasPassed: Bool) -> Content
    @State private var hasPassed = false

    var body: some View {
        content(hasPassed).task {
            try? await Task.sleep(for: delay)
            hasPassed = true
        }
    }
}

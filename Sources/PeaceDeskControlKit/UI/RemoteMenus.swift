import PeaceDeskCore
import SwiftUI

/// 「看哪块屏幕」里的一项。
enum ScreenChoice: Hashable {
    /// 那台 Mac 已经有的一块。
    case existing(UInt32)
    /// 另建一块，和这台 Mac 的屏幕一样大。
    case newLikeLocalScreen
    /// 另建一块，大小跟着窗口变。
    case newLikeWindow
}

extension RemoteSessionModel {
    /// 能选来看的几块屏，⌃⌥⌘1 到 9 也照这个次序。另建来看的那一块不列：它就是「看哪块屏幕」的后两项，换回来以后还要过一两秒才撤走。为别的窗口建的照列。
    var screenChoices: [DisplayInfo] {
        // 没接显示器的 Mac，它自己建的那块就是它的屏。
        let hasNoDisplay = request.virtualDisplay == nil && displays.allSatisfy(\.isVirtual)
        return Array(displays.filter { screen in !screen.isVirtual || hasNoDisplay || addedScreens.contains { $0.display == screen.id } }.prefix(16))
    }

    /// 有两块以上时，「看哪块屏幕」单独放在「屏幕」里，不然放在「显示」里。两处都列，人会以为是两回事。
    var hasSeveralScreens: Bool { screenChoices.count > 1 }

    /// 正在看的那块。没说看哪块就是主屏。
    var shownScreen: DisplayInfo? {
        let id = showing ?? request.display
        return displays.first { id == nil ? $0.isMain : $0.id == id }
    }

    /// 「看哪块屏幕」里打勾的那一项。点了就算，不等那台 Mac 换好。
    var chosenScreen: ScreenChoice? {
        if features.contains(.virtualDisplay), request.virtualDisplay != nil { return request.followsWindow ? .newLikeWindow : .newLikeLocalScreen }
        return (displays.first { $0.id == request.display } ?? shownScreen).map { .existing($0.id) }
    }

    /// 换一块来看。已经在看的再选一次，不用让那边重来一遍。
    func chooseScreen(_ choice: ScreenChoice, in window: RemoteWindowState) {
        guard choice != chosenScreen else { return }
        // 两处一起改完再放回去，只发一条。
        var request = request
        (request.display, request.virtualDisplay) = switch choice {
        case .existing(let id): (id, nil)
        case .newLikeLocalScreen: (nil, window.localScreenShape())
        case .newLikeWindow: (nil, window.windowShape())
        }
        self.request = request
    }

    /// 菜单里的一块屏。
    func label(of screen: DisplayInfo) -> String { "\(name(of: screen).asLabel.shortened(to: 40)) · \(screen.width) × \(screen.height)" }
}

private extension KeyboardShortcut {
    /// ⌃⌥⌘ 开头的都归 PeaceDesk。写在菜单里给人看，真正按的时候画面先收下。
    init(peaceDesk key: KeyEquivalent) { self.init(key, modifiers: [.control, .option, .command]) }
}

/// 看那台 Mac 的哪一块屏，或者另建一块来看。只能看一块，所以只有一个打勾。
struct ScreenChoices: View {
    let model: RemoteSessionModel
    let window: RemoteWindowState

    var body: some View {
        Picker("看哪块屏幕", selection: Binding { model.chosenScreen } set: { if let choice = $0 { model.chooseScreen(choice, in: window) } }) {
            ForEach(Array(model.screenChoices.enumerated()), id: \.element.id) { index, screen in
                Text(verbatim: model.label(of: screen)).tag(ScreenChoice?.some(.existing(screen.id)))
                    .keyboardShortcut(index < 9 ? KeyboardShortcut(peaceDesk: KeyEquivalent(Character("\(index + 1)"))) : nil)
            }
            if model.features.contains(.virtualDisplay) {
                Text("另建一块，和我的屏幕一样大").tag(ScreenChoice?.some(.newLikeLocalScreen))
                // 照小窗的大小建，那边的桌面什么都放不下。
                Text("另建一块，大小跟着窗口变").badge("试验").tag(ScreenChoice?.some(.newLikeWindow)).selectionDisabled(model.isMini)
            }
        }
        .pickerStyle(.inline).disabled(model.phase != .connected)
    }
}

/// 「显示」：在新窗口打开、全屏和小窗、省流量、帧率。
struct DisplayMenu: View {
    @Bindable var model: RemoteSessionModel
    let window: RemoteWindowState

    var body: some View {
        // 只有一块，又不能另建，就没什么可选的。
        if !model.hasSeveralScreens, model.features.contains(.virtualDisplay) { ScreenChoices(model: model, window: window) }
        ExtraScreensMenu(model: model, window: window)
        Divider()
        Button(model.isFullScreen ? "退出全屏" : "全屏") { model.perform(.toggleFullScreen) }.keyboardShortcut(KeyboardShortcut(peaceDesk: .return))
        Button(model.isMini ? "退出小窗" : "小窗") { model.perform(.toggleMini) }.keyboardShortcut(KeyboardShortcut(peaceDesk: "m"))
        if let magnifier = window.magnifier {
            Section("按住 ⌃⌥⌘ 滚动，放大了看") {
                Button("放大画面") { magnifier.enlarge() }.badge("试验")
                Button("缩小画面") { magnifier.shrink() }.disabled(!magnifier.isMagnified)
                // 同时开着两台 Mac 时，同一个快捷键系统只写在一个窗口的菜单里。没放大的不占着它。
                Button("画面回到原来大小") { magnifier.showWhole() }.keyboardShortcut(magnifier.isMagnified ? KeyboardShortcut(peaceDesk: "0") : nil).disabled(!magnifier.isMagnified)
            }
        } else {
            Divider()
        }
        Toggle("省流量", isOn: Binding { model.request.quality == .economical } set: { model.request.quality = $0 ? .economical : .automatic })
        // 建出来的那块支不支持 HDR，正是由这个开关决定的。
        if model.shownScreen?.supportsHDR == true || model.shownScreen?.isVirtual == true || model.request.virtualDisplay != nil { Toggle("HDR", isOn: $model.request.wantsHDR) }
        Picker("帧率", selection: frameRate) {
            Text("自动").tag(Int?.none)
            ForEach([30, 60, 120], id: \.self) { Text(verbatim: String(localized: "\($0) 帧")).tag(Int?.some($0)) }
        }
    }

    private var frameRate: Binding<Int?> {
        Binding { model.request.isFrameRateAutomatic == false ? model.request.framesPerSecond : nil } set: { model.request.choose(framesPerSecond: $0) }
    }
}

private extension StreamRequest {
    /// - Parameter chosen: nil 是自动。真正的数由窗口照着两边的屏幕算，先从 60 开始。
    mutating func choose(framesPerSecond chosen: Int?) { (framesPerSecond, isFrameRateAutomatic) = (chosen ?? 60, chosen == nil) }
}

/// 「更多」：剪贴板、声音、输入法、锁屏、电源，最后是断开。不常改的收在一层里。
struct MoreMenu: View {
    @Bindable var model: RemoteSessionModel
    let window: RemoteWindowState

    var body: some View {
        if model.features.contains(.clipboard) {
            // 只开着一个方向时打的是横线，再点一下就两个方向都开。
            Toggle("共用剪贴板", sources: [$model.sendsClipboard, $model.receivesClipboard], isOn: \.self)
        }
        if model.features.contains(.sound) { Toggle("听那台 Mac 的声音", isOn: $model.request.playsSound) }
        Button(model.inputSource.map { "切换那台的输入法（现在是「\(String($0.asLabel.prefix(24)))」）" } ?? "切换那台的输入法") { model.perform(.switchInputSource) }
        Divider()
        Button("锁屏") { model.perform(.lockScreen) }
        UnlockMenuItem(session: model)
        ScreenCoverToggle(model: model)
        if model.abilities.contains(.power) {
            Menu("电源") {
                Button("锁屏并关掉那台的屏幕") { change(.sleepDisplay) }
                Divider()
                Button("睡眠…") { change(.sleep) }
                Button("重启…") { change(.restart) }
                Button("关机…") { change(.shutDown) }
            }
        }
        Divider()
        if model.abilities.contains(.forwardsPorts) { Button("端口映射…") { model.perform(.showPorts) } }
        Menu("不常改的") { rarelyChanged }
        Divider()
        Button("断开") { window.close() }
    }

    @ViewBuilder private var rarelyChanged: some View {
        if model.features.contains(.clipboard) {
            Section("剪贴板") {
                Toggle("从这台 Mac 到那台", isOn: $model.sendsClipboard)
                Toggle("从那台 Mac 到这台", isOn: $model.receivesClipboard)
            }
        }
        if model.features.contains(.sound) { Toggle("那台 Mac 也出声", isOn: Binding { !model.request.mutesHost } set: { model.request.mutesHost = !$0 }) }
        if model.abilities.contains(.lockDelay) {
            Picker("断开后", selection: Binding { model.lockDelay } set: { if let seconds = $0 { model.perform(.setLockDelay(seconds: seconds)) } }) {
                Text("马上锁屏").tag(Int?.some(0))
                Text("1 分钟后锁屏").tag(Int?.some(60))
                Text("5 分钟后锁屏").tag(Int?.some(300))
            }
        }
        SavedPasswordMenuItem(session: model, window: window)
        if model.terminal?.isKeyAuthorized == true { Button("收回终端授权…", action: revokeTerminal) }
        Divider()
        Toggle("统计", isOn: $model.showsStatistics)
        Button("刷新画面") { model.perform(.rebuildPicture) }
    }

    private func change(_ power: PowerCommand) {
        if let question = RemoteQuestion(about: power, model: model) { window.ask(question) } else { model.carryOut(power) }
    }

    private func revokeTerminal() {
        // 映射端口用的是同一把钥匙。
        let detail = model.terminal?.isForwardingAuthorized == true ? String(localized: "以后开「\(model.hostName.asLabel)」的终端，要输它的登录密码，映射过来的端口也用不了。") : String(localized: "以后开「\(model.hostName.asLabel)」的终端，要输它的登录密码。")
        window.ask(RemoteQuestion(title: String(localized: "收回终端授权？"), detail: detail, action: String(localized: "收回")) { model.perform(.revokeTerminal) })
    }
}

import PeaceDeskCore
import SwiftUI

/// 第一次使用要按顺序做完的几步，最后一步是配对。
enum SetupStep: CaseIterable {
    case screenRecording, accessibility, localNetwork, folders, startAtLogin, pairing

    /// 现在该做的那一步。都做完了就停在配对。
    @MainActor static func current(in model: HostModel, skipping skipped: Set<SetupStep>) -> SetupStep {
        remaining(in: model, skipping: skipped).first ?? .pairing
    }

    @MainActor static func remaining(in model: HostModel, skipping skipped: Set<SetupStep>) -> [SetupStep] { allCases.filter { !skipped.contains($0) && !$0.isDone(in: model) } }

    @MainActor func isDone(in model: HostModel) -> Bool {
        switch self {
        // 系统说给了授权还不算：第一次真的取画面时，它还要再问一次。
        case .screenRecording: !model.problems.contains(.screenRecordingDenied) && model.pictureTrial == .succeeded
        case .accessibility: !model.problems.contains(.accessibilityDenied)
        // 没有明确试成之前不算：漏了它，在家里连过来什么都看不到，很难想到是这里。
        case .localNetwork: model.isLocalNetworkAllowed == true
        case .folders: model.folderAccess == .asked
        case .startAtLogin: model.installation == .ready || !model.startsAtLogin
        case .pairing: !model.isFirstSetup
        }
    }

    /// 要说的一句话和一个按钮。
    ///
    /// - Parameter isTried: 按钮已经点过，但还没做成。
    @MainActor func card(in model: HostModel, isTried: Bool = false) -> SetupCard {
        let version = model.systemVersion
        switch self {
        case .screenRecording:
            let name = HostPermission.screenRecording.settingName(on: version)
            if model.problems.contains(.screenRecordingDenied) {
                return SetupCard(symbol: "rectangle.inset.filled.badge.record", title: String(localized: "打开「\(name)」"), detail: String(localized: "从外面看这台 Mac 的画面、听声音，都要靠它。"), button: HostButton(String(localized: "去打开"), .requestPermission(.screenRecording)),
                                 hint: String(localized: "在系统设置的「\(name)」里打开 PeaceDeskHost。系统说要退出才能生效，就点「退出并重新打开」。"))
            }
            return model.pictureTrial == .failed
                ? SetupCard(symbol: "rectangle.inset.filled.badge.record", title: String(localized: "还没有取到画面"), detail: String(localized: "系统要是有弹窗，先点「允许」，再试一次。"), button: HostButton(String(localized: "再试一次"), .takePicture),
                            hint: String(localized: "弹窗可能被别的窗口挡住了。没有弹窗，就在系统设置的「\(name)」里关掉 PeaceDeskHost 再打开。"))
                : SetupCard(symbol: "rectangle.inset.filled.badge.record", title: String(localized: "系统再问一次时，点「允许」"), detail: String(localized: "正在取第一帧画面…"), isBusy: true)
        case .accessibility:
            let name = HostPermission.accessibility.settingName(on: version)
            // 权限这么大，不放心的人会停在这里：说清楚给谁用，也让他先不给。
            var card = SetupCard(symbol: "keyboard", title: String(localized: "让你能从外面用键盘和鼠标"), detail: String(localized: "系统把这项授权叫「\(name)」，权限很大。只有和这台配对过的 Mac 用得上，随时能在系统设置里关掉。"),
                                 button: HostButton(String(localized: "去打开"), .requestPermission(.accessibility)), hint: String(localized: "在系统设置的「\(name)」里打开 PeaceDeskHost。已经开着却没有反应，就关掉再打开一次。"),
                                 canSkip: true, skipTitle: String(localized: "先不开，只看画面"), skipNote: String(localized: "没开之前动不了键盘和鼠标。断开后会锁屏，锁了从外面也解不开。"))
            guard version.asksWhichAppsToControl else { return card }
            let confirming = String(localized: "逐项点「好」，再点「允许系统与 App 保护覆盖」，输管理员密码，点「修改设置」。")
            if model.controlsOnlyChosenApps {
                (card.title, card.detail, card.hint) = (String(localized: "现在只能控制你选的那几个 App"), String(localized: "移除了再加一次，才能控制整台 Mac。"), nil)
                card.steps = [String(localized: "选中列表里的 PeaceDeskHost，点下面的「−」。"), String(localized: "点「＋」，再选一次 PeaceDeskHost。"), String(localized: "这回点\(AccessibilityPermission.everyAppButton)，别点右边的「选取 App」。"), confirming]
                // 已经开了一半，说「先不开」就不对了。
                (card.skipTitle, card.skipNote) = (String(localized: "先不改"), String(localized: "没改之前只能控制那几个 App。断开后会锁屏，锁了从外面也解不开。"))
            } else {
                // 没走完确认，PeaceDeskHost 会从那个列表里消失，看起来像从没授权过。
                card.steps = [String(localized: "点列表下面的「＋」，在「最近请求」里选 PeaceDeskHost。"), String(localized: "问「可控制的 App」时，点\(AccessibilityPermission.everyAppButton)。别点右边的「选取 App」，那样只能控制选中的几个。"), String(localized: "系统列出五项，\(confirming)")]
                card.hint = String(localized: "第 1 步里没有 PeaceDeskHost，就点那里的「选取 App…」，到「应用程序」文件夹里找。左下角那个按钮，写的也可能是「绕过系统保护」。中途停下来过，它会从列表里消失，从第 1 步再来一遍。")
            }
            return card
        case .localNetwork:
            let symbol = "wifi", name = HostPermission.localNetwork.settingName(on: version)
            if model.addresses.isEmpty { return SetupCard(symbol: symbol, title: String(localized: "先连上网络"), detail: String(localized: "连上 Wi-Fi，或者插上网线，再接着做。"), canSkip: true) }
            return model.isLocalNetworkAllowed == false
                ? SetupCard(symbol: symbol, title: String(localized: "打开「\(name)」"), detail: String(localized: "没有它，在同一个网络里连过来，看不到画面。"), button: HostButton(String(localized: "去打开"), .requestPermission(.localNetwork)),
                            hint: String(localized: "在系统设置的「\(name)」里打开 PeaceDeskHost。"), canSkip: true)
                : SetupCard(symbol: symbol, title: String(localized: "系统问「本地网络」时，点「允许」"), detail: String(localized: "没有它，在同一个网络里连过来，看不到画面。"), button: HostButton(String(localized: "现在就试"), .askForLocalNetwork),
                            hint: String(localized: "没有弹窗，就在系统设置的「\(name)」里打开 PeaceDeskHost。"), canSkip: isTried)
        case .folders:
            return model.folderAccess == .asking
                ? SetupCard(symbol: "folder", title: String(localized: "系统会各问一次，都点「允许」"), detail: String(localized: "正在打开桌面、文稿、下载…"), isBusy: true)
                : SetupCard(symbol: "folder", title: String(localized: "允许打开桌面、文稿和下载"), detail: String(localized: "从外面取这三处的文件要用到。用不着就跳过。"), button: HostButton(String(localized: "一次问完"), .askForFolders), canSkip: true)
        case .startAtLogin:
            return SetupCard(symbol: "power", title: String(localized: "登录时自动打开"), detail: String(localized: "这台 Mac 重启以后，登录进来就能连。"), button: HostButton(String(localized: "打开（开关）", defaultValue: "打开"), .setStartsAtLogin(true)),
                             hint: String(localized: "在系统设置的「登录项与扩展」里，看看 PeaceDeskHost 有没有被关掉。"), canSkip: isTried)
        case .pairing:
            return SetupCard(symbol: "link", title: String(localized: "到另一台 Mac 上打开 PeaceDesk"), detail: String(localized: "就是你拿来控制这台的那一台。还没装？在那台上打开："), button: HostButton(String(localized: "那边打开了，开始配对"), .openPairing))
        }
    }
}

struct SetupCard: Equatable {
    var symbol: String
    var title: String
    var detail: String
    /// 到系统设置里要一步步做的。一两下就能做完的没有。
    var steps: [String] = []
    var button: HostButton?
    /// 收在「没看到？」里，点过按钮才有。
    var hint: String?
    var canSkip = false
    var skipTitle = String(localized: "跳过")
    /// 跳过以后会少什么。
    var skipNote: String?
    var isBusy = false
}

/// 一次一步，做完自己换到下一步。
struct SetupPage: View {
    let model: HostModel
    let state: HostWindowState
    /// 点过按钮，但还没做成的那一步。
    @State private var tried: SetupStep?
    @State private var showsHint = false

    var body: some View {
        let step = SetupStep.current(in: model, skipping: state.skipped), card = step.card(in: model, isTried: tried == step)
        // 做完一步自己换到下一步，图标和标题不能跟着内容多少上下跳。
        CenteredPage(alignment: .top) {
            Image(systemName: card.symbol).font(.system(size: 44)).foregroundStyle(.tint).frame(height: 56).accessibilityHidden(true)
            CenteredHeading(title: card.title, detail: card.detail)
            if step == .pairing {
                AddressForOtherMac(.guide) { model.perform(.copy(WebPage.guide.url.absoluteString)) } sendByAirDrop: { model.perform(.sendAddressByAirDrop(.guide)) }
            }
            if !card.steps.isEmpty { NumberedSteps(steps: card.steps) }
            if card.isBusy { ProgressView().controlSize(.small).frame(height: 28) }
            if let button = card.button {
                Button(button.title) { press(button, at: step) }.keyboardShortcut(.defaultAction).controlSize(.large)
            }
            if card.canSkip {
                VStack(spacing: 4) {
                    Button(card.skipTitle) { state.skipped.insert(step) }.buttonStyle(.link)
                    if let note = card.skipNote { Text(note).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true) }
                }
            }
            if tried == step, let hint = card.hint {
                VStack(spacing: 6) {
                    Button("没看到？") { showsHint.toggle() }.buttonStyle(.link)
                    if showsHint { Text(hint).foregroundStyle(.secondary).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true) }
                }
                .font(.callout)
            }
            Text(left == 1 ? "最后一步" : "还差 \(left) 步").font(.subheadline).foregroundStyle(.secondary)
        }
        .onChange(of: step) { showsHint = false }
    }

    private var left: Int { SetupStep.remaining(in: model, skipping: state.skipped).count }

    private func press(_ button: HostButton, at step: SetupStep) {
        tried = step
        guard step == .pairing else { return model.perform(button.action) }
        model.startPairing()
        state.page = .pairing
    }
}

import PeaceDeskCore
import SwiftUI

/// 替人解锁那台 Mac 时，画面顶上说的那一条。没存过密码又没什么要问的时候是 nil。
@MainActor struct UnlockTip {
    enum Kind: Hashable {
        /// 锁着，按一下指纹就能解开。
        case ready
        case unlocking
        case failed(UnlockModel.Failure)
        case question(UnlockModel.Question)
    }

    let kind: Kind
    var symbol = "lock.trianglebadge.exclamationmark"
    let title: String
    var detail: String?
    var buttons: [RemoteStatus.Button] = []
    /// 正在做的关不掉。问题答了就走，不用另外关。
    var canBeClosed: Bool {
        switch kind {
        case .ready, .failed: true
        case .unlocking, .question: false
        }
    }

    init?(about session: RemoteSessionModel) {
        let model = session.unlock
        guard session.hostCanTypePassword else { return nil }
        func button(_ title: String, _ action: UnlockAction) -> RemoteStatus.Button { RemoteStatus.Button(title: title) { model.perform(action) } }
        let byHand = String(localized: "在画面里手动输一次。")
        switch (session.screen, model.stage) {
        // 解开了桌面就露出来。说好了遮着的，没遮住、为什么，都要在他点之前说：有人刚在那边收回去的，那台也锁着。
        case (.locked, .idle) where model.hasPassword && !model.wasRejected && session.screenCover.failure != nil:
            (kind, symbol, title, buttons) = (.ready, "lock", String(localized: "已锁屏，那台 Mac 的屏幕没遮住"), [button(String(localized: "照样解锁"), .unlock)])
            detail = RemoteTip(aboutCoverOf: session)?.detail
        case (.locked, .idle) where model.hasPassword && !model.wasRejected:
            (kind, symbol, title, buttons) = (.ready, "lock", String(localized: "已锁屏"), [button(String(localized: "按指纹解锁"), .unlock)])
        case (.locked, .unlocking):
            (kind, symbol, title) = (.unlocking, "lock.open.rotation", String(localized: "正在解锁…"))
        case (.locked, .failed(let failure)):
            kind = .failed(failure)
            switch failure {
            case .rejected: (title, detail) = (String(localized: "密码可能改过了"), byHand)
            case .neverWorked: (title, detail) = (String(localized: "存着的密码可能打错了"), byHand)
            case .notReady: (title, buttons) = (String(localized: "密码框没出来，一个字都没打"), [button(String(localized: "再试一次"), .unlock)])
            case .interrupted: (title, detail) = (String(localized: "密码打到一半停下了"), String(localized: "没有按回车。把密码框清空，再手动输一次。"))
            case .noAnswer: (title, buttons) = (String(localized: "那台 Mac 没说解开没有"), [button(String(localized: "再试一次"), .unlock)])
            case .unreadable: (title, detail) = (String(localized: "存着的密码打不开"), String.paragraph(byHand, String(localized: "一直这样的话，在「更多 → 不常改的」里忘掉它，再记一次。")))
            }
        case (.unlocked, _):
            guard let question = model.question else { return nil }
            (kind, symbol) = (.question(question), "key")
            switch question {
            case .remember:
                (title, detail) = (String(localized: "要记住那台 Mac 的密码吗？"), String(localized: "下次锁着的时候，按一下指纹就能解开。"))
                buttons = [button(String(localized: "不要"), .declineQuestion), button(String(localized: "记住…"), .startRemembering)]
            case .update: (title, buttons) = (String(localized: "要更新存着的密码吗？"), [button(String(localized: "不用"), .declineQuestion), button(String(localized: "更新…"), .startRemembering)])
            }
        default: return nil
        }
    }
}

extension RemoteTip {
    @MainActor init(_ tip: UnlockTip) {
        self.init(id: .unlock(tip.kind), symbol: tip.symbol, title: tip.title, detail: tip.detail, stay: tip.canBeClosed ? .untilClosed : .untilSolved, buttons: tip.buttons)
    }
}

/// 「更多」里的「按指纹解锁」。存着的密码不对了，换成「更新密码…」。用不上的时候没有这一项。
struct UnlockMenuItem: View {
    let session: RemoteSessionModel

    var body: some View {
        let model = session.unlock
        if session.abilities.contains(.unlock), model.hasPassword {
            if model.wasRejected {
                Button("更新密码…") { model.perform(.startRemembering) }
            } else if session.screen == .locked, session.hostCanTypePassword {
                Button("按指纹解锁") { model.perform(.unlock) }
            }
        }
    }
}

/// 「更多 → 不常改的」里，记住或者忘掉那台 Mac 的密码。它不会替人解锁时没有这一项。
struct SavedPasswordMenuItem: View {
    let session: RemoteSessionModel
    let window: RemoteWindowState

    var body: some View {
        let model = session.unlock
        if session.abilities.contains(.unlock) {
            if model.hasPassword {
                Button("忘掉那台 Mac 的密码…") {
                    window.ask(RemoteQuestion(title: String(localized: "忘掉「\(session.hostName.asLabel)」的密码？"), detail: String(localized: "以后锁屏时要自己输。"), action: String(localized: "忘掉")) { model.perform(.forget) })
                }
            } else {
                // 账号是那台 Mac 连上以后说的。
                Button("记住那台 Mac 的密码…") { model.perform(.startRemembering) }.disabled(model.userName == nil)
            }
        }
    }
}

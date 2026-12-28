import PeaceDeskCore
import PeaceDeskLink

/// 「我的 Mac」里一台 Mac 的现状：圆点、一句话、主按钮按下去做什么。三样一起变。
struct HostStanding: Equatable {
    /// 绿是现在就能连，橙是有事要处理，灰是不知道。
    enum Dot { case good, attention, unknown }
    enum Step { case connect, returnToWindow, pairAgain }

    let dot: Dot
    let text: String
    let step: Step

    /// - Parameter reach: 不在附近时，从私有网络试过的结果。
    @MainActor init(_ host: SavedHost, session: RemoteSessionModel?, isNearby: Bool, reach: HostReach?) {
        switch session?.phase {
        case .connected: (dot, text, step) = (.good, String(localized: "正在使用"), .returnToWindow)
        case .connecting: (dot, text, step) = (.unknown, String(localized: "正在连接"), .returnToWindow)
        case .reconnecting: (dot, text, step) = (.unknown, String(localized: "断线了，正在重连"), .returnToWindow)
        // 那台 Mac 已经不认这边了，再连多少次都一样。
        case .ended(.refused), .ended(.byHost(.unpaired)),
             _ where host.needsPairing == true: (dot, text, step) = (.attention, String(localized: "要重新配对"), .pairAgain)
        // 窗口可能还开着说明原因，这里应该能重新连。
        case .ended, nil:
            step = .connect
            (dot, text) = switch reach {
            case _ where isNearby: (.good, String(localized: "可以连接"))
            case .reachable: (.good, String(localized: "可以连接，走私有网络"))
            case .hostNotRunning: (.attention, String(localized: "它开着，但 PeaceDeskHost 没接受连接"))
            case .silent: (.unknown, host.lastConnectedAt.map { String(localized: "现在连不上 · 上次连接 \(Wording.moment($0))") } ?? String(localized: "现在连不上"))
            case .trying, nil: (.unknown, host.lastConnectedAt.map { String(localized: "上次连接 \(Wording.moment($0))") } ?? String(localized: "还没连过"))
            }
        }
    }
}

/// 一次连接是怎么结束的，写在日志那一行的最后。
///
/// 只有这几句固定的话。被哪台顶掉、从哪个地址来的都不写：这份日志会给别人看。
enum LinkEnding: String, CaseIterable {
    case disconnected = "这边断开的"
    case unreachable = "断了没连回来"
    case asleep = "让它睡眠了"
    case shutDown = "让它关机了"
    case takenOver = "换成另一台控制"
    case unpaired = "它取消了配对"
    case stoppedAtHost = "那边断开的"
    case hostQuit = "PeaceDeskHost 退出了"
    case versionMismatch = "两边的版本对不上"
    case refused = "它不认识这台 Mac"
    case notAuthenticated = "没有确认是本人"
    case localNetworkDenied = "这台没给「本地网络」授权"
    case hostLocalNetworkDenied = "那台没给「本地网络」授权"
    case realtimeBlocked = "画面过不来"

    init(_ end: ConnectionEnd) {
        self = switch end {
        case .disconnected: .disconnected
        case .unreachable: .unreachable
        case .asleep: .asleep
        case .shutDown: .shutDown
        case .byHost(.takenOver): .takenOver
        case .byHost(.unpaired): .unpaired
        case .byHost(.stoppedAtHost): .stoppedAtHost
        case .byHost(.hostQuit): .hostQuit
        case .byHost(.versionMismatch): .versionMismatch
        case .refused: .refused
        case .notAuthenticated: .notAuthenticated
        case .localNetworkDenied: .localNetworkDenied
        case .hostLocalNetworkDenied: .hostLocalNetworkDenied
        case .realtimeBlocked: .realtimeBlocked
        }
    }
}

/// 窗口里的几页。平时只有第一页，另外几页看完就回来。
public enum HostPage: Sendable {
    case home, pairing, connectionHistory
    /// 出门前看一眼。
    case departure

    var title: String {
        switch self {
        case .home: "PeaceDeskHost"
        case .pairing: "配对新的 Mac"
        case .connectionHistory: "连接记录"
        case .departure: "出门前看一眼"
        }
    }
}

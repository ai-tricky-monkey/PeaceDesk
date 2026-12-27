import PeaceDeskCore
import Foundation
import Observation

/// 一台 Mac 的「端口映射」面板看到的一切。只有状态，动作由 `perform` 接到应用里。
@MainActor @Observable final class PortsModel {
    var hostName: String
    var mappings: [PortMapping] = []
    /// 那台 Mac 说的终端授权。没连上过就是 nil。
    var access: TerminalAccess?
    /// 远程窗口正连着它，能当场授权。
    var isHostConnected = false
    /// 带着这些映射的 ssh。没有打开着的映射，或者还差一步时，没有这条 ssh。
    var link: TerminalConnection.Status?
    /// 实际用上的本机端口。
    var localPorts: [PortMapping.ID: UInt16] = [:]
    /// 每个端口的那一头怎么样。还不知道的不在里面。
    var answers: [PortMapping.ID: PortAnswer] = [:]
    @ObservationIgnored var perform: (PortsAction) -> Void

    init(hostName: String, perform: @escaping (PortsAction) -> Void = { _ in }) {
        self.hostName = hostName
        self.perform = perform
    }
}

enum PortsAction: Equatable {
    /// 改过以后的全部映射。
    case save([PortMapping])
    /// 用浏览器打开。
    case open(URL)
    /// 连接那台 Mac 的画面。授权要它来做。
    case connect
    case authorize
    /// 不等了，现在就连。
    case retry
}

/// 还不能映射，差的是哪一步。
enum PortsObstacle: Equatable {
    /// 没授权过，也没连着，没法授权。
    case notConnected
    /// 刚连上，它还没说能不能。
    case noAnswerYet
    case remoteLoginOff
    /// - Parameter opensTerminal: 以前授权过，但那时只能开终端。
    case notAuthorized(opensTerminal: Bool)
}

extension PortsModel {
    /// 那把钥匙能用来映射端口。
    var isAuthorized: Bool { access?.isKeyAuthorized == true && access?.isForwardingAuthorized == true }

    var obstacle: PortsObstacle? {
        guard isHostConnected else { return isAuthorized ? nil : .notConnected }
        guard let access else { return .noAnswerYet }
        // 没连着时存下的可能过时了，直接去连，ssh 会说真话。
        if !access.isRemoteLoginOn { return .remoteLoginOff }
        return isAuthorized ? nil : .notAuthorized(opensTerminal: access.isKeyAuthorized)
    }
}

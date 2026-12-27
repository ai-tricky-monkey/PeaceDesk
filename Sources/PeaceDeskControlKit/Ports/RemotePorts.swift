import AppKit
import PeaceDeskCore
import PeaceDeskLink
import Foundation

/// 各台 Mac 的「端口映射」：面板和带着映射的 ssh。
///
/// 打开面板才开始连，应用一启动不自动连：登录要用钥匙，会弹指纹框，人得知道是为什么。连上以后关掉面板也不断，直到退出应用、删掉那台 Mac，或者全部关掉。
@MainActor final class RemotePorts {
    private struct Host {
        let forwarding: PortForwarding
        let window: PortsWindowController
        /// 设置和连接状态变了就跟着变。
        var follower: ModelFollower?
    }

    private let controller: ControllerModel
    private let terminals: RemoteTerminals
    private let open: (URL) -> Void
    private let show: (NSWindowController) -> Void
    private let save: (DeviceID, [PortMapping]) -> Void
    private let makeShell: (DeviceID, [PortForward]) throws -> RemoteShell
    private var hosts: [DeviceID: Host] = [:]

    /// - Parameters:
    ///   - show: 把窗口带到前面。
    ///   - save: 记下这台 Mac 的全部映射。记好以后 `controller.hosts` 会跟着变。
    init(controller: ControllerModel, terminals: RemoteTerminals, open: @escaping (URL) -> Void, show: @escaping (NSWindowController) -> Void,
         save: @escaping (DeviceID, [PortMapping]) -> Void, makeShell: @escaping (DeviceID, [PortForward]) throws -> RemoteShell) {
        self.controller = controller
        self.terminals = terminals
        self.open = open
        self.show = show
        self.save = save
        self.makeShell = makeShell
    }

    func openPanel(for id: DeviceID) {
        guard let saved = controller.hosts.first(where: { $0.id == id }) else { return }
        if hosts[id] == nil {
            let model = PortsModel(hostName: saved.name) { [weak self] in self?.perform($0, for: id) }
            let forwarding = PortForwarding(model: model, sshPath: terminals.sshPath, agent: terminals.agent, makeShell: { [makeShell] in try makeShell(id, $0) })
            let window = PortsWindowController(model: model)
            window.onVisibilityChange = { [weak forwarding] in forwarding?.isWatched = $0 }
            hosts[id] = Host(forwarding: forwarding, window: window)
            // 它一建好就会读 `hosts`，不能直接写在赋值的右边：那时 `hosts` 正在被改，会崩。
            let follower = ModelFollower { [weak self] in self?.hostChanged(id) }
            hosts[id]?.follower = follower
        }
        if let window = hosts[id]?.window { show(window) }
    }

    /// 退出应用前调。
    func stop() {
        for host in hosts.values { host.forwarding.stop() }
        hosts = [:]
    }

    private func perform(_ action: PortsAction, for id: DeviceID) {
        switch action {
        case .save(let mappings): save(id, mappings)
        case .open(let url): open(url)
        case .connect: controller.perform(.connect(id))
        case .authorize: controller.sessions[id]?.perform(.authorizeTerminal)
        case .retry: hosts[id]?.forwarding.retry()
        }
    }

    private func hostChanged(_ id: DeviceID) {
        guard let host = hosts[id] else { return }
        guard let saved = controller.hosts.first(where: { $0.id == id }) else {
            host.forwarding.stop()
            host.window.close()
            hosts[id] = nil
            return
        }
        let session = controller.sessions[id], model = host.window.model
        (model.hostName, model.mappings) = (saved.name, saved.portMappings ?? [])
        (model.access, model.isHostConnected) = (session?.terminal ?? saved.terminal, session?.phase == .connected)
        let wanted = model.isAuthorized ? model.mappings.filter(\.isOn) : []
        // 已经在跑的，那台 Mac 说「远程登录」关了也不停，ssh 自己会说。
        if wanted.isEmpty || model.obstacle == nil || host.forwarding.isRunning { host.forwarding.run(wanted) }
    }
}

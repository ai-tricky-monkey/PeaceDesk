import PeaceDeskCore
import PeaceDeskLink
import Foundation

/// 登录远程终端的钥匙，和只替自己启动的 `ssh` 签名的代理。整个应用一份，第一次用到才准备。
@MainActor final class RemoteTerminals {
    private let folder: URL
    let sshPath: String
    private let makeKey: (URL) throws -> TerminalKey
    private var prepared: (key: TerminalKey, agent: SSHAgent)?

    /// - Parameter folder: 应用自己的数据目录。
    init(folder: URL, sshPath: String = "/usr/bin/ssh", makeKey: @escaping (URL) throws -> TerminalKey = TerminalKey.loadOrCreate) {
        self.folder = folder
        self.sshPath = sshPath
        self.makeKey = makeKey
    }

    /// 交给被控端，让它允许免密码登录。
    func publicKeyLine() throws -> String { try prepare().key.publicKeyLine }

    /// 新开一个终端窗口，还没有显示出来。`makeShell` 每次连接前都会调用，要给出当时最新的地址和授权状态。
    func makeWindow(to host: DeviceID, named name: String, allowsClipboardWrite: @escaping () -> Bool, makeShell: @escaping (_ session: String) throws -> RemoteShell) throws -> TerminalWindowController {
        TerminalWindowController(host: host, hostName: name, agent: try prepare().agent, sshPath: sshPath, allowsClipboardWrite: allowsClipboardWrite, makeShell: makeShell)
    }

    /// 用已经授权过的钥匙登录那台 Mac，把 PeaceDeskHost 打开。
    func startHostApp(through shell: RemoteShell) async throws { try await HostAppStarter.start(through: shell, agent: prepare().agent, sshPath: sshPath) }

    /// 映射端口的 ssh 也用同一把钥匙。
    func agent() throws -> SSHAgent { try prepare().agent }

    func stop() { prepared?.agent.stop() }

    private func prepare() throws -> (key: TerminalKey, agent: SSHAgent) {
        if let prepared { return prepared }
        let key = try makeKey(folder.appending(path: "terminal-key")), agent = try SSHAgent(key: key, in: folder.appending(path: "ssh"))
        prepared = (key, agent)
        return (key, agent)
    }
}

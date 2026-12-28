import PeaceDeskCore
import PeaceDeskLink
import Foundation

/// 人在外面、主控端丢了的时候，从 SSH 里取消它的配对。
public enum HostCommandLine {
    static let removeDevice = "--remove-device"

    /// 是命令就执行，返回要打印的话和退出码；返回 nil 表示照常启动应用。
    ///
    /// - Parameter restart: 重启正在跑的那一份。它的名单在内存里，重启后才会按新名单拒绝；正在进行的会话也随之断开，并补上锁屏。
    @MainActor static func run(_ arguments: [String], folder: URL, terminal: any TerminalGranting, restart: () async throws -> Void) async -> (output: String, exitCode: Int32)? {
        guard let command = arguments.dropFirst().first, command == removeDevice else { return nil }
        do {
            let peers = try PeerStore(url: HostRuntime.peers(in: folder))
            guard let wanted = arguments.dropFirst(2).first else { return (String(localized: "用法：PeaceDeskHost \(removeDevice) <名字或编号>\n") + list(peers.all), 2) }
            let matches = peers.all.filter { $0.name == wanted || $0.id.description == wanted }
            guard matches.count < 2 else { return (String(localized: "有 \(matches.count) 台 Mac 叫「\(wanted)」，请改用编号：\n") + list(matches), 2) }
            guard let device = matches.first else { return (String(localized: "没有叫「\(wanted)」的 Mac。\n") + list(peers.all), 1) }
            try peers.remove(device.id)
            var problems: [String] = []
            do { try await restart() } catch {
                problems.append(String(localized: "没能重启正在运行的 PeaceDeskHost（\(error.localizedDescription)）：如果它正开着，请重启它，否则要到下次启动才生效。"))
            }
            // 放在重启之后：旧的那一份退出之前还可能给它授权。这条命令就是从它的终端里敲的话，收回登录也会把自己断掉，得最后做。
            do { try await terminal.revoke(device.id) } catch {
                problems.append(String(localized: "没能收回它的终端登录（\(error.localizedDescription)）：请删掉 ~/.ssh/authorized_keys 里带「peacedesk:\(device.id.description)」的那一行。"))
            }
            return problems.isEmpty ? (String(localized: "已取消「\(device.name)」的配对，并断开了连接。"), 0)
                : (String(localized: "已取消「\(device.name)」的配对，但还有事没做完：\n") + problems.map { "  " + $0 }.joined(separator: "\n"), 1)
        } catch {
            return (String(localized: "没能取消配对：\(error.localizedDescription)"), 1)
        }
    }

    private static func list(_ peers: [PairedPeer]) -> String {
        peers.isEmpty ? String(localized: "还没有配对过任何 Mac。") : String(localized: "配对过的 Mac：\n") + peers.map { "  \($0.id)  \($0.name)" }.joined(separator: "\n")
    }
}

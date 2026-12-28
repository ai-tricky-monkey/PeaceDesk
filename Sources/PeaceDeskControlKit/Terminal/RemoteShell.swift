import PeaceDeskCore
import PeaceDeskLink
import Foundation

/// 一个远程终端连到哪里、怎么连。
///
/// 地址、用户名和指纹都来自网络，会成为 ssh 的参数和对方 shell 里的命令。所以只收规定的字符，不做转义。
public struct RemoteShell: Sendable {
    /// 按设备记指纹，不按地址记：换了网络地址会变，指纹不变。
    private let hostAlias: String
    let addresses: [String]
    private let port: UInt16
    private let userName: String
    private let isKeyAuthorized: Bool
    /// 在被控端按它认出是哪台 Mac 开的。
    private let group: String
    private let session: String
    /// 不为空就不开终端，只映射这些端口。
    var forwards: [PortForward] = []
    /// 写进 known_hosts 的内容，只有这一台设备。
    let knownHosts: String

    /// - Parameters:
    ///   - addresses: 最可能通的在前，连不上时依次换。
    ///   - hostPublicKeys: 经已认证的通道传过来的主机公钥，每行「类型 base64」。
    ///   - controller: 这台 Mac 自己的编号。被控端取消配对时按它找出要结束的会话。
    ///   - session: 会话名。同名的会话还在就接上，不在就新建。
    ///   - isKeyAuthorized: 被控端已经收下这台 Mac 的公钥。这时不再接受密码。
    public init(host: DeviceID, addresses: [String], port: UInt16 = 22, userName: String, hostPublicKeys: [String],
                controller: DeviceID, session: String, isKeyAuthorized: Bool) throws {
        guard !addresses.isEmpty, port > 0, addresses.allSatisfy({ Self.matches($0, "[A-Za-z0-9:][A-Za-z0-9._:%-]{0,254}") }) else {
            throw LinkError.malformed(String(localized: "终端的地址「\(String(addresses.joined(separator: String(localized: "、")).prefix(80)))」"))
        }
        guard Self.usableUserName(userName) != nil else { throw LinkError.malformed(String(localized: "终端的用户名「\(String(userName.prefix(80)))」")) }
        guard Self.matches(session, "[A-Za-z0-9_][A-Za-z0-9_-]{0,31}") else { throw LinkError.malformed(String(localized: "终端的会话名「\(String(session.prefix(80)))」")) }
        let hostAlias = "peacedesk-\(host)", hostKeys = hostPublicKeys.count <= 16 ? hostPublicKeys.compactMap(Self.hostKey) : []
        guard !hostKeys.isEmpty else { throw LinkError.malformed(String(localized: "没有可用的 SSH 主机公钥")) }
        self.hostAlias = hostAlias
        self.addresses = addresses
        self.port = port
        self.userName = userName
        self.isKeyAuthorized = isKeyAuthorized
        knownHosts = hostKeys.map { "\(hostAlias) \($0)\n" }.joined()
        group = "peacedesk-\(controller)"
        self.session = session
    }

    /// 被控机报来的用户名，写法合规矩才返回，否则当作不知道。它会拼进命令里让人粘贴，带着分号、空格或换行的话，粘贴的那一刻就执行了。
    static func usableUserName(_ name: String?) -> String? { name.flatMap { matches($0, "[A-Za-z0-9_][A-Za-z0-9._-]{0,63}") ? $0 : nil } }

    private static func matches(_ text: String, _ pattern: String) -> Bool {
        text.range(of: "^\(pattern)$", options: .regularExpression) == text.startIndex..<text.endIndex
    }

    /// 重新拼出「类型 base64」。认不出的类型跳过，旧系统会留下 ssh 已经不支持的 DSA 公钥。
    private static func hostKey(_ line: String) -> String? {
        let supported = ["ssh-ed25519", "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521", "ssh-rsa"]
        guard line.utf8.count <= 4_096 else { return nil }
        let fields = line.split(separator: " ")
        guard fields.count >= 2, supported.contains(String(fields[0])), let blob = Data(base64Encoded: String(fields[1])) else { return nil }
        var reader = SSHReader(blob)
        guard let type = try? reader.string(), type == Data(fields[0].utf8), !reader.isAtEnd else { return nil }
        return "\(fields[0]) \(blob.base64EncodedString())"
    }

    // MARK: 本机的 ssh

    /// ssh 不继承应用的环境，否则会带上这台 Mac 的 `SSH_AUTH_SOCK`。
    static let environment = ["HOME=\(NSHomeDirectory())", "PATH=/usr/bin:/bin:/usr/sbin:/sbin", "TERM=xterm-256color", "LANG=en_US.UTF-8"]

    /// 全部写死：不读这台 Mac 的 `~/.ssh`，不借用其他钥匙，除了 `forwards` 不转发任何东西。
    /// - Parameters:
    ///   - misses: 已经有几次没连上对方。
    ///   - isAutomatic: 断线后自己连回去的，不是人点的。
    ///   - command: 只运行这一条就结束，不开终端。
    func arguments(agent: SSHAgent, files: SSHFiles, misses: Int = 0, isAutomatic: Bool = false, running command: String? = nil) -> [String] {
        // 授权过还接受密码的话，钥匙一失效就会停在密码提示上，看不出是哪里坏了。
        let password = isKeyAuthorized || !forwards.isEmpty ? "no" : "yes"
        let options = [
            "IdentitiesOnly=yes",
            "IdentityAgent=\"\(agent.socketPath)\"",
            "IdentityFile=\"\(agent.publicKeyPath)\"",
            "ForwardAgent=no",
            "ClearAllForwardings=\(forwards.isEmpty ? "yes" : "no")",
            "StrictHostKeyChecking=yes",
            "UserKnownHostsFile=\"\(files.knownHosts.path)\"",
            "GlobalKnownHostsFile=/dev/null",
            "UpdateHostKeys=no",
            "HostKeyAlias=\(hostAlias)",
            "PasswordAuthentication=\(password)",
            "KbdInteractiveAuthentication=\(password)",
            // 断网约 15 秒后发现，再由 `TerminalConnection` 重连。
            "ServerAliveInterval=5",
            "ServerAliveCountMax=3",
            "ConnectTimeout=10",
            // `-F none` 连系统默认的这一条也不读，对方拿不到 LANG，中文会乱码。
            "SendEnv=LANG",
            // 默认行首的 `~.` 会断开连接。
            "EscapeChar=none"
        ] + (forwards.isEmpty ? [] : PortForwarding.options)
        // `-E`：ssh 自己的报错写进单独的文件，断开的原因从那里取，远端的输出冒充不了。
        let opensTerminal = command == nil && forwards.isEmpty
        let running = command ?? (forwards.isEmpty ? Self.remoteCommand(group: group, session: session, isAutomatic: isAutomatic) : PortForwarding.remoteCommand(group: group))
        return ["-F", "none", opensTerminal ? "-tt" : "-T", "-E", files.log.path] + options.flatMap { ["-o", $0] } + forwards.flatMap { ["-L", $0.argument] }
            + ["-p", String(port), "-l", userName, "--", addresses[misses % addresses.count], running]
    }

    // MARK: 对方执行的命令

    /// 有就接上，没有就新建，同时挤掉还没发现已经断线的旧连接。自己连回去的不挤：那边可能已经有人坐下来接着用了。
    ///
    /// 路径要写全：非交互的 shell 里没有 Homebrew 的 PATH。三个位置和被控端的 `RemoteLogin.tmuxPaths` 必须一致，否则取消配对时会漏掉会话。
    /// 整行要经过对方的登录 shell，zsh、bash、fish、tcsh 都有可能，所以里面不能有单引号、反斜杠、感叹号和换行。
    static func remoteCommand(group: String, session: String, isAutomatic: Bool = false, tmuxPaths: [String] = ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/opt/local/bin/tmux"],
                              screenPath: String = "/usr/bin/screen") -> String {
        // 系统的 screen 按前缀认名字，没有结尾的点，「…-1」会和「…-10」混淆。
        let name = "\(group)-\(session)."
        // 不挤别人，也要挂断自己断线以前的那一个：没有人读它的输出了，系统的 screen 会让所有人都等它。坐在那台前面接着用的，名字前面还有进程号，对不上。
        let hangUp = "/usr/bin/pkill -HUP -f \"^[^ ]*screen -U (-S|-d -R -S|-x) \(group)-\(session)[.]\""
        let script = [
            // 被控端按默认位置找会话。
            "unset TMUX_TMPDIR SCREENDIR attach",
            // 后来才装上 tmux 的，原来在 screen 里跑着的也要接回那一个。死掉的不算，它接不上。
            // 先单独挤掉旧连接，再等一会儿：旧连接断开的 1 秒内去接，系统的 screen 会永远卡住。
            "if \(screenPath) -ls | /usr/bin/grep -F .\(name) | /usr/bin/grep -q tached; then \(isAutomatic ? hangUp : "\(screenPath) -D \(name)") >/dev/null 2>&1; sleep 1.5; \(TerminalScrollback.gapNotice); attach=\"\(isAutomatic ? "-x" : "-d -R -S")\"",
            // 3.0 以前的 tmux 不认后面那一串，坏掉的起不来，都当作没装。只看第一个装着的，被控端找会话时也是这样。
            "else for t in \(tmuxPaths.joined(separator: " ")); do [ -x \"$t\" ] || continue; case \"$(\"$t\" -V 2>/dev/null)\" in \"\"|\"tmux \"[012].*) break;; esac; "
                + "printf %s \"\(TerminalScrollback.tmuxNotice)\"; "
                + "exec \"$t\" -u -L \(group) \(TerminalScrollback.beforeTmuxSession)new-session -A\(isAutomatic ? "" : " -D") -s \(session)\(TerminalScrollback.afterTmuxSession(isAutomatic: isAutomatic)); done; fi",
            TerminalScrollback.screenSetup,
            // 新开的不带 -R：带了它会先说一句「New screen...」，等那句话收起来才显示里面的东西。
            "exec \(screenPath) -U ${attach:--S} \(name)"
        ].joined(separator: "; ")
        return "exec /bin/sh -c '\(script)'"
    }
}

import PeaceDeskCore
import Foundation

/// 把查到的事实变成给人看的话：哪些已经就位，哪些要处理，点哪里去处理。
struct HostSelfCheck: Equatable, Sendable {
    var items: [HostCheck]

    init(items: [HostCheck]) { self.items = items }

    /// - Parameters:
    ///   - facts: 查起来慢，还没查完时是 nil。
    ///   - startsAtLogin: 人想不想要它登录时自动打开。
    ///   - hasTerminalKey: 有没有哪台 Mac 能用钥匙登录终端。
    init(facts: HostFacts?, surroundings: HostSurroundings, privateNetworkAddresses: [String], launchAgent: HostLaunchAgent.Status, startsAtLogin: Bool, hasTerminalKey: Bool) {
        // 会让连接断掉的在最前面：窗口最上面那句结论取第一条。
        items = [
            Self.power(surroundings.power),
            Self.lid(surroundings),
            Self.launchAgent(launchAgent, isWanted: startsAtLogin),
            Self.otherRemoteApps(surroundings.otherRemoteApps),
        ]
        if let facts {
            items += [
                Self.screenSharing(facts.isScreenSharingListening),
                Self.remoteLogin(facts, hasTerminalKey: hasTerminalKey),
                Self.sleep(facts.idleSleepMinutesOnAC, isLaptop: surroundings.isLidClosed != nil),
                Self.fileVault(facts.isFileVaultOn),
                Self.autoLogin(facts.isAutoLoginOn),
                Self.disk(facts.freeDiskBytes),
                facts.isLockCallAvailable ? HostCheck(title: String(localized: "锁屏"), status: .good, detail: String(localized: "系统的锁屏功能可用。"))
                    : HostCheck(title: String(localized: "锁屏"), status: .unknown, detail: String(localized: "这个系统版本里找不到锁屏功能，断开后改用 ⌃⌘Q。实测一遍才知道行不行。")),
                HostCheck(title: String(localized: "系统"), status: .good, detail: facts.system),
                Self.restart(facts),
            ]
        }
        items += [
            privateNetworkAddresses.isEmpty
                ? HostCheck(title: String(localized: "在外面还连不进来"), status: .lookYourself, detail: String(localized: "两台 Mac 都要开着 Tailscale 一类的应用。"), buttons: [HostButton(String(localized: "怎么设置…"), .openWebPage(.awayFromHome))])
                : HostCheck(title: String(localized: "Tailscale 一类的应用别过期"), status: .lookYourself, detail: String(localized: "现在连着。有的隔几个月要重新登录一次，看一眼还剩多久。")),
        ]
        if let facts { items.append(Self.publicAddress(facts)) }
    }

    // MARK: 会让连接断掉的

    private static func power(_ power: HostSurroundings.Power?) -> HostCheck {
        guard let power else { return HostCheck(title: String(localized: "电源"), status: .unknown, detail: String(localized: "没有查出来。")) }
        guard !power.isOnAC else { return HostCheck(title: String(localized: "电源"), status: .good, detail: String(localized: "接着电源。")) }
        return HostCheck(title: String(localized: "没有接电源"), status: .needsAttention, detail: power.batteryPercent.map { String(localized: "电量还剩 \($0)%，用完就连不上了。") } ?? String(localized: "电池用完就连不上了。"),
                         fix: String(localized: "接上电源。"), caveat: String(localized: "电池用完就断"))
    }

    private static func lid(_ surroundings: HostSurroundings) -> HostCheck {
        guard surroundings.isLidClosed != nil else { return HostCheck(title: String(localized: "盖子"), status: .good, detail: String(localized: "台式机，没有盖子。")) }
        guard !surroundings.hasExternalDisplay else { return HostCheck(title: String(localized: "盖子"), status: .good, detail: String(localized: "接着显示器和电源时，合上盖子也不会睡。")) }
        return HostCheck(title: String(localized: "让盖子开着"), status: .lookYourself, detail: String(localized: "没接显示器时，合上盖子它就睡着了，从外面叫不醒。"), caveat: String(localized: "合上盖子就断"))
    }

    private static func launchAgent(_ status: HostLaunchAgent.Status, isWanted: Bool) -> HostCheck {
        let title = String(localized: "登录时自动打开"), caveat = String(localized: "重启以后就断")
        guard isWanted else { return HostCheck(title: title, status: .good, detail: String(localized: "关着。")) }
        func missing(_ detail: String, _ button: HostButton) -> HostCheck {
            HostCheck(title: String(localized: "登录时不会自动打开"), status: .needsAttention, detail: detail, buttons: [button], caveat: caveat)
        }
        return switch status {
        case .loaded: HostCheck(title: title, status: .good, detail: String(localized: "开着，崩溃以后也会自己重新打开。"))
        case .notInstalled, .outdated: missing(String(localized: "这台 Mac 重启以后就连不上了，要有人到它前面重新打开。"), HostButton(String(localized: "打开（开关）", defaultValue: "打开"), .setStartsAtLogin(true)))
        case .notLoaded: missing(String(localized: "可能在系统设置的「登录项与扩展」里被关掉了。它要是自己出错退出，也没人再打开它。"), HostButton(String(localized: "去打开（开关）", defaultValue: "去打开"), .openSettings(.loginItems)))
        case .unknown: HostCheck(title: title, status: .unknown, detail: String(localized: "没有查出来。"))
        }
    }

    private static func otherRemoteApps(_ names: [String]) -> HostCheck {
        names.isEmpty ? HostCheck(title: String(localized: "其他远程控制软件"), status: .good, detail: String(localized: "没有在运行。"))
            : HostCheck(title: String(localized: "\(String.quotedNames(names))也在运行"), status: .lookYourself, detail: String(localized: "锁屏的时候，它可能会吃掉键盘输入，密码就输不进去。用不着就先退出它。"))
    }

    // MARK: 后备的门

    private static func screenSharing(_ isOn: Bool?) -> HostCheck {
        switch isOn {
        case nil: HostCheck(title: String(localized: "屏幕共享"), status: .unknown, detail: String(localized: "没有查出来。"))
        case true?: HostCheck(title: String(localized: "屏幕共享"), status: .good, detail: String(localized: "开着。停在登录窗口、录屏授权过期时，靠它进来。"))
        case false?: HostCheck(title: String(localized: "「屏幕共享」没有开"), status: .needsAttention, detail: String(localized: "停在登录窗口、录屏授权过期时，只能靠它进来。"), fix: String(localized: "打开以后，只允许你自己的账号。"),
                               buttons: [HostButton(String(localized: "去打开（开关）", defaultValue: "去打开"), .openSettings(.sharing))])
        }
    }

    private static func remoteLogin(_ facts: HostFacts, hasTerminalKey: Bool) -> HostCheck {
        let title = String(localized: "远程登录")
        return switch facts.remoteLogin {
        case .keysOnly?: HostCheck(title: title, status: .good, detail: String(localized: "开着，只认钥匙，不收密码。"))
        // 钥匙还没试过就关掉密码，等于把自己关在外面。
        case .acceptsPassword? where !hasTerminalKey: HostCheck(title: title, status: .good, detail: String(localized: "开着，也收密码。从另一台 Mac 打开过一次终端以后，才能放心关掉。"))
        case .acceptsPassword?:
            HostCheck(title: String(localized: "「远程登录」还能用密码进来"), status: .needsAttention, detail: String(localized: "连得到它的人，都能一直猜你的密码。你已经能用钥匙登录，密码可以关掉。"),
                      fix: String(localized: "先从那台 Mac 打开一个终端，留着别关，再拷贝命令，到这台 Mac 的「终端」里运行。"), buttons: [HostButton(String(localized: "拷贝命令"), .copy(refusingPasswords))])
        // 硬盘加了密，重启后停在解锁那一步，只有它能从别处解锁。
        case .off? where facts.isFileVaultOn == true:
            HostCheck(title: String(localized: "「远程登录」没有开"), status: .needsAttention, detail: String(localized: "重启后要先解锁硬盘。人不在时，只能在家里的网络里用它解锁。"), fix: String(localized: "打开以后，只允许你自己的账号。"),
                      buttons: [HostButton(String(localized: "去打开（开关）", defaultValue: "去打开"), .openSettings(.sharing))])
        case .off?: HostCheck(title: title, status: .good, detail: String(localized: "没有开。"))
        case .on?: HostCheck(title: title, status: .unknown, detail: String(localized: "开着，没查出来它还收不收密码。"))
        case nil: HostCheck(title: title, status: .unknown, detail: String(localized: "没有查出来。"))
        }
    }

    /// 写错了会连自己也登录不进来，所以查过没有错才留下。只写第一行的话，换个名字还是收密码。
    static let refusingPasswords = """
    f=/etc/ssh/sshd_config.d/050-peacedesk.conf; \
    printf 'PasswordAuthentication no\\nKbdInteractiveAuthentication no\\n' | sudo tee $f >/dev/null && \
    if sudo /usr/sbin/sshd -t; then echo '\(String(localized: "好了，以后只认钥匙"))'; else sudo rm $f; echo '\(String(localized: "没有改成，已经还原"))'; fi
    """

    // MARK: 设置

    private static func sleep(_ minutes: Int?, isLaptop: Bool) -> HostCheck {
        switch minutes {
        case nil: HostCheck(title: String(localized: "睡眠设置"), status: .unknown, detail: String(localized: "没有查出来。"))
        case 0?: HostCheck(title: String(localized: "睡眠设置"), status: .good, detail: String(localized: "接着电源时不会自动睡眠。"))
        case let minutes?:
            HostCheck(title: String(localized: "停在登录窗口时会睡着"), status: .needsAttention, detail: String(localized: "重启以后没人登录，闲置 \(minutes) 分钟就睡着，「屏幕共享」也进不来。"),
                      fix: isLaptop ? String(localized: "在「选项」里打开「使用电源适配器供电且显示器关闭时，防止自动进入睡眠」。") : String(localized: "打开「显示器关闭时，防止自动进入睡眠」。"),
                      buttons: [HostButton(String(localized: "去打开（开关）", defaultValue: "去打开"), .openSettings(.battery))])
        }
    }

    private static func fileVault(_ isOn: Bool?) -> HostCheck {
        switch isOn {
        case nil: HostCheck(title: String(localized: "文件保险箱"), status: .unknown, detail: String(localized: "没有查出来。"))
        case true?: HostCheck(title: String(localized: "文件保险箱"), status: .good, detail: String(localized: "开着。"))
        case false?: HostCheck(title: String(localized: "硬盘没有加密"), status: .needsAttention, detail: String(localized: "机器被拿走，就能读出里面的东西。"), fix: String(localized: "打开「文件保险箱」。以后每次重启，都要有人先解锁一次。"),
                               buttons: [HostButton(String(localized: "去打开（开关）", defaultValue: "去打开"), .openSettings(.fileVault))])
        }
    }

    private static func autoLogin(_ isOn: Bool?) -> HostCheck {
        switch isOn {
        case nil: HostCheck(title: String(localized: "自动登录"), status: .unknown, detail: String(localized: "没有查出来。"))
        case false?: HostCheck(title: String(localized: "自动登录"), status: .good, detail: String(localized: "没有开。"))
        case true?: HostCheck(title: String(localized: "重启后不输密码就进桌面"), status: .needsAttention, detail: String(localized: "自动登录开着，谁都能用这台 Mac。"), fix: String(localized: "把「自动以此身份登录」关掉。"),
                              buttons: [HostButton(String(localized: "去关掉"), .openSettings(.users))])
        }
    }

    private static func disk(_ bytes: Int64?) -> HostCheck {
        guard let bytes else { return HostCheck(title: String(localized: "储存空间"), status: .unknown, detail: String(localized: "没有查出来。")) }
        let left = "\(bytes / 1_000_000_000) GB", isNearlyGone = bytes < 1_000_000_000
        return bytes < 10_000_000_000
            ? HostCheck(title: String(localized: "硬盘快满了"), status: .needsAttention, detail: isNearlyGone ? String(localized: "只剩不到 1 GB。写满以后，可能就连不上了。") : String(localized: "只剩 \(left)。写满以后，可能就连不上了。"),
                        buttons: [HostButton(String(localized: "去清理"), .openSettings(.storage))], isUrgent: isNearlyGone)
            : HostCheck(title: String(localized: "储存空间"), status: .good, detail: String(localized: "还剩 \(left)。"))
    }

    // MARK: 应用管不了的

    private static func restart(_ facts: HostFacts) -> HostCheck {
        guard facts.isAutoLoginOn != true else { return HostCheck(title: String(localized: "重启以后"), status: .good, detail: String(localized: "会自动登录，登录完就能连。")) }
        let canUnlock = facts.isFileVaultOn == true && facts.isRemoteLoginOn
        return HostCheck(title: String(localized: "停电、重启以后要登录一次"), status: .lookYourself, detail: .paragraph(String(localized: "登录之前连不进来。"), canUnlock ? String(localized: "人不在时，可以在家里的网络里用「远程登录」解锁硬盘。") : nil))
    }

    /// 只有别的门开着时才有风险：PeaceDeskHost 自己不理外面来的连接。
    private static func publicAddress(_ facts: HostFacts) -> HostCheck {
        let title = String(localized: "公网地址")
        guard let addresses = facts.publicIPv6 else { return HostCheck(title: title, status: .unknown, detail: String(localized: "没有查出来。")) }
        guard !addresses.isEmpty else { return HostCheck(title: title, status: .good, detail: String(localized: "没有。")) }
        let detail: String
        switch (facts.isRemoteLoginOn, facts.isScreenSharingListening == true) {
        case (true, true): detail = String(localized: "这台 Mac 有公网地址。PeaceDesk 只接受同一个网络和私有网络里的连接，「远程登录」和「屏幕共享」不会挑人，全靠路由器拦。")
        case (true, false): detail = String(localized: "这台 Mac 有公网地址。PeaceDesk 只接受同一个网络和私有网络里的连接，「远程登录」不会挑人，全靠路由器拦。")
        case (false, true): detail = String(localized: "这台 Mac 有公网地址。PeaceDesk 只接受同一个网络和私有网络里的连接，「屏幕共享」不会挑人，全靠路由器拦。")
        case (false, false): return HostCheck(title: title, status: .good, detail: String(localized: "有，不过「远程登录」和「屏幕共享」都没有开。"))
        }
        return HostCheck(title: String(localized: "路由器要拦住外面来的连接"), status: .lookYourself, detail: detail)
    }

    // MARK: 导出

    /// 可以发给别人看的文本，隐去了用户名和公网地址。导出前仍要先给你过目：加进来的条目里可能有别的内容。
    func exportText() -> String { exportText(userName: NSUserName(), fullName: NSFullUserName(), home: NSHomeDirectory()) }

    func exportText(userName: String, fullName: String, home: String) -> String {
        let lines = items.map { item in
            let label = switch item.status {
            case .good: String(localized: "正常")
            case .needsAttention: String(localized: "要处理")
            case .lookYourself: String(localized: "自己看一眼")
            case .unknown: String(localized: "没查出来")
            }
            return String(localized: "[\(label)] \(item.title)：\(String.paragraph(item.detail, item.fix))")
        }
        return Self.redact(String(localized: "PeaceDeskHost 检查结果 \(Date.now.formatted(.iso8601))\n") + lines.joined(separator: "\n") + "\n", userName: userName, fullName: fullName, home: home)
    }

    static func redact(_ text: String, userName: String, fullName: String, home: String) -> String {
        var text = text.replacingOccurrences(of: home, with: "~")
        // 名字可能很短，紧挨着英文字母或数字的不算：用户名叫 mac 时，不能把 macOS 也抹掉。
        for name in [fullName, userName] where !name.isEmpty {
            text = text.replacingOccurrences(of: "(?<![A-Za-z0-9])\(NSRegularExpression.escapedPattern(for: name))(?![A-Za-z0-9])", with: String(localized: "<用户名>"),
                                             options: [.regularExpression, .caseInsensitive])
        }
        let hidden = String(localized: "<公网地址>")
        text = text.replacing(/\d{1,3}(?:\.\d{1,3}){3}/) { isPrivateAddress($0.output, AF_INET) ?? true ? String($0.output) : hidden }
        return text.replacing(/[0-9A-Fa-f]*:[0-9A-Fa-f]*:[0-9A-Fa-f:]*/) { match in
            // 后面紧跟着冒号或端口时解析不出来。时间和网卡地址每段最多两位，除此之外宁可多抹。
            let isHarmless = isPrivateAddress(match.output, AF_INET6) ?? match.output.split(separator: ":").allSatisfy { $0.count <= 2 }
            return isHarmless ? String(match.output) : hidden
        }
    }

    /// nil 表示它不是一个完整的地址。
    private static func isPrivateAddress(_ text: Substring, _ family: Int32) -> Bool? {
        var bytes = [UInt8](repeating: 0, count: family == AF_INET ? 4 : 16)
        return inet_pton(family, String(text), &bytes) == 1 ? PeerAddress.isPrivate(bytes) : nil
    }
}

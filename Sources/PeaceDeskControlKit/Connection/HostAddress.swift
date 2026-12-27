import PeaceDeskLink
import Foundation
import Network

/// 人填的一个地址：IP、`.local` 名字或私有网络里的域名，可以带端口。
struct HostAddress: Equatable {
    /// 不带方括号。
    let host: String
    let port: UInt16?

    /// 只看写法对不对，通不通要连了才知道。地址会原样出现在命令行里，所以不认识的字符一律不收。
    init?(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines), digits: Substring?
        guard text.utf8.count <= 260 else { return nil }
        if Self.isIPv6(text) {
            (host, digits) = (text, nil)
        } else if let match = text.wholeMatch(of: /\[([^\]]+)\](?::(\d+))?/), Self.isIPv6(String(match.1)) {
            (host, digits) = (String(match.1), match.2)
        } else if let match = text.wholeMatch(of: /([A-Za-z0-9.\-]+)(?::(\d+))?/), Self.isName(match.1) {
            (host, digits) = (String(match.1), match.2)
        } else {
            return nil
        }
        port = digits.flatMap { UInt16($0) }
        guard digits == nil || port ?? 0 > 0 else { return nil }
    }

    func endpoint(defaultPort: UInt16) -> NWEndpoint { .hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(integerLiteral: port ?? defaultPort)) }

    private var socketAddress: SocketAddress? { SocketAddress(host: NWEndpoint.Host(host), port: 0) }
    /// 和本机在同一个网段里，不经过隧道。
    var isOnThisNetwork: Bool { socketAddress.map(LocalNetwork.contains) ?? false }
    /// 链路本地地址带着网卡编号，换个网络就没用了。
    var isLinkLocal: Bool { host.contains("%") }
    /// 是名字，不是 IP。
    var isName: Bool { socketAddress == nil }
    /// 私有网络才会给的：100.64/10、fc00::/7，或者不是「.local」的域名。
    var isOnPrivateNetwork: Bool {
        guard let bytes = socketAddress?.addressBytes else { return host.contains(".") && !host.hasSuffix(".local") }
        return bytes.count == 4 ? bytes[0] == 100 && bytes[1] & 0xC0 == 64 : bytes[0] & 0xFE == 0xFC
    }

    private static func isName(_ text: Substring) -> Bool {
        let labels = text.split(separator: ".", omittingEmptySubsequences: false)
        // 全是数字和点，就只能是 IPv4。
        if labels.allSatisfy({ $0.allSatisfy(\.isNumber) }) { return labels.count == 4 && labels.allSatisfy { UInt8($0) != nil } }
        return labels.allSatisfy { (1...63).contains($0.count) && $0.first != "-" && $0.last != "-" }
    }

    private static func isIPv6(_ text: String) -> Bool {
        var address = in6_addr()
        // 链路本地地址后面可以带网卡名，例如 fe80::1%en0。
        let parts = text.split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 1 || parts[1].wholeMatch(of: /[A-Za-z0-9]{1,15}/) != nil else { return false }
        return inet_pton(AF_INET6, String(parts[0]), &address) == 1
    }
}

extension SavedHost {
    /// 知道的所有地址：上次连上的、手填的、它自己说的。
    var knownAddresses: [HostAddress] { ([lastAddress].compactMap(\.self) + addresses + (learnedAddresses ?? [])).compactMap(HostAddress.init) }

    /// 记下它自己说的私有网络地址，整组换掉。
    ///
    /// 局域网地址不收：到了别处，那是别人的机器。名字也不收：它可能指向任何地方。
    /// 一个都没有时留着原来的：它可能只是刚开机，私有网络还没连上。这时忘掉的话，人出了门就再也找不到它。
    /// - Parameter said: 来自那台 Mac，写了什么、写了多少都不一定。nil 是旧版，它不说。
    mutating func learnAddresses(_ said: [String]?) {
        let usable = (said ?? []).prefix(32).compactMap(HostAddress.init).filter { $0.isOnPrivateNetwork && !$0.isName && $0.port == nil }
        guard !usable.isEmpty else { return }
        learnedAddresses = Array(usable.reduce(into: [String]()) { if !$0.contains($1.host) { $0.append($1.host) } }.prefix(8))
    }

    /// PeaceDesk 没连着时，系统自己的「屏幕共享」和 `ssh` 该用哪个地址，最可能通的在前。只要主机，不要端口：那是 PeaceDesk 自己的端口。
    ///
    /// - Parameter isAtHome: 解锁磁盘只能在家里的局域网做，那时私有网络也还没运行。别的时候多半人在外面，家里的地址连不上。
    func systemAddresses(isAtHome: Bool) -> [String] {
        func rank(_ address: HostAddress) -> Int {
            if address.isLinkLocal { return 3 }
            if address.isOnThisNetwork { return 0 }
            return address.isOnPrivateNetwork == isAtHome ? 2 : 1
        }
        return knownAddresses.sorted { rank($0) < rank($1) }.reduce(into: []) { if !$0.contains($1.host) { $0.append($1.host) } }
    }

    func systemAddress(isAtHome: Bool) -> String? { systemAddresses(isAtHome: isAtHome).first }
}

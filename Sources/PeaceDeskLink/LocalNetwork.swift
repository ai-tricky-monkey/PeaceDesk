import PeaceDeskCore
import Foundation
import Network

/// 本机各网卡所在的网段。
public enum LocalNetwork {
    struct Interface {
        var name: String
        var address: [UInt8]
        var mask: [UInt8]
        /// 隧道（Tailscale、公司 VPN）都是点对点网卡。
        var isTunnel: Bool
        var isLoopback: Bool
        /// 系统给网卡的编号。
        var index: UInt32 = 0

        func contains(_ other: [UInt8]) -> Bool {
            other.count == address.count && zip(zip(other, address), mask).allSatisfy { ($0.0 ^ $0.1) & $1 == 0 }
        }
    }

    /// 对方和本机在同一个网段里，不经过隧道。决定默认用清晰还是省流。
    public static func contains(_ address: SocketAddress) -> Bool { contains(address.addressBytes, on: address.interfaceIndex, in: interfaces()) }

    /// - Parameter interface: 地址写明了属于哪块网卡时是它的编号，没写是 0。
    static func contains(_ address: [UInt8], on interface: UInt32 = 0, in interfaces: [Interface]) -> Bool {
        // 每块网卡都有 fe80:: 这一段，不看网卡的话，隧道那头的设备也会算成在局域网里。
        interfaces.contains { !$0.isTunnel && (interface == 0 || $0.index == interface) && $0.contains(address) }
    }

    /// 被控端只理会来自局域网和私有网络的来源。家里有公网 IPv6 时，坐在旁边的那台用的也可能是公网地址，所以还要看是不是同一个网段。
    package static func accepts(_ source: SocketAddress) -> Bool { accepts(source, in: interfaces()) }

    static func accepts(_ source: SocketAddress, in interfaces: @autoclosure () -> [Interface]) -> Bool {
        PeerAddress.isPrivate(source.addressBytes) || contains(source.addressBytes, on: source.interfaceIndex, in: interfaces())
    }

    /// 别的设备可以用来连本机的 IPv4 地址，局域网在前，私有网络在后。
    public static func addresses() -> [String] { addresses(of: interfaces()) }

    static func addresses(of interfaces: [Interface]) -> [String] {
        let usable = reachable(interfaces)
        return (usable.filter { !$0.isTunnel } + usable.filter(\.isTunnel)).map { $0.address.map(String.init).joined(separator: ".") }
    }

    /// 本机在私有网络（Tailscale 这类）里的 IPv4 地址，出了家门也能用它连到这里。
    ///
    /// 只认 100.64/10：别的隧道多半是公司或商用的 VPN，它给的地址从外面到不了。
    public static func privateNetworkAddresses() -> [String] { privateNetworkAddresses(of: interfaces()) }

    static func privateNetworkAddresses(of interfaces: [Interface]) -> [String] {
        addresses(of: interfaces.filter { $0.isTunnel && $0.address.count == 4 && $0.address[0] == 100 && $0.address[1] & 0xC0 == 64 })
    }

    /// 系统准不准本应用和局域网里的设备通信。nil 表示现在没连着局域网，或者没问出来。
    ///
    /// 系统没有直接问的接口，只能朝同一网段的一个地址开 UDP 连接，看它拦不拦；不发送任何内容。第一次问会弹出系统的授权框。
    public static func isAccessAllowed() async -> Bool? {
        guard let neighbour = neighbour(in: interfaces()), let address = IPv4Address(Data(neighbour)) else { return nil }
        let connection = NWConnection(host: .ipv4(address), port: 9, using: .udp), (answers, answer) = AsyncStream<Bool?>.makeStream()
        connection.stateUpdateHandler = { [weak connection] state in
            switch state {
            case .ready: answer.yield(true)
            case .waiting, .failed: answer.yield(connection?.currentPath?.unsatisfiedReason == .localNetworkDenied ? false : nil)
            default: break
            }
        }
        connection.start(queue: .global(qos: .utility))
        let deadline = Task {
            try await Task.sleep(for: .seconds(2))
            answer.finish()
        }
        defer {
            deadline.cancel()
            connection.cancel()
        }
        for await answer in answers { return answer }
        return nil
    }

    /// 同一网段里的另一个地址。有没有设备在用都行。
    static func neighbour(in interfaces: [Interface]) -> [UInt8]? {
        guard let own = reachable(interfaces.filter { !$0.isTunnel }).first, own.mask[3] <= 252 else { return nil }
        let network = zip(own.address, own.mask).map { $0 & $1 }
        return [1, 2].map { network.dropLast() + [network[3] | $0] }.first { $0 != own.address }
    }

    /// 有 IPv4 地址、别的设备连得到的网卡。系统自动分配的 169.254 平时没用，只有它时才算数：两台 Mac 用一根网线或雷雳线直连就是这样。
    private static func reachable(_ interfaces: [Interface]) -> [Interface] {
        let usable = interfaces.filter { $0.address.count == 4 && !$0.isLoopback && PeerAddress.isPrivate($0.address) }
        let assigned = usable.filter { $0.address.prefix(2) != [169, 254] }
        return assigned.isEmpty ? usable : assigned
    }

    private static func interfaces() -> [Interface] {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return [] }
        defer { freeifaddrs(first) }
        return sequence(first: first, next: { $0?.pointee.ifa_next }).compactMap { entry in
            guard let entry = entry?.pointee, Int32(bitPattern: entry.ifa_flags) & IFF_UP != 0,
                  let address = bytes(entry.ifa_addr), let mask = bytes(entry.ifa_netmask, family: entry.ifa_addr.pointee.sa_family) else { return nil }
            let flags = Int32(bitPattern: entry.ifa_flags)
            return Interface(name: String(cString: entry.ifa_name), address: address, mask: mask,
                             isTunnel: flags & IFF_POINTOPOINT != 0, isLoopback: flags & IFF_LOOPBACK != 0, index: if_nametoindex(entry.ifa_name))
        }
    }

    /// 掩码的 `sa_family` 常常没填，长度也可能被截短，缺的部分按 0 算。
    private static func bytes(_ pointer: UnsafeMutablePointer<sockaddr>?, family: sa_family_t? = nil) -> [UInt8]? {
        guard let pointer else { return nil }
        let (offset, count) = switch Int32(family ?? pointer.pointee.sa_family) {
        case AF_INET: (4, 4)
        case AF_INET6: (8, 16)
        default: (0, 0)
        }
        guard count > 0 else { return nil }
        let available = Int(pointer.pointee.sa_len)
        return (0..<count).map { index in
            guard offset + index < available else { return 0 }
            return UnsafeRawPointer(pointer).load(fromByteOffset: offset + index, as: UInt8.self)
        }
    }
}

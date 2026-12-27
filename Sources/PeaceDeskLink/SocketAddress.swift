import Foundation
import Network

/// 一个 IP 地址加端口，直接给 POSIX 套接字用。
public struct SocketAddress: Equatable, Sendable {
    package private(set) var storage = sockaddr_storage()

    package var family: Int32 { Int32(storage.ss_family) }

    public init?(host: NWEndpoint.Host, port: UInt16) {
        switch host {
        case .ipv4(let address): self.init(ipv4: address, port: port)
        case .ipv6(let address):
            if let mapped = address.asIPv4 { self.init(ipv4: mapped, port: port) } else { self.init(ipv6: address, port: port) }
        default: return nil
        }
    }

    private init(ipv4 address: IPv4Address, port: UInt16) {
        withUnsafeMutablePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { target in
                target.pointee.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                target.pointee.sin_family = sa_family_t(AF_INET)
                target.pointee.sin_port = port.bigEndian
                _ = address.rawValue.withUnsafeBytes { memcpy(&target.pointee.sin_addr, $0.baseAddress!, 4) }
            }
        }
    }

    private init(ipv6 address: IPv6Address, port: UInt16) {
        withUnsafeMutablePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { target in
                target.pointee.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
                target.pointee.sin6_family = sa_family_t(AF_INET6)
                target.pointee.sin6_port = port.bigEndian
                // 链路本地地址离开网卡编号就没有意义。
                target.pointee.sin6_scope_id = UInt32(address.interface?.index ?? 0)
                _ = address.rawValue.withUnsafeBytes { memcpy(&target.pointee.sin6_addr, $0.baseAddress!, 16) }
            }
        }
    }

    package init(_ storage: sockaddr_storage) { self.storage = storage }

    public var port: UInt16 {
        withUnsafeBytes(of: storage) { UInt16(bigEndian: $0.loadUnaligned(fromByteOffset: 2, as: UInt16.self)) }
    }

    public var addressBytes: [UInt8] {
        withUnsafeBytes(of: storage) { family == AF_INET ? Array($0[4..<8]) : Array($0[8..<24]) }
    }

    /// 链路本地地址属于哪块网卡，没写是 0。
    package var interfaceIndex: UInt32 {
        withUnsafeBytes(of: storage) { family == AF_INET6 ? $0.loadUnaligned(fromByteOffset: 24, as: UInt32.self) : 0 }
    }

    package func withSockaddr<R>(_ body: (UnsafePointer<sockaddr>, socklen_t) -> R) -> R {
        withUnsafePointer(to: storage) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t($0.pointee.sa_len)) }
        }
    }

    public static func == (left: SocketAddress, right: SocketAddress) -> Bool {
        left.family == right.family && left.port == right.port && left.addressBytes == right.addressBytes
    }
}

extension SecureChannel {
    /// 对方拨的是本机哪个地址。实时通道绑在同一个地址上，多网卡时回包才不会从别的地址发出去。
    public func localAddress(port: UInt16) -> SocketAddress? {
        guard case .hostPort(let host, _)? = path?.localEndpoint else { return nil }
        return SocketAddress(host: host, port: port)
    }

    public func remoteAddress(port: UInt16) -> SocketAddress? {
        guard case .hostPort(let host, _)? = path?.remoteEndpoint else { return nil }
        return SocketAddress(host: host, port: port)
    }
}

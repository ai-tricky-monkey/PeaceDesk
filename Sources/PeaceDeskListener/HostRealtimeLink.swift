import Darwin
import PeaceDeskCore
import PeaceDeskLink
import Foundation

extension RealtimeLink {
    /// 被控端：`local` 是对方拨的地址，先试约定端口，被占用就由系统分配。`remote` 是控制通道那一头的地址。
    public static func host(on local: SocketAddress, from remote: SocketAddress? = nil, secret: Data) throws -> RealtimeLink {
        let descriptor = try openSocket(family: local.family)
        func bound(to address: SocketAddress) -> Int32 { address.withSockaddr { bind(descriptor, $0, $1) } == 0 ? 0 : errno }
        var code = bound(to: local)
        // 上一次会话的套接字要等接收停下才真正关上。等它让出端口，别急着换：防火墙和私有网络多半只放行这一个。
        for _ in 0..<30 where code == EADDRINUSE {
            usleep(1_000)
            code = bound(to: local)
        }
        if code == EADDRINUSE, let any = local.with(port: 0) { code = bound(to: any) }
        guard code == 0 else {
            Darwin.close(descriptor)
            throw LinkError.socket(String(localized: "绑定端口"), code)
        }
        return RealtimeLink(role: .host, secret: secret, descriptor: descriptor, peer: nil, knownSource: remote?.addressBytes)
    }
}

private extension SocketAddress {
    func with(port: UInt16) -> SocketAddress? {
        var copy = storage
        withUnsafeMutableBytes(of: &copy) { $0.storeBytes(of: port.bigEndian, toByteOffset: 2, as: UInt16.self) }
        return SocketAddress(copy)
    }
}

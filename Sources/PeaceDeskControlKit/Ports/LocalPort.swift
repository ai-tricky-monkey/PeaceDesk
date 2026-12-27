import PeaceDeskLink
import Foundation
import Network

/// 这台 Mac 自己的 localhost 上的端口。这里只去连，从不监听：听的是 ssh。
enum LocalPort {
    /// 已经有应用在 localhost 上用着它。
    ///
    /// 每次启动 ssh 前都要问：别的应用听着所有网卡时，ssh 照样能在 127.0.0.1 上听，那个应用就悄悄被顶掉了。
    /// IPv6 的也要问：浏览器打开 localhost 时先试它，打开的就是别人的网页。
    static func isTaken(_ port: UInt16) -> Bool { answers(.ipv4(.loopback), port) || answers(.ipv6(.loopback), port) }

    /// 等这几个端口都没有人听了，最多两秒。
    static func waitUntilFree(_ ports: Set<UInt16>) async {
        let deadline = ContinuousClock.now + .seconds(2)
        while !Task.isCancelled, ContinuousClock.now < deadline, ports.contains(where: isTaken) { try? await Task.sleep(for: .milliseconds(50)) }
    }

    /// 给每条映射挑一个本机端口：先用上次用着的，再用想要的，都被占着就往后找。实在没有空的，结果里就没有它。
    static func assign(_ mappings: [PortMapping], keeping previous: [PortMapping.ID: UInt16] = [:], isTaken: (UInt16) -> Bool) -> [PortMapping.ID: UInt16] {
        var ports: [PortMapping.ID: UInt16] = [:]
        func take(_ port: UInt16?, for mapping: PortMapping) -> Bool {
            guard let port, port >= 1_024, !ports.values.contains(port), !isTaken(port) else { return false }
            ports[mapping.id] = port
            return true
        }
        // 能用上自己那个的先都用上，剩下的再去找，免得把别人想要的占了。
        let displaced = mappings.filter { !take(previous[$0.id], for: $0) && !take($0.localPort, for: $0) }
        for mapping in displaced { _ = (1...200).first { take(UInt16(exactly: Int(mapping.localPort) + $0), for: mapping) } }
        return ports
    }

    private static func answers(_ host: NWEndpoint.Host, _ port: UInt16) -> Bool {
        guard let socket = LocalSocket(to: host, port: port) else { return false }
        // 本机的连接瞬间就有结果。等不到，是有人在听，只是忙不过来。
        var waiting = pollfd(fd: socket.descriptor, events: Int16(POLLOUT), revents: 0)
        guard poll(&waiting, 1, 100) == 1 else { return true }
        var failure: Int32 = 0, size = socklen_t(MemoryLayout<Int32>.size)
        return getsockopt(socket.descriptor, SOL_SOCKET, SO_ERROR, &failure, &size) == 0 && failure == 0
    }
}

/// 连着 localhost 的一个端口，放掉就断开。连没连上不管，什么都不发。
final class LocalSocket {
    let descriptor: Int32

    init?(to host: NWEndpoint.Host = .ipv4(.loopback), port: UInt16) {
        guard let address = SocketAddress(host: host, port: port) else { return nil }
        let descriptor = socket(address.family, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return nil }
        // 不能漏给之后启动的 ssh，否则这边放掉了它还连着。
        guard fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0, fcntl(descriptor, F_SETFL, O_NONBLOCK) == 0,
              address.withSockaddr({ connect(descriptor, $0, $1) }) == 0 || errno == EINPROGRESS else {
            close(descriptor)
            return nil
        }
        self.descriptor = descriptor
    }

    deinit { close(descriptor) }
}

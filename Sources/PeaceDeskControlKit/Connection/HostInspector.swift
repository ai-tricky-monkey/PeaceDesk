import PeaceDeskLink
import Foundation
import Network

/// 连不上时，敲一敲那台 Mac 的几个端口，看出为什么。
///
/// 只做普通的 TCP 连接，接上就断，不发任何内容，不说自己是谁，也不要指纹。
struct HostInspector: Sendable {
    enum Echo: Equatable, Sendable {
        case answers
        /// 那台机器在，但没有程序在等这个端口。
        case refused
        case silent
    }

    private struct Door {
        var session: NWEndpoint
        /// 别的服务用同一台主机。
        var host: NWEndpoint.Host?
    }

    /// SSH 和「屏幕共享」。PeaceDesk 的端口没有回音时，用它们看出那台 Mac 到底在不在。
    var systemPorts: [UInt16] = [22, 5_900]
    var knock: @Sendable (NWEndpoint) async -> Echo = { await HostInspector.knock(on: $0) }
    var isOffline: @Sendable () async -> Bool = { await HostInspector.isOffline() }
    var isOnPrivateNetwork: @Sendable () -> Bool = { !LocalNetwork.privateNetworkAddresses().isEmpty }

    /// 为什么连不上。nil 表示现在有回音了，可以再连一次。
    /// - Parameters:
    ///   - nearby: 正在局域网里广播的。
    ///   - strangers: 上次拨过去，应答的是别的机器。它们的回音不算数。
    func reason(_ addresses: [HostAddress], nearby: [NearbyHostBrowser.Found] = [], sessionPort: UInt16, strangers: Set<NWEndpoint> = []) async -> UnreachableReason? {
        if await isOffline() { return .offline }
        let isOnPrivateNetwork = isOnPrivateNetwork()
        // 私有网络里的地址只属于它。局域网的地址和「.local」名字不一定：别处的 Wi-Fi 可能和家里是同一个网段，那个地址上是别人的机器。
        var own = nearby.map { Door(session: $0.endpoint, host: $0.address.map { NWEndpoint.Host($0) }) }, shared: [Door] = []
        for address in addresses {
            let door = Door(session: address.endpoint(defaultPort: sessionPort), host: NWEndpoint.Host(address.host))
            if !address.isOnPrivateNetwork { shared.append(door) } else if address.isName || isOnPrivateNetwork { own.append(door) }
        }
        own.removeAll { strangers.contains($0.session) }
        shared.removeAll { strangers.contains($0.session) }

        let echoes = await echoes(from: (own + shared).map(\.session))
        if echoes.values.contains(.answers) { return nil }
        // 要靠私有网络里的地址才找得到它，这台 Mac 却没连着。局域网的地址在这里到不了它，出声的是别人的机器。
        let mayBeAtHome = addresses.contains(where: \.isOnThisNetwork)
        // 「.local」名字只在同一个局域网里解析得到。它拒绝了，人就在家。
        let isRefusedByName = addresses.contains { $0.isName && !$0.isOnPrivateNetwork && echoes[$0.endpoint(defaultPort: sessionPort)] == .refused }
        if mayNeedPrivateNetwork(addresses, nearby: nearby), !mayBeAtHome, !isRefusedByName, own.allSatisfy({ echoes[$0.session] == .silent }) { return .noPrivateNetwork }
        let telling = own.isEmpty ? shared : own
        if telling.contains(where: { echoes[$0.session] == .refused }) { return .hostNotRunning }
        let services = telling.compactMap(\.host).flatMap { host in systemPorts.map { NWEndpoint.hostPort(host: host, port: NWEndpoint.Port(integerLiteral: $0)) } }
        if await self.echoes(from: services).values.contains(where: { $0 != .silent }) { return .portBlocked }
        // 记着的都是家里的地址，在外面一个也到不了。那台 Mac 可能好好的。
        let knowsOnlyHomeAddresses = nearby.isEmpty && !addresses.isEmpty && !mayBeAtHome && !addresses.contains(where: \.isOnPrivateNetwork)
        return isOnPrivateNetwork && knowsOnlyHomeAddresses ? .privateAddressUnknown : .silent
    }

    /// 那台 Mac 有私有网络里的地址，这台却没连着私有网络。人在外面的话，要先连上才找得到它。
    func mayNeedPrivateNetwork(_ addresses: [HostAddress], nearby: [NearbyHostBrowser.Found]) -> Bool {
        nearby.isEmpty && !isOnPrivateNetwork() && addresses.contains { $0.isOnPrivateNetwork && !$0.isName }
    }

    /// 不在附近的那台，现在从私有网络连不连得上。
    func reach(_ addresses: [HostAddress], sessionPort: UInt16) async -> HostReach {
        let isOnPrivateNetwork = isOnPrivateNetwork(), usable = addresses.filter { $0.isOnPrivateNetwork && ($0.isName || isOnPrivateNetwork) }
        let echoes = await echoes(from: usable.map { $0.endpoint(defaultPort: sessionPort) }).values
        return echoes.contains(.answers) ? .reachable : echoes.contains(.refused) ? .hostNotRunning : .silent
    }

    private func echoes(from endpoints: [NWEndpoint]) async -> [NWEndpoint: Echo] {
        await withTaskGroup(of: (NWEndpoint, Echo).self) { group in
            for endpoint in Set(endpoints) { group.addTask { [knock] in (endpoint, await knock(endpoint)) } }
            return await group.reduce(into: [:]) { $0[$1.0] = $1.1 }
        }
    }

    static func knock(on endpoint: NWEndpoint, patience: Duration = .seconds(2)) async -> Echo {
        let parameters = NWParameters.tcp
        // 系统设置里的代理会替那台 Mac 应答。
        parameters.preferNoProxies = true
        let connection = NWConnection(to: endpoint, using: parameters), (echoes, echo) = AsyncStream<Echo>.makeStream()
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready: echo.yield(.answers)
            case .waiting(let error), .failed(let error): echo.yield(error == .posix(.ECONNREFUSED) ? .refused : .silent)
            default: break
            }
        }
        connection.start(queue: .global(qos: .utility))
        let deadline = Task {
            try await Task.sleep(for: patience)
            echo.finish()
        }
        defer {
            deadline.cancel()
            connection.cancel()
        }
        return await echoes.first { _ in true } ?? .silent
    }

    private static func isOffline() async -> Bool {
        let monitor = NWPathMonitor()
        defer { monitor.cancel() }
        return await monitor.first { _ in true }?.status == .unsatisfied
    }
}

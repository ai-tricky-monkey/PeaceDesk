import PeaceDeskCore
import PeaceDeskLink
import Foundation
import Network
import Synchronization
import SystemConfiguration

/// 被控端的监听。没配对的设备在握手阶段就被拒，`onChannel` 不会被调用。
public final class SecureListener: Sendable {
    private let listener: NWListener
    private let advertiser: NearbyAdvertiser?
    private let port: UInt16
    private let queue = DispatchQueue(label: "peacedesk.listener", qos: .userInitiated)
    private let handshakes = Mutex(HandshakeQueue<SecureChannel>())
    var pendingHandshakes: Int { handshakes.withLock { $0.waiting.count } }

    public struct Advertisement: Sendable {
        public var name: String
        public var id: DeviceID
        /// 这台 Mac 在局域网里的名字，不带「.local」。系统的广播里本来就有，但对方用的接口不给看，所以再写一遍。
        public var localName: String?

        public init(name: String, id: DeviceID, localName: String? = SCDynamicStoreCopyLocalHostName(nil) as String?) {
            self.name = name
            self.id = id
            self.localName = localName
        }

        public var record: NWTXTRecord {
            var record = NWTXTRecord(["id": id.raw.base64EncodedString()])
            record["host"] = localName
            return record
        }
    }

    /// - Parameters:
    ///   - loopbackOnly: 测试时只监听 127.0.0.1。
    ///   - port: 0 表示由系统分配。
    init(port: UInt16, loopbackOnly: Bool, parameters: NWParameters, advertiser: NearbyAdvertiser?) throws {
        self.port = port
        self.advertiser = advertiser
        parameters.allowLocalEndpointReuse = true
        if loopbackOnly {
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port) ?? .any)
            listener = try NWListener(using: parameters)
        } else {
            listener = try NWListener(using: parameters, on: NWEndpoint.Port(rawValue: port) ?? .any)
        }
    }

    public static func session(port: UInt16 = LinkPorts.session, loopbackOnly: Bool = false, identity: ConnectionIdentity, peers: PeerStore,
                               advertisement: Advertisement? = nil) throws -> SecureListener {
        try SecureListener(port: port, loopbackOnly: loopbackOnly,
                           parameters: SecureChannel.parameters(identity: identity, protocolName: LinkPorts.sessionProtocol) { peers.peer(presenting: $0) != nil },
                           advertiser: advertisement.map { NearbyAdvertiser($0) })
    }

    /// 开始监听，返回实际端口。
    ///
    /// - Parameters:
    ///   - onRefusal: 有人连过来但没通过认证，给出来源地址。
    ///   - onFailure: 监听中途停了，要重新建一个。
    public func start(onChannel: @escaping @Sendable (SecureChannel) -> Void, onRefusal: @escaping @Sendable (String?) -> Void = { _ in },
                      onFailure: @escaping @Sendable (Error) -> Void = { _ in }) async throws -> UInt16 {
        listener.newConnectionHandler = { [weak self] connection in
            // 只理会局域网和私有网络，其余连一个字节都不解析。
            guard let self, case .hostPort(let host, _) = connection.endpoint, let source = SocketAddress(host: host, port: 0), LocalNetwork.accepts(source) else {
                onRefusal(connection.endpoint.hostText)
                return connection.cancel()
            }
            let channel = SecureChannel(connection: connection)
            if let crowdedOut = handshakes.withLock({ $0.add(channel, from: source.addressBytes) }) {
                crowdedOut.close()
                onRefusal(crowdedOut.remoteAddress)
            }
            Task { [weak self] in
                defer { self?.handshakes.withLock { $0.remove { $0 === channel } } }
                do {
                    try await channel.open()
                    try await channel.send(SecureChannel.admission)
                } catch LinkError.closed {
                    // 没说完就挂断的，多半是主控端来看看这台在不在。被挤掉的也走到这里，上面已经报过了。
                    return
                } catch { return onRefusal(channel.remoteAddress) }
                onChannel(channel)
            }
        }
        let isStarting = Mutex(true)
        let opened = try await withCheckedThrowingContinuation { continuation in
            @Sendable func finishStarting() -> Bool { isStarting.withLock { let was = $0; $0 = false; return was } }
            listener.stateUpdateHandler = { [listener, port] state in
                switch state {
                case .ready:
                    if finishStarting() { continuation.resume(returning: listener.port?.rawValue ?? 0) }
                case .failed(let reason), .waiting(let reason):
                    let error: Error = reason == .posix(.EADDRINUSE) ? LinkError.portInUse(port) : reason
                    if finishStarting() { continuation.resume(throwing: error) } else { onFailure(error) }
                    listener.cancel()
                case .cancelled:
                    if finishStarting() { continuation.resume(throwing: LinkError.closed) }
                default: break
                }
            }
            listener.start(queue: queue)
        }
        advertiser?.start(port: opened)
        return opened
    }

    public func stop() {
        listener.cancel()
        advertiser?.stop()
    }

    deinit { stop() }
}

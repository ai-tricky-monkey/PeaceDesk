import PeaceDeskCore
import Foundation
import Network
import Security
import Synchronization

/// 两端约定的端口和协议名。
public enum LinkPorts {
    /// 控制、文件、剪贴板（TCP）和实时通道（UDP）共用一个号码，防火墙规则好写。
    public static let session: UInt16 = 7790
    /// 只在配对窗口打开的两分钟里监听。
    public static let pairing: UInt16 = 7791

    package static let sessionProtocol = "peacedesk/1"
    package static let pairingProtocol = "peacedesk-pair/1"
    /// 局域网广播用的服务名，两端的 Info.plist 里也要写。
    public static let nearbyService = "_peacedesk._tcp"
}

/// 可靠通道里的一段数据。
public enum ChannelFrame: Equatable, Sendable {
    /// JSON 消息。
    case message(Data)
    /// 文件或剪贴板的原始内容。
    case bytes(Data)

    public static let maxMessage = 4 << 20
    public static let maxBytes = 1 << 20
}

/// 双向认证的 TLS 1.3 连接，按段收发。
///
/// 用 TCP 而不是系统的 QUIC：macOS 26 的 QUIC 接口在任务取消时会让进程崩溃，也没有主动关闭连接的方法；
/// 弱网下的表现又差到不能传画面（2026-12-25 实测）。画面、声音和键鼠本来就不走这里。
public final class SecureChannel: Sendable {
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let state = Mutex(State())

    /// 对方的地址，例如 192.168.1.5。拨的是局域网里发现的服务名时，连上以后才有。
    public var remoteAddress: String? { connection.endpoint.hostText ?? state.withLock { $0.reachedAddress } }

    private struct State {
        var reachedAddress: String?
        var isClosed = false
        var failure: LinkError?
        var opening: CheckedContinuation<Void, Error>?
    }

    package init(connection: NWConnection) {
        self.connection = connection
        queue = DispatchQueue(label: "peacedesk.channel", qos: .userInitiated)
    }

    deinit { connection.cancel() }

    /// 完成握手后返回。握手失败、超时或任务取消都会抛错并关闭连接。
    public func open(timeout: Duration = .seconds(5)) async throws {
        let deadline = Task { [weak self] in
            try await Task.sleep(for: timeout)
            self?.close(with: .timedOut)
        }
        defer { deadline.cancel() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let closed: LinkError? = state.withLock {
                    if $0.isClosed { return $0.failure ?? .closed }
                    $0.opening = continuation
                    return nil
                }
                if let closed { return continuation.resume(throwing: closed) }
                connection.stateUpdateHandler = { [weak self] in self?.connectionChanged($0) }
                connection.start(queue: queue)
            }
        } onCancel: {
            close()
        }
    }

    private func connectionChanged(_ new: NWConnection.State) {
        switch new {
        case .ready:
            let reached = connection.currentPath?.remoteEndpoint?.hostText
            state.withLock {
                $0.reachedAddress = reached
                return $0.opening.take()
            }?.resume()
        case .failed(let error), .waiting(let error):
            // 目标不可达时系统会停在 waiting 里等网络恢复。多个地址同时试，失败的要立刻让位。
            close(with: Self.reason(for: error, unsatisfied: connection.currentPath?.unsatisfiedReason))
        case .cancelled:
            close()
        default:
            break
        }
    }

    /// 没给「本地网络」授权时，按地址去连看得出来；按「.local」名字去连，系统只给一个查名字的错误。
    static func reason(for error: NWError, unsatisfied: NWPath.UnsatisfiedReason?) -> LinkError {
        if unsatisfied == .localNetworkDenied || error == .dns(DNSServiceErrorType(kDNSServiceErr_PolicyDenied)) { return .localNetworkDenied }
        return error.isRefusal ? refusal : error == .posix(.ECONNREFUSED) ? .notListening : .closed
    }

    public func close() { close(with: .closed) }

    private func close(with error: LinkError) {
        let opening: CheckedContinuation<Void, Error>? = state.withLock {
            guard !$0.isClosed else { return nil }
            $0.isClosed = true
            $0.failure = error
            return $0.opening.take()
        }
        connection.cancel()
        opening?.resume(throwing: error)
    }

    public var isClosed: Bool { state.withLock { $0.isClosed } }

    var path: NWPath? { connection.currentPath }

    /// 对方出示的证书链，配对名单据此认出是哪台设备。
    var peerTrust: SecTrust? {
        guard let tls = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata else { return nil }
        var certificates: [SecCertificate] = []
        sec_protocol_metadata_access_peer_certificate_chain(tls.securityProtocolMetadata) { certificates.append(sec_certificate_copy_ref($0).takeRetainedValue()) }
        var trust: SecTrust?
        guard !certificates.isEmpty,
              SecTrustCreateWithCertificates(certificates as CFArray, SecPolicyCreateBasicX509(), &trust) == errSecSuccess else { return nil }
        return trust
    }

    // MARK: 收发

    public func send(_ frame: ChannelFrame) async throws {
        let (kind, payload): (UInt8, Data) = switch frame {
        case .message(let data): (1, data)
        case .bytes(let data): (2, data)
        }
        guard payload.count <= (kind == 1 ? ChannelFrame.maxMessage : ChannelFrame.maxBytes) else { throw LinkError.malformed(String(localized: "单段过大")) }
        var packet = Data(capacity: 5 + payload.count)
        withUnsafeBytes(of: UInt32(payload.count).littleEndian) { packet.append(contentsOf: $0) }
        packet.append(kind)
        packet.append(payload)
        try await sendRaw(packet)
    }

    func sendRaw(_ packet: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: packet, completion: .contentProcessed { error in
                if error == nil { continuation.resume() } else { continuation.resume(throwing: self.failure) }
            })
        }
    }

    /// 对方正常关闭时返回 nil。
    public func receive() async throws -> ChannelFrame? {
        guard let header = try await read(exactly: 5) else { return nil }
        let count = Int(header.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) })
        let kind = header[header.startIndex + 4]
        guard (kind == 1 && count <= ChannelFrame.maxMessage) || (kind == 2 && count <= ChannelFrame.maxBytes) else {
            close()
            throw LinkError.malformed(String(localized: "段头 \(kind)/\(count)"))
        }
        guard count > 0 else { return kind == 1 ? .message(Data()) : .bytes(Data()) }
        guard let payload = try await read(exactly: count) else { throw LinkError.closed }
        return kind == 1 ? .message(payload) : .bytes(payload)
    }

    private func read(exactly count: Int) async throws -> Data? {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data?, Error>) in
                connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, isComplete, error in
                    if let data, data.count == count {
                        continuation.resume(returning: data)
                    } else if isComplete, error == nil, data?.isEmpty ?? true {
                        continuation.resume(returning: nil)
                    } else {
                        // 被拒的消息和连接状态变化谁先到不一定，两处都要认得出来。
                        continuation.resume(throwing: error?.isRefusal == true ? Self.refusal : self.failure)
                    }
                }
            }
        } onCancel: {
            close()
        }
    }

    private var failure: LinkError { state.withLock { $0.failure } ?? .closed }
    private static let refusal = LinkError.refused(String(localized: "没有配对，或者那台 Mac 取消了配对"))

    public func send<Message: Encodable>(json message: Message) async throws {
        try await send(.message(JSONEncoder().encode(message)))
    }

    public func receive<Message: Decodable>(json type: Message.Type) async throws -> Message? {
        switch try await receive() {
        case nil: return nil
        case .bytes: throw LinkError.malformed(String(localized: "预期消息，收到数据"))
        case .message(let data):
            do { return try JSONDecoder().decode(type, from: data) } catch { throw LinkError.malformed("\(type)") }
        }
    }
}

extension SecureChannel {
    /// 主控端连接已配对的被控端。只接受 `host` 的证书。
    public static func connect(to endpoint: NWEndpoint, as identity: ConnectionIdentity, host: PairedPeer, timeout: Duration = .seconds(5),
                               background: Bool = false) async throws -> SecureChannel {
        let trusted = try PeerStore(url: nil)
        try trusted.add(host)
        let parameters = parameters(identity: identity, protocolName: LinkPorts.sessionProtocol, background: background) { trusted.peer(presenting: $0) != nil }
        return try await dial(endpoint, using: parameters, timeout: timeout)
    }

    /// 连上并等被控端点头。
    ///
    /// TLS 1.3 里客户端先完成握手，服务端随后才检查客户端证书，所以 `ready` 不代表对方接受了我们。
    static func dial(_ endpoint: NWEndpoint, using parameters: NWParameters, timeout: Duration = .seconds(5)) async throws -> SecureChannel {
        let channel = SecureChannel(connection: NWConnection(to: endpoint, using: parameters))
        let deadline = Task {
            try await Task.sleep(for: timeout)
            channel.close(with: .timedOut)
        }
        defer { deadline.cancel() }
        // 客户端在自己这边握手失败，说明是我们不认对方的证书。对方不认我们要等握手完成以后才知道。
        do { try await channel.open(timeout: timeout) } catch LinkError.refused { throw LinkError.wrongDevice }
        // 被拒时这里会抛 `refused`。没等到点头连接就没了，只是线路断了或对方正在重启，再连一次就好。
        guard try await channel.receive() == admission else { throw LinkError.closed }
        return channel
    }

    /// 被控端验证通过后先发的一段空消息。
    package static let admission = ChannelFrame.message(Data())

    package static func parameters(identity: ConnectionIdentity, protocolName: String, background: Bool = false, accepts: @escaping @Sendable (SecTrust) -> Bool) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        sec_protocol_options_set_local_identity(options, identity.value)
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv13)
        sec_protocol_options_add_tls_application_protocol(options, protocolName)
        sec_protocol_options_set_tls_server_name(options, "peacedesk")
        sec_protocol_options_set_peer_authentication_required(options, true)
        // 恢复旧会话会跳过证书检查，刚撤销的设备就还能连上。
        sec_protocol_options_set_tls_resumption_enabled(options, false)
        sec_protocol_options_set_tls_tickets_enabled(options, false)
        sec_protocol_options_set_verify_block(options, { _, trust, complete in
            complete(accepts(sec_trust_copy_ref(trust).takeRetainedValue()))
        }, DispatchQueue(label: "peacedesk.verify", qos: .userInitiated))

        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 5
        tcp.keepaliveInterval = 2
        tcp.keepaliveCount = 3
        tcp.connectionTimeout = 5
        let parameters = NWParameters(tls: tls, tcp: tcp)
        // 系统设置里的代理到不了局域网和私有网络，画面走的 UDP 也过不去。
        parameters.preferNoProxies = true
        // 文件传输用后台等级，系统会在链路繁忙时主动退让，不挤占画面。
        parameters.serviceClass = background ? .background : .responsiveData
        return parameters
    }
}

extension PeerStore {
    /// 握手通过后，再确认一次是哪台设备。
    public func peer(on channel: SecureChannel) -> PairedPeer? { channel.peerTrust.flatMap(peer(presenting:)) }
}

private extension NWError {
    /// 对方没打招呼就断开也算在 TLS 错误里，但那只是线路断了，谁也没拒绝谁。
    var isRefusal: Bool { if case .tls(let code) = self { code != errSSLClosedNoNotify } else { false } }
}

extension NWEndpoint {
    package var hostText: String? {
        guard case .hostPort(let host, _) = self else { return nil }
        return switch host {
        // 链路本地地址后面带着网卡名，例如 fe80::1%en0，要保留才能再连。
        case .ipv4(let address): "\(address)"
        case .ipv6(let address): address.asIPv4.map { "\($0)" } ?? "\(address)"
        case .name(let name, _): name
        @unknown default: nil
        }
    }
}

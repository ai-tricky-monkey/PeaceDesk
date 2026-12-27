import Foundation
import Security
import Synchronization

/// 配对过的一台设备。
public struct PairedPeer: Codable, Equatable, Sendable, Identifiable {
    public var id: DeviceID
    public var name: String
    public var certificate: Data
    public var pairedAt: Date

    public init(id: DeviceID, name: String, certificate: Data, pairedAt: Date = .now) {
        self.id = id
        self.name = name
        self.certificate = certificate
        self.pairedAt = pairedAt
    }
}

/// 配对名单。握手时只认名单里的根证书签发的连接证书。
public final class PeerStore: Sendable {
    private let url: URL?
    private let peers: Mutex<[PairedPeer]>

    /// - Parameter url: 传 nil 时只放在内存里，给测试用。
    public init(url: URL?) throws {
        self.url = url
        var loaded: [PairedPeer] = []
        if let url, let data = try PrivateFile.read(from: url) { loaded = try JSONDecoder().decode([PairedPeer].self, from: data) }
        peers = Mutex(loaded)
    }

    public var all: [PairedPeer] { peers.withLock { $0 } }

    public func add(_ peer: PairedPeer) throws {
        try change { list in
            list.removeAll { $0.id == peer.id }
            list.append(peer)
        }
    }

    /// 立即生效：不缓存 TLS 会话，被移除的设备下一次连接就会在握手阶段被拒。
    public func remove(_ id: DeviceID) throws { try change { $0.removeAll { $0.id == id } } }

    public func rename(_ id: DeviceID, to name: String) throws {
        try change { list in
            for index in list.indices where list[index].id == id { list[index].name = name }
        }
    }

    /// 找出这张连接证书是哪台已配对设备签发的。
    package func peer(presenting trust: SecTrust) -> PairedPeer? {
        all.first { peer in
            guard let root = SecCertificateCreateWithData(nil, peer.certificate as CFData) else { return false }
            SecTrustSetPolicies(trust, SecPolicyCreateBasicX509())
            SecTrustSetAnchorCertificates(trust, [root] as CFArray)
            SecTrustSetAnchorCertificatesOnly(trust, true)
            // 证书都是自己签的，联网查吊销只会拖慢握手。
            SecTrustSetNetworkFetchAllowed(trust, false)
            return SecTrustEvaluateWithError(trust, nil)
        }
    }

    private func change(_ body: (inout [PairedPeer]) -> Void) throws {
        try peers.withLock { list in
            var updated = list
            body(&updated)
            if let url {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                try PrivateFile.write(encoder.encode(updated), to: url)
            }
            list = updated
        }
    }
}

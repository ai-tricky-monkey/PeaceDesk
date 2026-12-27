import PeaceDeskCore
import PeaceDeskLink
import Foundation

/// 主控端记着的被控机，存成一个只有本用户能读的文件。
public final class HostBook {
    private let url: URL?
    public private(set) var hosts: [SavedHost]

    static func file(in folder: URL) -> URL { folder.appending(path: "hosts.json") }

    /// - Parameter url: 传 nil 时只放在内存里，给测试用。
    public init(url: URL?) throws {
        self.url = url
        hosts = if let url, let data = try PrivateFile.read(from: url) { try JSONDecoder().decode([SavedHost].self, from: data) } else { [] }
    }

    public subscript(id: DeviceID) -> SavedHost? { hosts.first { $0.id == id } }

    /// 重新配对过的保留原来的地址和设置。
    public func add(_ peer: PairedPeer, address: String) throws {
        try change { hosts in
            var host = hosts.first { $0.id == peer.id } ?? SavedHost(peer: peer)
            (host.peer, host.needsPairing) = (peer, nil)
            if !host.addresses.contains(address) { host.addresses.append(address) }
            hosts.removeAll { $0.id == peer.id }
            hosts.append(host)
        }
    }

    public func update(_ id: DeviceID, _ body: (inout SavedHost) -> Void) throws {
        try change { hosts in
            for index in hosts.indices where hosts[index].id == id { body(&hosts[index]) }
        }
    }

    public func remove(_ id: DeviceID) throws { try change { $0.removeAll { $0.id == id } } }

    private func change(_ body: (inout [SavedHost]) -> Void) throws {
        var updated = hosts
        body(&updated)
        guard updated != hosts else { return }
        if let url {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try PrivateFile.write(encoder.encode(updated), to: url)
        }
        hosts = updated
    }
}

import PeaceDeskLink
import Foundation
import Network

/// 在局域网里找正在运行的被控端。
final class NearbyHostBrowser: Sendable {
    struct Found: Equatable, Sendable {
        var host: NearbyHost
        var endpoint: NWEndpoint
        /// 它报出来的 `.local` 名字。配对用的是另一个端口，`endpoint` 用不上。
        var address: String?
    }

    private let browser = NWBrowser(for: .bonjourWithTXTRecord(type: LinkPorts.nearbyService, domain: nil), using: NWParameters())

    /// - Parameter onDenied: 没有「本地网络」授权时为 true，给了以后变回 false。
    func start(onChange: @escaping @Sendable ([Found]) -> Void, onDenied: @escaping @Sendable (Bool) -> Void) {
        browser.browseResultsChangedHandler = { results, _ in onChange(results.compactMap(Found.init).sorted { $0.host.name < $1.host.name }) }
        browser.stateUpdateHandler = { state in
            switch state {
            case .ready: onDenied(false)
            // 没有授权时系统给的是这个 DNS 错误。
            case .waiting(.dns(let code)), .failed(.dns(let code)): onDenied(code == DNSServiceErrorType(kDNSServiceErr_PolicyDenied))
            default: break
            }
        }
        browser.start(queue: DispatchQueue(label: "peacedesk.browser", qos: .utility))
    }

    func stop() { browser.cancel() }
}

extension NearbyHostBrowser.Found {
    fileprivate init?(_ result: NWBrowser.Result) {
        guard case .bonjour(let record) = result.metadata else { return nil }
        self.init(endpoint: result.endpoint, record: record)
    }

    /// 广播谁都能发，写得不对的一律不认。
    init?(endpoint: NWEndpoint, record: NWTXTRecord) {
        guard case .service(let name, _, _, _) = endpoint, let id = record["id"].flatMap(DeviceID.init(broadcast:)) else { return nil }
        let localName = record["host"].flatMap { $0.contains(".") ? nil : HostAddress($0 + ".local") }
        self.init(host: NearbyHost(id: id, name: name), endpoint: endpoint, address: localName?.host)
    }
}

import PeaceDeskCore
import PeaceDeskLink
import Foundation

/// 那台 Mac 上的一个端口，在这台 Mac 上用 localhost 打开。
public struct PortMapping: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    /// 服务在它局域网里别的设备上时，那台设备的地址。就在它自己身上时是 nil。
    public var address: String?
    public var port: UInt16
    /// 想用这台 Mac 的哪个端口。被别的应用占着时会临时换一个，不改这里。
    public var localPort: UInt16
    public var isOn: Bool

    public init(id: UUID = UUID(), address: String? = nil, port: UInt16, localPort: UInt16, isOn: Bool = true) {
        self.id = id
        self.address = address
        self.port = port
        self.localPort = localPort
        self.isOn = isOn
    }

    /// 本机用同一个端口最好记。1024 以下的只有系统能用，加上 8000：80 就是 8080，443 就是 8443。
    static func usualLocalPort(for port: UInt16) -> UInt16 { port < 1_024 ? port + 8_000 : port }
}

/// 正在填、还没加进去的一条。
struct PortDraft: Equatable {
    enum Reading: Equatable {
        /// 还没填端口。
        case unfinished
        case problem(String)
        case ready(PortMapping)
    }

    var port = ""
    /// 空着就是那台 Mac 自己。
    var address = ""
    /// 空着就用同一个端口。
    var localPort = ""

    /// - Parameter others: 已经加进去的。
    func read(besides others: [PortMapping]) -> Reading {
        let (port, address, localPort) = (Self.typed(port), Self.typed(address), Self.typed(localPort))
        if port.isEmpty { return .unfinished }
        guard let number = Self.number(port, from: 1) else { return .problem(String(localized: "端口是 1 到 65535 的数字")) }
        var target: String?
        if !address.isEmpty {
            // 链路本地地址里的网卡编号是这台 Mac 的，到那边就不对了。
            guard let read = HostAddress(address), read.port == nil, !read.isLinkLocal else { return .problem(String(localized: "地址只填 IP，或者像 nas.local 这样的名字")) }
            target = ["localhost", "127.0.0.1", "::1"].contains(read.host.lowercased()) ? nil : read.host
        }
        if others.contains(where: { $0.address == target && $0.port == number }) { return .problem(String(localized: "这个端口已经加过了")) }
        let used = Set(others.map(\.localPort))
        if !localPort.isEmpty {
            guard let wanted = Self.number(localPort, from: 1_024) else { return .problem(String(localized: "这台 Mac 的端口是 1024 到 65535 的数字")) }
            guard !used.contains(wanted) else { return .problem(String(localized: "localhost:\(wanted) 已经给了别的一条")) }
            return .ready(PortMapping(address: target, port: number, localPort: wanted))
        }
        // 两台设备上的同一个端口，后加的往后挪。
        let usual = PortMapping.usualLocalPort(for: number)
        return .ready(PortMapping(address: target, port: number, localPort: (usual...UInt16.max).first { !used.contains($0) } ?? usual))
    }

    /// 用中文输入法时，数字和点可能是全角的。
    private static func typed(_ text: String) -> String {
        (text.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? text).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func number(_ text: String, from least: UInt16) -> UInt16? {
        guard text.utf8.allSatisfy({ (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }), let number = UInt16(text), number >= least else { return nil }
        return number
    }
}

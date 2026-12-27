@testable import PeaceDeskLink
import Network
import XCTest

final class LocalNetworkTests: XCTestCase {
    private let interfaces: [LocalNetwork.Interface] = [
        .init(name: "lo0", address: [127, 0, 0, 1], mask: [255, 0, 0, 0], isTunnel: false, isLoopback: true),
        .init(name: "utun4", address: [100, 90, 1, 2], mask: [255, 192, 0, 0], isTunnel: true, isLoopback: false),
        .init(name: "en0", address: [192, 168, 1, 20], mask: [255, 255, 255, 0], isTunnel: false, isLoopback: false),
        .init(name: "en7", address: [169, 254, 3, 4], mask: [255, 255, 0, 0], isTunnel: false, isLoopback: false),
        .init(name: "en1", address: [8, 8, 4, 4], mask: [255, 255, 255, 0], isTunnel: false, isLoopback: false)
    ]

    func testOnlyTheSameSubnetCountsAsLocal() {
        XCTAssertTrue(LocalNetwork.contains([192, 168, 1, 77], in: interfaces))
        XCTAssertFalse(LocalNetwork.contains([192, 168, 2, 77], in: interfaces))
        XCTAssertFalse(LocalNetwork.contains([100, 90, 1, 3], in: interfaces), "经过隧道的不算局域网")
        XCTAssertFalse(LocalNetwork.contains(Array(repeating: 0, count: 16), in: interfaces))
    }

    func testAddressesToTypeInPutTheLocalNetworkFirstAndSkipUselessOnes() {
        XCTAssertEqual(LocalNetwork.addresses(of: interfaces), ["192.168.1.20", "100.90.1.2"])
    }

    /// 主控端会一直记着这些，出了家门就照着拨，所以只能是从外面真的到得了的。
    func testOnlyThePrivateNetworkIsWorthRemembering() {
        XCTAssertEqual(LocalNetwork.privateNetworkAddresses(of: interfaces), ["100.90.1.2"])
        func addresses(_ address: [UInt8], isTunnel: Bool) -> [String] {
            LocalNetwork.privateNetworkAddresses(of: [.init(name: "x", address: address, mask: [255, 255, 255, 255], isTunnel: isTunnel, isLoopback: false)])
        }
        XCTAssertEqual(addresses([10, 8, 0, 2], isTunnel: true), [], "公司或商用的 VPN")
        XCTAssertEqual(addresses([100, 64, 0, 9], isTunnel: false), [], "运营商给路由器的地址")
        XCTAssertEqual(addresses([100, 128, 0, 9], isTunnel: true), [], "不在 100.64/10 里")
    }

    /// 问系统准不准用局域网时，要朝一个真的在局域网里、又不是自己的地址开连接。
    func testTheNeighbourIsOnTheLocalNetwork() {
        XCTAssertEqual(LocalNetwork.neighbour(in: interfaces), [192, 168, 1, 1])
        func neighbour(_ address: [UInt8], _ mask: [UInt8]) -> [UInt8]? {
            LocalNetwork.neighbour(in: [.init(name: "en0", address: address, mask: mask, isTunnel: false, isLoopback: false)])
        }
        XCTAssertEqual(neighbour([192, 168, 1, 1], [255, 255, 255, 0]), [192, 168, 1, 2], "自己就是第一个地址时换下一个")
        XCTAssertEqual(neighbour([10, 0, 5, 130], [255, 255, 255, 252]), [10, 0, 5, 129])
        XCTAssertNil(neighbour([10, 0, 5, 130], [255, 255, 255, 254]), "网段里没有别的地址")
        XCTAssertNil(LocalNetwork.neighbour(in: interfaces.filter { !["en0", "en7"].contains($0.name) }), "只有隧道和公网时查不了")
    }

    /// 两台 Mac 用一根网线或雷雳线直连，中间没有路由器，只有系统自动分配的地址。
    func testADirectCableIsANetworkToo() {
        let cable = interfaces.filter { ["lo0", "en7"].contains($0.name) }
        XCTAssertEqual(LocalNetwork.addresses(of: cable), ["169.254.3.4"])
        XCTAssertEqual(LocalNetwork.neighbour(in: cable), [169, 254, 0, 1])
        XCTAssertTrue(LocalNetwork.contains([169, 254, 200, 1], in: cable))
    }

    /// 每块网卡都有 fe80:: 这一段。只看地址的话，隧道那头的设备会算成就在旁边，默认的画质和码率都按局域网来。
    func testALinkLocalAddressCountsOnlyOnItsOwnInterface() throws {
        let prefix: [UInt8] = [0xFE, 0x80, 0, 0, 0, 0, 0, 0], mask = [UInt8](repeating: 0xFF, count: 8) + [UInt8](repeating: 0, count: 8)
        func interface(_ name: String, _ index: UInt32, isTunnel: Bool) -> LocalNetwork.Interface {
            .init(name: name, address: prefix + [0, 0, 0, 0, 0, 0, 0, UInt8(index)], mask: mask, isTunnel: isTunnel, isLoopback: false, index: index)
        }
        let both = [interface("en0", 14, isTunnel: false), interface("utun4", 22, isTunnel: true)], other = prefix + [0, 0, 0, 0, 0, 0, 1, 1]
        XCTAssertTrue(LocalNetwork.contains(other, on: 14, in: both))
        XCTAssertFalse(LocalNetwork.contains(other, on: 22, in: both))
        XCTAssertTrue(LocalNetwork.contains(other, in: both), "没写网卡就无从分辨，照旧")

        // 真的网卡：每台 Mac 都有几条系统自己的隧道。
        XCTAssertTrue(LocalNetwork.contains(try XCTUnwrap(SocketAddress(host: "fe80::1234%lo0", port: 1))))
        for tunnel in (0..<16).map({ "utun\($0)" }) where if_nametoindex(tunnel) != 0 {
            XCTAssertFalse(LocalNetwork.contains(try XCTUnwrap(SocketAddress(host: NWEndpoint.Host("fe80::1234%\(tunnel)"), port: 1))), tunnel)
        }
    }

    /// 家里有公网 IPv6 时，坐在旁边的那台连过来用的也可能是公网地址。原来一律当成从互联网来的拒掉，人只看到「连不上」。
    func testANeighbourWithAPublicAddressIsLetIn() throws {
        let home: [UInt8] = [0x20, 0x01, 0x0D, 0xB8, 0, 1, 0, 2], mask = [UInt8](repeating: 0xFF, count: 8) + [UInt8](repeating: 0, count: 8)
        let en0 = LocalNetwork.Interface(name: "en0", address: home + [0, 0, 0, 0, 0, 0, 0, 1], mask: mask, isTunnel: false, isLoopback: false, index: 14)
        func isLetIn(_ text: String, _ interfaces: [LocalNetwork.Interface]) throws -> Bool {
            LocalNetwork.accepts(try XCTUnwrap(SocketAddress(host: NWEndpoint.Host(text), port: 1)), in: interfaces)
        }
        XCTAssertTrue(try isLetIn("2001:db8:1:2::77", [en0]))
        XCTAssertFalse(try isLetIn("2001:db8:1:3::77", [en0]), "别人家的")
        XCTAssertFalse(try isLetIn("2001:db8:1:2::77", []))
        XCTAssertTrue(try isLetIn("192.168.1.5", []))
        XCTAssertTrue(try isLetIn("100.64.0.9", []))
        XCTAssertFalse(try isLetIn("203.0.113.9", [en0]))
    }

    func testThisMacReachesItself() throws {
        XCTAssertTrue(LocalNetwork.contains(try XCTUnwrap(SocketAddress(host: "127.0.0.1", port: 1))))
        XCTAssertTrue(LocalNetwork.contains(try XCTUnwrap(SocketAddress(host: "::1", port: 1))))
        XCTAssertFalse(LocalNetwork.contains(try XCTUnwrap(SocketAddress(host: "203.0.113.9", port: 1))))
    }
}

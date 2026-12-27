@testable import PeaceDeskControlKit
import PeaceDeskCore
@testable import PeaceDeskLink
import PeaceDeskListener
import Foundation
import Network
import Synchronization
import XCTest

final class ConnectionTests: XCTestCase {
    // MARK: 拨号

    private func candidate(_ name: String, isNearby: Bool = false) -> HostDialer.Candidate { .init(endpoint: HostAddress(name)!.endpoint(defaultPort: 7_790), isNearby: isNearby) }

    /// 每个地址用多少毫秒，得到什么结果。返回赢的那个，以及哪些通道最后还开着。
    /// 机器忙时睡几十毫秒会变成一百多，所以要分先后的地方都差着几秒。
    private func race(_ plan: [String: (delay: Int, error: LinkError?)], _ candidates: [HostDialer.Candidate], headStart: Duration = .milliseconds(80)) async throws -> (winner: String, open: [String]) {
        let channels = Mutex<[String: SecureChannel]>([:])
        let dialer = HostDialer(nearbyHeadStart: headStart) { endpoint in
            guard case .hostPort(let host, _) = endpoint, let step = plan["\(host)"] else { throw LinkError.closed }
            try await Task.sleep(for: .milliseconds(step.delay))
            if let error = step.error { throw error }
            let channel = SecureChannel(connection: NWConnection(to: endpoint, using: .tcp))
            channels.withLock { $0["\(host)"] = channel }
            return channel
        }
        let winner = try await dialer.connect(to: candidates)
        let all = channels.withLock { $0 }
        return (all.first { $0.value === winner }!.key, all.filter { !$0.value.isClosed }.map(\.key).sorted())
    }

    func testTheFirstAddressThatAnswersWins() async throws {
        let result = try await race(["a": (5_000, nil), "b": (20, nil), "c": (5, .closed)], [candidate("a"), candidate("b"), candidate("c")])
        XCTAssertEqual(result.winner, "b")
        XCTAssertEqual(result.open, ["b"], "多余的连接要关掉")
    }

    func testTheLocalNetworkWinsWhenItIsOnlySlightlySlower() async throws {
        let slightly = try await race(["vpn": (1, nil), "lan": (50, nil)], [candidate("vpn"), candidate("lan", isNearby: true)], headStart: .seconds(5))
        XCTAssertEqual(slightly.winner, "lan")
        XCTAssertEqual(slightly.open, ["lan"])
        let tooSlow = try await race(["vpn": (10, nil), "lan": (5_000, nil)], [candidate("vpn"), candidate("lan", isNearby: true)])
        XCTAssertEqual(tooSlow.winner, "vpn")
        let gone = try await race(["vpn": (10, nil), "lan": (30, .timedOut)], [candidate("vpn"), candidate("lan", isNearby: true)], headStart: .seconds(5))
        XCTAssertEqual(gone.winner, "vpn")
    }

    func testWhenNothingAnswersTheMostUsefulReasonIsGiven() async {
        func reason(_ plan: [String: (delay: Int, error: LinkError?)]) async -> LinkError? {
            do { _ = try await race(plan, plan.keys.sorted().map { candidate($0) }) } catch { return error as? LinkError }
            return nil
        }
        let unpaired = await reason(["a": (1, .timedOut), "b": (5, .refused("x"))])
        XCTAssertEqual(unpaired, .refused("x"))
        let stranger = await reason(["a": (1, .timedOut), "b": (5, .wrongDevice)])
        XCTAssertEqual(stranger, .wrongDevice)
        let closed = await reason(["a": (1, .timedOut), "b": (5, .notListening)])
        XCTAssertEqual(closed, .notListening, "那台 Mac 开着，比「没有回音」说得清楚")
        let none = await reason([:])
        XCTAssertEqual(none, .closed)
    }

    /// 家里的地址在别处可能是别人的机器。查为什么连不上时，要知道是哪几个。
    func testWhenNothingAnswersEveryAddressSaysWhy() async {
        let told = Mutex<[NWEndpoint: LinkError]>([:]), stranger = candidate("a"), closed = candidate("b")
        let dialer = HostDialer(dial: { throw $0 == stranger.endpoint ? LinkError.wrongDevice : .notListening }, onFailure: { failures in told.withLock { $0 = failures } })
        do {
            _ = try await dialer.connect(to: [stranger, closed])
            XCTFail("一个都没连上")
        } catch {}
        XCTAssertEqual(told.withLock { $0 }, [stranger.endpoint: .wrongDevice, closed.endpoint: .notListening])
    }

    func testTypedAddresses() {
        for (text, host, port) in [(" 192.168.1.5 ", "192.168.1.5", UInt16?.none), ("192.168.1.5:7000", "192.168.1.5", 7_000), ("mini.local", "mini.local", nil), ("mini.local:22", "mini.local", 22),
                                   ("fd7a::1", "fd7a::1", nil), ("[fd7a::1]", "fd7a::1", nil), ("[fd7a::1]:7000", "fd7a::1", 7_000), ("fe80::1%en0", "fe80::1%en0", nil)] {
            let address = HostAddress(text)
            XCTAssertEqual(address?.host, host, text)
            XCTAssertEqual(address?.port, port, text)
            XCTAssertEqual(address?.endpoint(defaultPort: 7_790), .hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port ?? 7_790)!), text)
        }
        for text in ["", "  ", "a b", "http://a", "1.2.3", "256.0.0.1", "mini.local:0", "mini.local:70000", "[fd7a::1", "-oProxyCommand=x", "书房"] { XCTAssertNil(HostAddress(text), text) }
    }

    // MARK: 它自己说的地址

    private func savedHost(addresses: [String] = [], last: String? = nil) throws -> SavedHost {
        let identity = try DeviceIdentity.temporary()
        var host = SavedHost(peer: PairedPeer(id: identity.id, name: "书房", certificate: identity.certificate))
        (host.addresses, host.lastAddress) = (addresses, last)
        return host
    }

    /// 这些字来自另一台 Mac，写了什么、写了多少都不一定。局域网地址到了别处是别人的机器，也不能自动记。
    func testOnlyPrivateNetworkAddressesAreLearned() throws {
        var host = try savedHost(addresses: ["192.0.2.5"])
        host.learnAddresses(nil)
        XCTAssertNil(host.learnedAddresses, "旧版不说")
        host.learnAddresses(["100.64.0.9", "192.168.1.5", "10.0.0.5", "203.0.113.5", "mini.example.net", "100.64.0.9:22", "100.128.0.1", "100.64.0.9", "x;id", "", "fd7a::9"])
        XCTAssertEqual(host.learnedAddresses, ["100.64.0.9", "fd7a::9"])
        host.learnAddresses(nil)
        XCTAssertEqual(host.learnedAddresses, ["100.64.0.9", "fd7a::9"], "换回旧版以后，原来知道的还能用")
        host.learnAddresses(["100.64.0.10"])
        XCTAssertEqual(host.learnedAddresses, ["100.64.0.10"], "整组替换，旧的不留")
        host.learnAddresses((1...200).map { "100.64.1.\($0)" })
        XCTAssertEqual(host.learnedAddresses?.count, 8)
        host.learnAddresses(["100.64.0.10"])
        for none in [[], ["192.168.1.5"]] {
            host.learnAddresses(none)
            XCTAssertEqual(host.learnedAddresses, ["100.64.0.10"], "刚开机，私有网络还没连上。忘掉的话，出了门就找不到它")
        }
        XCTAssertEqual(host.addresses, ["192.0.2.5"], "手填的不动")
    }

    func testLearnedAddressesAreUsedLikeTypedOnes() throws {
        var host = try savedHost(addresses: ["mini.local"], last: "192.0.2.10")
        host.learnAddresses(["100.64.0.9"])
        XCTAssertEqual(host.knownAddresses.map(\.host), ["192.0.2.10", "mini.local", "100.64.0.9"])
        XCTAssertEqual(host.systemAddresses(isAtHome: false), ["100.64.0.9", "192.0.2.10", "mini.local"], "多半在外面，先用私有网络的")
        XCTAssertEqual(host.systemAddress(isAtHome: true), "192.0.2.10")
        // 手填过一样的，不试两遍。
        host.addresses.append("100.64.0.9")
        XCTAssertEqual(host.systemAddresses(isAtHome: false).filter { $0 == "100.64.0.9" }.count, 1)
    }

    /// 以后协议变了，人在外面时先更新了这边，也不能被关在门外。
    func testAnOlderHostIsFollowedOnlyAsFarAsThisSideUnderstands() {
        let version = SpokenVersion(supported: 2...4)
        XCTAssertEqual(version.current, 4)
        for host in [1, 4, 5, .max, -1] { XCTAssertFalse(version.follow(host), "\(host)") }
        XCTAssertTrue(version.follow(3))
        XCTAssertEqual(version.current, 3)
        XCTAssertFalse(version.follow(3) || version.follow(4), "只往旧里换，那边乱说也不会没完没了")
        version.startOver()
        XCTAssertEqual(version.current, 4, "那台 Mac 可能已经更新过了")
    }

    // MARK: 在局域网里找

    /// 被控机报出自己的 `.local` 名字，从列表里配对时用它。广播谁都能发，只认一段普通的主机名。
    func testNearbyHostsSayHowToReachThem() throws {
        let id = try DeviceIdentity.temporary().id, service = NWEndpoint.service(name: "书房 的 Mac", type: LinkPorts.nearbyService, domain: "local.", interface: nil)
        let found = NearbyHostBrowser.Found(endpoint: service, record: SecureListener.Advertisement(name: "书房 的 Mac", id: id, localName: "study-mac").record)
        XCTAssertEqual(found, .init(host: NearbyHost(id: id, name: "书房 的 Mac"), endpoint: service, address: "study-mac.local"))
        for localName in [nil, "", "evil.example.com", "a b", "-x", "x:22"] {
            let found = NearbyHostBrowser.Found(endpoint: service, record: SecureListener.Advertisement(name: "x", id: id, localName: localName).record)
            XCTAssertNotNil(found, "报错了名字也还能连，只是不能从列表里配对")
            XCTAssertNil(found?.address, localName ?? "没有报")
        }
        XCTAssertNil(NearbyHostBrowser.Found(endpoint: service, record: NWTXTRecord(["id": "不是编号"])))
    }

    // MARK: 连接证书

    func testManyConnectionsAskForTheFingerprintOnce() async throws {
        let device = try DeviceIdentity.temporary(), prompts = Atomic(0)
        let keeper = OwnerConfirmed.connection {
            prompts.add(1, ordering: .relaxed)
            try await Task.sleep(for: .milliseconds(30))
            return try device.issueConnectionIdentity(validFor: 3_600)
        }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<8 { group.addTask { _ = try await keeper.current() } }
            try await group.waitForAll()
        }
        _ = try await keeper.current()
        XCTAssertEqual(prompts.load(ordering: .relaxed), 1)
    }

    /// 没有人在的时候，先看看不打扰人行不行。看一眼不能弹框。
    func testLookingWhetherConfirmationIsNeededNeverPrompts() async throws {
        let device = try DeviceIdentity.temporary(), prompts = Atomic(0)
        let keeper = OwnerConfirmed.connection {
            try device.issueConnectionIdentity(validFor: prompts.add(1, ordering: .relaxed).newValue == 1 ? 300 : 3_600)
        }
        let before = await keeper.ready
        XCTAssertNil(before)
        XCTAssertEqual(prompts.load(ordering: .relaxed), 0)
        _ = try await keeper.current()
        let expiring = await keeper.ready
        XCTAssertNil(expiring, "快过期的不算")
        _ = try await keeper.current()
        let ready = await keeper.ready
        XCTAssertNotNil(ready)
        XCTAssertEqual(prompts.load(ordering: .relaxed), 2)
    }

    func testACertificateAboutToExpireIsReplacedAndARefusalIsNotRemembered() async throws {
        let device = try DeviceIdentity.temporary(), prompts = Atomic(0)
        let keeper = OwnerConfirmed.connection {
            switch prompts.add(1, ordering: .relaxed).newValue {
            case 1: throw LinkError.identity("没按指纹")
            case 2: return try device.issueConnectionIdentity(validFor: 300)
            default: return try device.issueConnectionIdentity(validFor: 3_600)
            }
        }
        do {
            _ = try await keeper.current()
            XCTFail("本应抛错")
        } catch {}
        let short = try await keeper.current(), long = try await keeper.current(), same = try await keeper.current()
        XCTAssertLessThan(short.validUntil, long.validUntil)
        XCTAssertEqual(long.validUntil, same.validUntil)
    }

    /// 换了新 Mac，用迁移助理搬过来的。以前连，说找不到那台 Mac；重新配对，说连到一半断开了，怎么都出不来。
    func testAnIdentityFromAnotherMacIsReplaced() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "peacedesk-identity-\(UUID().uuidString)"), url = folder.appending(path: "identity")
        defer { try? FileManager.default.removeItem(at: folder) }
        func load() throws -> DeviceIdentity { try .loadOrReplace(at: url, requiresPresence: false) }
        let old = try load()
        XCTAssertEqual(try load().certificate, old.certificate, "好好的不换")
        var stored = try JSONDecoder().decode([String: Data].self, from: Data(contentsOf: url)), key = try XCTUnwrap(stored["key"])
        key[key.count - 10] ^= 0x5A
        stored["key"] = key
        try PrivateFile.write(JSONEncoder().encode(stored), to: url)
        let fresh = try load()
        XCTAssertNotEqual(fresh.id, old.id)
        XCTAssertNoThrow(try fresh.issueConnectionIdentity(validFor: 600))
        XCTAssertEqual(try load().certificate, fresh.certificate, "只换一次")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["identity"])
        try Data("{}".utf8).write(to: url)
        XCTAssertThrowsError(try load(), "读不出来的不换，可能还救得回来")
    }

    // MARK: 地址簿

    func testHostsSurviveARestartAndPairingAgainKeepsTheSettings() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "peacedesk-book-\(UUID().uuidString)"), url = folder.appending(path: "hosts.json")
        defer { try? FileManager.default.removeItem(at: folder) }
        let identity = try DeviceIdentity.temporary(), peer = PairedPeer(id: identity.id, name: "书房", certificate: identity.certificate, pairedAt: Date(timeIntervalSince1970: 1_000))
        let book = try HostBook(url: url)
        try book.add(peer, address: "192.168.1.5")
        try book.update(peer.id) {
            $0.request.quality = .economical
            $0.lastAddress = "192.168.1.5"
        }
        XCTAssertEqual(try HostBook(url: url).hosts, book.hosts)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int, 0o600)

        var again = peer
        again.name = "书房的 Mac"
        try book.add(again, address: "100.64.0.9")
        XCTAssertEqual(book[peer.id]?.name, "书房的 Mac")
        XCTAssertEqual(book[peer.id]?.addresses, ["192.168.1.5", "100.64.0.9"])
        XCTAssertEqual(book[peer.id]?.request.quality, .economical)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
        XCTAssertThrowsError(try HostBook(url: url), "读不出来不等于没有，当成空的会在下次保存时盖掉原来的")
        try book.remove(peer.id)
        XCTAssertTrue(try HostBook(url: url).hosts.isEmpty)
    }
}

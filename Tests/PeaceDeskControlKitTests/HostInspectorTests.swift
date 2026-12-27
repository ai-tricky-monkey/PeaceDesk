@testable import PeaceDeskControlKit
@testable import PeaceDeskLink
import Foundation
import Network
import Synchronization
import XCTest

/// 连不上的时候，从几个端口的回音看出为什么。真的去连的只有 127.0.0.1。
final class HostInspectorTests: XCTestCase {
    private static let port: UInt16 = 7_790

    /// 没写的一律没有回音。
    private func inspector(_ echoes: [String: HostInspector.Echo], isOffline: Bool = false, isOnPrivateNetwork: Bool = true) -> HostInspector {
        HostInspector(knock: { echoes["\($0)"] ?? .silent }, isOffline: { isOffline }, isOnPrivateNetwork: { isOnPrivateNetwork })
    }

    private func reason(_ echoes: [String: HostInspector.Echo], _ addresses: [String], nearby: [NearbyHostBrowser.Found] = [], isOffline: Bool = false, isOnPrivateNetwork: Bool = true,
                        strangers: [String] = []) async -> UnreachableReason? {
        await inspector(echoes, isOffline: isOffline, isOnPrivateNetwork: isOnPrivateNetwork)
            .reason(addresses.compactMap(HostAddress.init), nearby: nearby, sessionPort: Self.port, strangers: Set(strangers.compactMap(HostAddress.init).map { $0.endpoint(defaultPort: Self.port) }))
    }

    private func assert(_ reason: UnreachableReason?, is expected: UnreachableReason?, _ message: String, line: UInt = #line) { XCTAssertEqual(reason, expected, message, line: line) }

    // MARK: 为什么连不上

    func testEachPatternOfEchoesHasItsReason() async {
        let vpn = "100.64.0.9"
        assert(await reason([:], [vpn], isOffline: true), is: .offline, "这台 Mac 没有网络，别的都不用问")
        assert(await reason(["\(vpn):7790": .answers], [vpn]), is: nil, "有回音了")
        assert(await reason(["\(vpn):7790": .refused, "\(vpn):22": .answers], [vpn]), is: .hostNotRunning, "机器开着，没有程序在等")
        assert(await reason(["\(vpn):22": .answers], [vpn]), is: .portBlocked, "只有别的服务有回音")
        assert(await reason(["\(vpn):5900": .answers], [vpn]), is: .portBlocked, "只开了屏幕共享的也算")
        assert(await reason(["\(vpn):22": .refused], [vpn]), is: .portBlocked, "机器在应答，单单 PeaceDesk 的端口没有声音")
        assert(await reason([:], [vpn]), is: .silent, "哪个都没有回音")
        assert(await reason([:], []), is: .silent, "一个地址都不知道")
        assert(await reason(["\(vpn):7000": .answers], ["\(vpn):7000"]), is: nil, "手填了端口的，敲那个端口")
    }

    /// 地址都是在家里配对时记的。带着这台 Mac 出了门，又忘了打开私有网络，这时说「找不到那台 Mac」会让人以为是它坏了。
    func testMissingPrivateNetworkIsBlamedOnlyWhenNothingElseCouldWork() async {
        let away = false
        assert(await reason([:], ["100.64.0.9"], isOnPrivateNetwork: away), is: .noPrivateNetwork, "只有私有网络里的地址")
        assert(await reason([:], ["192.0.2.5", "study-mac.local", "100.64.0.9"], isOnPrivateNetwork: away), is: .noPrivateNetwork, "家里的地址在这儿到不了")
        assert(await reason(["192.0.2.5:7790": .refused, "192.0.2.5:22": .answers], ["192.0.2.5", "100.64.0.9"], isOnPrivateNetwork: away), is: .noPrivateNetwork, "出声的是这个网里别人的机器")
        assert(await reason([:], ["192.0.2.5"], isOnPrivateNetwork: away), is: .silent, "从来没有过私有网络地址，说不上")
        assert(await reason([:], ["127.0.0.1", "100.64.0.9"], isOnPrivateNetwork: away), is: .silent, "就在同一个网段里，和私有网络没关系")
        assert(await reason([:], ["mini.example.net"], isOnPrivateNetwork: away), is: .silent, "手填的域名不一定要私有网络")
        assert(await reason([:], ["mini.example.net", "100.64.0.9"], isOnPrivateNetwork: away), is: .noPrivateNetwork, "域名没有回音，还有一个地址要靠私有网络")
        assert(await reason(["mini.example.net:7790": .refused], ["mini.example.net", "100.64.0.9"], isOnPrivateNetwork: away), is: .hostNotRunning, "域名到得了")
        assert(await reason([:], ["100.64.0.9"]), is: .silent, "连着私有网络，是那台没有回音")
        assert(await reason(["study-mac.local:7790": .refused], ["100.64.0.9", "study-mac.local"], isOnPrivateNetwork: away), is: .hostNotRunning, "「.local」名字只在同一个局域网里解析得到，人就在家")
        assert(await reason(["127.0.0.1:7790": .refused], ["127.0.0.1", "100.64.0.9"], isOnPrivateNetwork: away), is: .hostNotRunning, "同一个网段，多半在家")
    }

    /// 咖啡馆的网段和家里一样时，看不出人在不在家。原因照说，还要提一句私有网络。
    func testBeingAwayWithoutThePrivateNetworkIsNoticed() {
        func mayNeedIt(_ addresses: [String], isOnPrivateNetwork: Bool = false) -> Bool {
            inspector([:], isOnPrivateNetwork: isOnPrivateNetwork).mayNeedPrivateNetwork(addresses.compactMap(HostAddress.init), nearby: [])
        }
        XCTAssertTrue(mayNeedIt(["127.0.0.1", "100.64.0.9"]))
        XCTAssertFalse(mayNeedIt(["127.0.0.1", "100.64.0.9"], isOnPrivateNetwork: true), "已经连着了")
        XCTAssertFalse(mayNeedIt(["127.0.0.1", "mini.example.net"]), "从来没有过私有网络地址，说不上")
    }

    /// 在家配好对就出了门，一次都没连过。那台 Mac 好好的，只是不知道该往哪里找。
    func testNotKnowingItsPrivateAddressIsNotBlamedOnTheHost() async throws {
        assert(await reason([:], ["study-mac.local"]), is: .privateAddressUnknown, "只有家里的名字")
        assert(await reason([:], ["192.0.2.5", "study-mac.local"]), is: .privateAddressUnknown, "只有家里的地址")
        assert(await reason(["study-mac.local:7790": .refused], ["study-mac.local"]), is: .hostNotRunning, "有回音，就在家")
        assert(await reason([:], ["127.0.0.1"]), is: .silent, "在同一个网段里，多半在家")
        assert(await reason([:], ["study-mac.local", "mini.example.net"]), is: .silent, "手填的域名在外面也用得上")
        let id = try DeviceIdentity.temporary().id, nearby = NearbyHostBrowser.Found(host: NearbyHost(id: id, name: "书房"), endpoint: .service(name: "书房", type: LinkPorts.nearbyService, domain: "local.", interface: nil), address: nil)
        assert(await reason([:], ["study-mac.local"], nearby: [nearby]), is: .silent, "就在附近")
    }

    /// 别处的 Wi-Fi 可能和家里是同一个网段，那个地址上是别人的机器，它开没开、装没装 PeaceDesk 都说明不了什么。
    func testAnotherMachineAtAHomeAddressProvesNothing() async {
        assert(await reason(["192.0.2.5:7790": .answers], ["192.0.2.5", "100.64.0.9"], strangers: ["192.0.2.5"]), is: .silent, "上次拨过去就不是它")
        assert(await reason(["192.0.2.5:7790": .refused, "192.0.2.5:22": .answers], ["192.0.2.5", "100.64.0.9"]), is: .silent, "私有网络的地址只属于它，听它的")
        assert(await reason(["192.0.2.5:7790": .refused], ["192.0.2.5"]), is: .hostNotRunning, "只有这一个地址，多半在家")
    }

    /// 正在局域网里广播的，就算一个地址都没记也问得到。
    func testAHostNearbyIsAskedToo() async throws {
        let id = try DeviceIdentity.temporary().id, service = NWEndpoint.service(name: "书房", type: LinkPorts.nearbyService, domain: "local.", interface: nil)
        let nearby = NearbyHostBrowser.Found(host: NearbyHost(id: id, name: "书房"), endpoint: service, address: "study-mac.local")
        assert(await reason(["\(service)": .answers], [], nearby: [nearby]), is: nil, "有回音了")
        assert(await reason(["\(service)": .refused], [], nearby: [nearby], isOnPrivateNetwork: false), is: .hostNotRunning, "刚退出，广播还没消失")
        assert(await reason(["study-mac.local:22": .answers], ["100.64.0.9"], nearby: [nearby], isOnPrivateNetwork: false), is: .portBlocked, "它自己报的名字用来问别的服务")
        assert(await reason([:], ["100.64.0.9"], nearby: [nearby], isOnPrivateNetwork: false), is: .silent, "就在附近，不怪私有网络")
    }

    // MARK: 列表上的通不通

    func testReachOnlyKnocksOnPrivateNetworkAddresses() async {
        let knocked = Mutex<Set<String>>([]), addresses = ["192.0.2.5", "study-mac.local", "100.64.0.9", "100.64.0.10", "mini.example.net"].compactMap(HostAddress.init)
        func reach(_ echoes: [String: HostInspector.Echo], isOnPrivateNetwork: Bool = true) async -> HostReach {
            let inspector = HostInspector(knock: { endpoint in
                knocked.withLock { _ = $0.insert("\(endpoint)") }
                return echoes["\(endpoint)"] ?? .silent
            }, isOnPrivateNetwork: { isOnPrivateNetwork })
            return await inspector.reach(addresses, sessionPort: Self.port)
        }
        let answered = await reach(["100.64.0.10:7790": .answers, "100.64.0.9:7790": .refused])
        XCTAssertEqual(answered, .reachable, "有一个通就算通")
        XCTAssertEqual(knocked.withLock { $0 }, ["100.64.0.9:7790", "100.64.0.10:7790", "mini.example.net:7790"], "局域网的不在附近就是连不上，不用敲")
        let refused = await reach(["100.64.0.10:7790": .refused]), silent = await reach([:])
        XCTAssertEqual(refused, .hostNotRunning)
        XCTAssertEqual(silent, .silent)
        knocked.withLock { $0 = [] }
        _ = await reach([:], isOnPrivateNetwork: false)
        XCTAssertEqual(knocked.withLock { $0 }, ["mini.example.net:7790"], "没连私有网络，那些地址不会通，也不该把包发到别的网络上去")
    }

    // MARK: 真的去敲

    private func listenOnLoopback(backlog: Int32) throws -> (socket: Int32, address: SocketAddress) {
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertEqual(try XCTUnwrap(SocketAddress(host: "127.0.0.1", port: 0)).withSockaddr { Darwin.bind(listener, $0, $1) }, 0)
        XCTAssertEqual(listen(listener, backlog), 0)
        var address = sockaddr_storage(), size = socklen_t(MemoryLayout<sockaddr_storage>.size)
        withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = getsockname(listener, $0, &size) } }
        return (listener, SocketAddress(address))
    }

    private func endpoint(_ address: SocketAddress) throws -> NWEndpoint { .hostPort(host: "127.0.0.1", port: try XCTUnwrap(NWEndpoint.Port(rawValue: address.port))) }

    func testKnockingSaysNothingAndHangsUp() async throws {
        let (listener, address) = try listenOnLoopback(backlog: 8), target = try endpoint(address)
        let answered = await HostInspector.knock(on: target)
        XCTAssertEqual(answered, .answers)
        let connection = accept(listener, nil, nil)
        XCTAssertGreaterThanOrEqual(connection, 0)
        var timeout = timeval(tv_sec: 2, tv_usec: 0), byte: UInt8 = 0
        setsockopt(connection, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        // 收到的只有挂断：读到 0 是正常关闭，-1 而且不是超时是直接断开。
        let received = read(connection, &byte, 1), code = errno
        XCTAssertTrue(received == 0 || (received < 0 && code != EAGAIN), "收到 \(received)，错误 \(code)")
        close(connection)
        close(listener)
        let refused = await HostInspector.knock(on: target)
        XCTAssertEqual(refused, .refused, "那台 Mac 开着，没有程序在等")
    }

    /// 关着的机器和被防火墙挡住的端口都是一声不响。不设时限的话，一次要等一分多钟。
    func testSilenceEndsAtTheDeadline() async throws {
        // 排队的位置占满以后，系统不理会新来的连接。
        let (listener, address) = try listenOnLoopback(backlog: 1)
        let waiting = (0..<8).map { _ in
            let client = socket(AF_INET, SOCK_STREAM, 0)
            _ = fcntl(client, F_SETFL, O_NONBLOCK)
            _ = address.withSockaddr { Darwin.connect(client, $0, $1) }
            return client
        }
        defer { for descriptor in waiting + [listener] { close(descriptor) } }
        await pause(100)
        let start = ContinuousClock.now, echo = await HostInspector.knock(on: try endpoint(address), patience: .milliseconds(300))
        XCTAssertEqual(echo, .silent)
        XCTAssertGreaterThanOrEqual(ContinuousClock.now - start, .milliseconds(300))
    }

    /// 真的去问系统。它一直不回答的话，永远查不出原因。
    func testAskingWhetherThisMacIsOnlineGetsAnAnswer() async {
        let isAnswered = Atomic(false)
        Task {
            _ = await HostInspector().isOffline()
            isAnswered.store(true, ordering: .relaxed)
        }
        await expect("系统说了有没有网络") { isAnswered.load(ordering: .relaxed) }
    }

    // MARK: 隔一会儿看一次

    @MainActor func testLookingGoesOnUntilStopped() async {
        var looks = 0
        let watch = ReachWatch(every: .milliseconds(20)) { looks += 1 }
        watch.start()
        watch.start()
        await expect("一次接一次") { looks >= 3 }
        watch.stop()
        let last = looks
        await pause(100)
        XCTAssertEqual(looks, last)
        watch.start()
        await expect("又开始看") { looks > last }
        watch.stop()
    }

    /// 切换 Wi-Fi 时系统会接连通知好几次。正看着时来的合成一次，不能越积越多。
    @MainActor func testNetworkChangesWhileLookingAreAnsweredOnce() async {
        var looks = 0
        let isHeld = Atomic(true)
        let watch = ReachWatch(every: .seconds(3_600)) {
            looks += 1
            while isHeld.load(ordering: .relaxed) { await pause(5) }
        }
        watch.start()
        await expect("马上看第一次") { looks == 1 }
        for _ in 0..<5 { watch.networkChanged() }
        await pause(50)
        XCTAssertEqual(looks, 1, "不会同时看两次")
        isHeld.store(false, ordering: .relaxed)
        await expect("看完再看一次") { looks == 2 }
        await pause(50)
        XCTAssertEqual(looks, 2)
        watch.stop()
    }
}

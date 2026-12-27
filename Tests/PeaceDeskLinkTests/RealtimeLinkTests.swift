import PeaceDeskCore
import Network
import Synchronization
import XCTest
@testable import PeaceDeskLink
import PeaceDeskListener

final class RealtimeLinkTests: XCTestCase {
    private let secret = RealtimeLink.makeSecret()

    private func makePair() throws -> (host: RealtimeLink, controller: RealtimeLink, atHost: Inbox<RealtimeLink.Packet>, atController: Inbox<RealtimeLink.Packet>) {
        let host = try RealtimeLink.host(on: .loopback(0), secret: secret), controller = try RealtimeLink.controller(to: .loopback(host.localPort), secret: secret)
        let atHost = Inbox<RealtimeLink.Packet>(), atController = Inbox<RealtimeLink.Packet>()
        host.start { atHost.put($0) }
        controller.start { atController.put($0) }
        addTeardownBlock { host.close(); controller.close() }
        return (host, controller, atHost, atController)
    }

    func testHostSpeaksOnlyAfterHearingAnAuthenticatedPacket() async throws {
        let (host, controller, atHost, atController) = try makePair()
        XCTAssertFalse(host.send(.hello), "还不知道往哪发")
        controller.send(.hello)
        let packet = try await atHost.next()
        XCTAssertEqual(try RealtimeMessage(packet.payload), .hello)
        XCTAssertTrue(host.send(.inputAck(next: 3)))
        let reply = try await atController.next()
        XCTAssertEqual(try RealtimeMessage(reply.payload), .inputAck(next: 3))
    }

    /// 篡改、重放、换方向、别的会话：全部静默丢弃，也不能改变被控端的发送目标。
    func testForgedAndReplayedPacketsAreIgnored() async throws {
        let (host, _, atHost, _) = try makePair()
        let honest = RealtimeCipher(secret: secret, role: .controller)
        let raw = try RawSocket(to: host.localPort)
        let good = try honest.packet([1, 2, 3])
        var tampered = good
        tampered[14] ^= 1
        var renumbered = good
        renumbered[0] ^= 1
        raw.send(tampered)
        raw.send(renumbered)
        raw.send([UInt8](repeating: 0, count: 5))
        raw.send(try RealtimeCipher(secret: secret, role: .host).packet([1]))
        raw.send(try RealtimeCipher(secret: RealtimeLink.makeSecret(), role: .controller).packet([1]))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(host.hasPeer)
        raw.send(good)
        raw.send(good)
        let packet = try await atHost.next()
        XCTAssertEqual(Array(packet.payload), [1, 2, 3])
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(atHost.count, 0, "重放的那份不能再交上去")
        XCTAssertEqual(host.counters, .init(sent: 0, sendFailures: 0, received: 1, rejected: 6))
    }

    /// 发满一定个数后两端各自换下一把密钥，换钥前后乱序到达的包都要解得开。
    func testKeysAdvanceOnBothSidesWithoutNegotiation() throws {
        let sender = RealtimeCipher(secret: secret, role: .host, packetsPerKey: 10), receiver = RealtimeCipher(secret: secret, role: .controller, packetsPerKey: 10)
        var packets = try (0..<40 as Range<UInt8>).map { try sender.packet([$0]) }
        packets.swapAt(8, 12)
        packets.swapAt(29, 31)
        let opened = packets.compactMap { $0.withUnsafeBytes { receiver.open($0) }?.plaintext.first }
        XCTAssertEqual(opened.sorted(), Array(0..<40))
        let stale = RealtimeCipher(secret: secret, role: .controller, packetsPerKey: 1_000)
        XCTAssertEqual(packets.compactMap { $0.withUnsafeBytes { stale.open($0) } }.count, 10, "第二把起必须是新的密钥")
    }

    /// 主控端换了网络，被控端跟着新地址发；迟到的旧包不能把地址拉回去。
    func testHostFollowsTheControllerToANewAddress() async throws {
        let (host, _, atHost, _) = try makePair()
        let cipher = RealtimeCipher(secret: secret, role: .controller)
        let first = try cipher.packet([1]), late = try cipher.packet([2]), second = try cipher.packet([3])
        let old = try RawSocket(to: host.localPort), new = try RawSocket(to: host.localPort)
        old.send(first)
        _ = try await atHost.next()
        new.send(second)
        _ = try await atHost.next()
        old.send(late)
        _ = try await atHost.next()
        host.send([9])
        XCTAssertNotNil(new.receive())
        XCTAssertNil(old.receive())
    }

    /// 一个大关键帧按节奏发出，本机一个包都不能丢；重发的包要插队。
    func testPacedKeyFrameArrivesCompleteAndResendsGoFirst() async throws {
        let (host, controller, atHost, atController) = try makePair()
        controller.send(.hello)
        _ = try await atHost.next()
        let sender = PacedSender(link: host, bitsPerSecond: 200_000_000, burstBytes: 32_000)
        defer { sender.stop() }
        let bytes = (0..<600_000).map { UInt8(truncatingIfNeeded: $0 &* 31) }
        let burst = try XCTUnwrap(FramePacketizer.packetize(OutgoingFrame(epoch: 1, id: FrameID(0), isRecoveryPoint: true, isKeyFrame: true, capturedAt: 0, bytes: bytes), expectedLoss: 0))
        let sent = Inbox<UInt64>(), start = LinkClock.now()
        sender.enqueue(burst) { sent.put(LinkClock.now()) }
        XCTAssertGreaterThan(sender.backlogBytes, 0)
        let small = try XCTUnwrap(FramePacketizer.packetize(OutgoingFrame(epoch: 9, id: FrameID(0), isRecoveryPoint: true, isKeyFrame: true, capturedAt: 0, bytes: [1]), expectedLoss: 0))
        sender.resend(small, indices: [0])
        let elapsed = Double(try await sent.next() - start) / 1_000
        XCTAssertGreaterThan(elapsed, 18, "600 KB 在 200 Mbps 下要 24 ms 左右，扣掉起始突发")
        XCTAssertLessThan(elapsed, 60)
        var assembler = FrameAssembler(), frames: [AssembledFrame] = [], position: Int?
        for index in 0...burst.count {
            let packet = try await atController.next()
            packet.payload.withUnsafeBytes { raw in
                if raw[2] == 9 { position = index } else if case .frame(let frame)? = assembler.accept(raw, at: 0).first { frames.append(frame) }
            }
        }
        XCTAssertEqual(frames.first?.bytes, bytes)
        XCTAssertLessThan(try XCTUnwrap(position), burst.count / 2)
        XCTAssertEqual(sender.backlogBytes, 0)
    }

    /// 自动发现的 Mac 常常走 IPv6 链路本地地址，丢了网卡编号就绑不上。回环网卡上也有一个这样的地址。
    func testLinkLocalAddressesKeepTheirInterface() throws {
        let local = try XCTUnwrap(SocketAddress(host: NWEndpoint.Host("fe80::1%lo0"), port: 0))
        let host = try RealtimeLink.host(on: local, secret: secret)
        XCTAssertNotEqual(host.localPort, 0)
        host.close()
        let nowhere = try XCTUnwrap(SocketAddress(host: NWEndpoint.Host("fe80::1"), port: 0))
        XCTAssertThrowsError(try RealtimeLink.host(on: nowhere, secret: secret))
    }

    /// 重连和接管时，旧的刚关就开新的。套接字要等接收停下才真正关上，这时换个端口就糟了：防火墙和私有网络多半只放行这一个。
    func testTheNextSessionGetsTheSamePort() throws {
        let first = try RealtimeLink.host(on: .loopback(0), secret: secret), port = first.localPort
        first.close()
        for round in 1...200 {
            let link = try RealtimeLink.host(on: .loopback(port), secret: secret)
            XCTAssertEqual(link.localPort, port, "第 \(round) 次")
            link.start { _ in }
            link.close()
        }
    }

    /// 会话结束时按住的键都已经替它抬起，之后还往上交，迟到的按下就再也没有人来抬。对方要是发个不停，接收也停不下来，端口一直让不出去。
    func testNothingIsDeliveredOnceCloseHasReturned() throws {
        for round in 1...20 {
            let host = try RealtimeLink.host(on: .loopback(0), secret: secret), controller = try RealtimeLink.controller(to: .loopback(host.localPort), secret: secret)
            let heard = Atomic(0), late = Atomic(0), isClosed = Atomic(false), isOver = Atomic(false), senders = DispatchGroup()
            host.start { _ in
                heard.add(1, ordering: .relaxed)
                // 处理得慢一点，关闭的时候多半正交着一个包。
                usleep(20)
                if isClosed.load(ordering: .sequentiallyConsistent) { late.add(1, ordering: .relaxed) }
            }
            for _ in 0..<2 { DispatchQueue.global(qos: .userInteractive).async(group: senders) { while !isOver.load(ordering: .relaxed) { controller.send([1]) } } }
            let deadline = Date(timeIntervalSinceNow: 5)
            while heard.load(ordering: .relaxed) < 50, Date() < deadline { usleep(100) }
            host.close()
            isClosed.store(true, ordering: .sequentiallyConsistent)
            usleep(5_000)
            isOver.store(true, ordering: .relaxed)
            senders.wait()
            controller.close()
            XCTAssertGreaterThanOrEqual(heard.load(ordering: .relaxed), 50)
            XCTAssertEqual(late.load(ordering: .relaxed), 0, "第 \(round) 次")
        }
    }

    /// 处理函数里发现该结束了，会自己来关。这时不能等它自己处理完。
    func testTheHandlerMayCloseTheLinkItself() async throws {
        let host = try RealtimeLink.host(on: .loopback(0), secret: secret), controller = try RealtimeLink.controller(to: .loopback(host.localPort), secret: secret)
        let atHost = Inbox<RealtimeLink.Packet>()
        host.start { [weak host] packet in
            host?.close()
            atHost.put(packet)
        }
        for _ in 0..<10 { controller.send(.hello) }
        _ = try await atHost.next()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(atHost.count, 0, "关了之后不能再交")
        XCTAssertFalse(host.send(.hello))
        controller.close()
    }

    /// 描述符一关，同一个号码马上会给别的文件用。慢一步的发送不能写到它里面去。
    func testALateSendNeverGoesOutThroughSomebodyElsesSocket() throws {
        var strays = 0
        for _ in 0..<2_000 {
            let link = try RealtimeLink.controller(to: .loopback(9), secret: secret), isOver = Atomic(false), started = Atomic(0), senders = DispatchGroup()
            for _ in 0..<3 {
                DispatchQueue.global(qos: .userInteractive).async(group: senders) {
                    started.add(1, ordering: .relaxed)
                    while !isOver.load(ordering: .relaxed) { link.send([1]) }
                }
            }
            while started.load(ordering: .relaxed) < 3 { usleep(10) }
            link.close()
            // 刚开的套接字没有端口，有人从它发了东西，系统才会给它分一个。
            let next = socket(AF_INET, SOCK_DGRAM, 0)
            isOver.store(true, ordering: .relaxed)
            senders.wait()
            var address = sockaddr_in(), size = socklen_t(MemoryLayout<sockaddr_in>.size)
            withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = getsockname(next, $0, &size) } }
            if address.sin_port != 0 { strays += 1 }
            close(next)
        }
        XCTAssertEqual(strays, 0)
    }

    func testClosingTwiceAndSendingAfterCloseIsHarmless() throws {
        let link = try RealtimeLink.controller(to: .loopback(9), secret: secret)
        link.close()
        link.close()
        XCTAssertFalse(link.send(.hello))
        link.start { _ in }
    }

    func testReplayWindowAcceptsReorderingOnce() {
        var window = ReplayWindow(), order = Array(0..<5_000 as Range<UInt64>)
        // 在 100 个包的范围内打乱
        for start in stride(from: 0, to: order.count, by: 100) { order[start..<start + 100].shuffle() }
        for counter in order { XCTAssertTrue(window.accept(counter), "\(counter)") }
        for counter in order.suffix(1_000) { XCTAssertFalse(window.accept(counter)) }
        XCTAssertFalse(window.accept(0), "太旧")
        XCTAssertTrue(window.accept(1_000_000))
        XCTAssertFalse(window.accept(1_000_000 - ReplayWindow.span))
        XCTAssertTrue(window.accept(1_000_001 - ReplayWindow.span))
    }
}

private extension RealtimeCipher {
    func packet(_ payload: [UInt8]) throws -> [UInt8] {
        let sealed = try payload.withUnsafeBytes { try seal($0, sentAt: 0) }
        return sealed.header + sealed.box.ciphertext + sealed.box.tag
    }
}

extension SocketAddress {
    static func loopback(_ port: UInt16) -> SocketAddress { SocketAddress(host: "127.0.0.1", port: port)! }
}

private final class RawSocket {
    private let descriptor: Int32
    private let target: SocketAddress
    init(to port: UInt16) throws {
        descriptor = socket(AF_INET, SOCK_DGRAM, 0)
        target = .loopback(port)
        var timeout = timeval(tv_sec: 0, tv_usec: 300_000)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    }
    deinit { close(descriptor) }
    func send(_ bytes: [UInt8]) { _ = target.withSockaddr { sendto(descriptor, bytes, bytes.count, 0, $0, $1) } }
    func receive() -> [UInt8]? {
        var buffer = [UInt8](repeating: 0, count: 2_048)
        let count = recv(descriptor, &buffer, buffer.count, 0)
        return count > 0 ? Array(buffer[..<count]) : nil
    }
}

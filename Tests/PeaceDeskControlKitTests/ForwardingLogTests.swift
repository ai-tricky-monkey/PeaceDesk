import XCTest
@testable import PeaceDeskControlKit

/// ssh 的日志里怎么看出那边有没有服务。日志是系统自带的 ssh（OpenSSH_10.3p1）对着替身服务记下来的原样。
final class ForwardingLogTests: XCTestCase {
    private func arriving(_ port: Int, channel: Int, to target: String = "localhost port 3000") -> String {
        """
        debug1: channels.c:channel_post_port_listener():2031 (bin=/usr/bin/ssh, pid=40878): Connection to port \(port) forwarding to \(target) requested.\r
        debug1: channels.c:channel_new():559 (bin=/usr/bin/ssh, pid=40878): channel \(channel): new direct-tcpip [direct-tcpip] (inactive timeout: 0)\r

        """
    }

    private func confirmed(_ channel: Int) -> String {
        """
        debug2: channels.c:channel_input_open_confirmation():3671 (bin=/usr/bin/ssh, pid=40878): channel \(channel): callback start\r
        debug2: channels.c:channel_input_open_confirmation():3673 (bin=/usr/bin/ssh, pid=40878): channel \(channel): callback done\r
        debug2: channels.c:channel_input_open_confirmation():3677 (bin=/usr/bin/ssh, pid=40878): channel \(channel): open confirm rwindow 2097152 rmax 32768\r

        """
    }

    private func refused(_ channel: Int, _ reason: String = "connect failed: Connection refused") -> String { "channel \(channel): open failed: \(reason)\r\n" }

    /// 连上时的开头：给每个映射开一个听着的通道，再开运行命令的那个。
    private let opening = """
        debug1: channels.c:channel_new():559 (bin=/usr/bin/ssh, pid=40878): channel 0: new port-listener [port listener] (inactive timeout: 0)\r
        debug1: channels.c:channel_new():559 (bin=/usr/bin/ssh, pid=40878): channel 3: new session [client-session] (inactive timeout: 0)\r

        """

    // MARK: 有没有服务

    func testAConfirmedConnectionMeansAServiceIsListening() {
        var log = ForwardingLog()
        XCTAssertEqual(log.read((opening + confirmed(3)).utf8), [:], "运行命令的通道不是映射")
        XCTAssertEqual(log.read(arriving(23_401, channel: 4).utf8), [:], "有人连进来，还没有下文")
        XCTAssertEqual(log.read(confirmed(4).utf8), [23_401: .listening])
        XCTAssertEqual(log.read(confirmed(4).utf8), [:], "没有连接在等，不算")
    }

    func testARefusedConnectionMeansNobodyIsListening() {
        var log = ForwardingLog()
        XCTAssertEqual(log.read((opening + arriving(23_401, channel: 4) + refused(4)).utf8), [23_401: .nobodyListening])
        // 同一批里后来的算数。
        XCTAssertEqual(log.read((arriving(23_401, channel: 4) + refused(4) + arriving(23_401, channel: 4) + confirmed(4)).utf8), [23_401: .listening])
    }

    /// 浏览器会同时开好几个连接，回答的次序不一定。
    func testAnswersOutOfOrderBelongToTheirOwnPorts() {
        var log = ForwardingLog()
        let text = arriving(23_401, channel: 4) + arriving(23_402, channel: 5) + arriving(23_403, channel: 6) + confirmed(6) + refused(4) + refused(5, "administratively prohibited: open failed")
        XCTAssertEqual(log.read(text.utf8), [23_401: .nobodyListening, 23_402: .forbidden, 23_403: .listening])
    }

    /// 通道的编号会重复用。上一次的端口不能算到这一次头上。
    func testReusedChannelNumbersForgetTheirOldPort() {
        var log = ForwardingLog()
        _ = log.read((arriving(23_401, channel: 4)).utf8)
        let other = "debug1: channels.c:channel_new():559 (bin=/usr/bin/ssh, pid=40878): channel 4: new session [client-session] (inactive timeout: 0)\r\n"
        XCTAssertEqual(log.read((other + confirmed(4)).utf8), [:])
    }

    /// 文件是边写边读的，一次读到的可能停在任何一个字节上。
    func testAnyWayOfCuttingTheLogReadsTheSame() {
        let bytes = Array((opening + arriving(23_401, channel: 4) + confirmed(4) + arriving(23_402, channel: 5) + refused(5, "connect failed: 连接被拒绝 Connection refused")).utf8)
        for size in [1, 2, 3, 7, 50, 113, 1_000] {
            var log = ForwardingLog(), answers: [UInt16: PortAnswer] = [:]
            for start in stride(from: 0, to: bytes.count, by: size) { answers.merge(log.read(bytes[start..<min(start + size, bytes.count)])) { $1 } }
            XCTAssertEqual(answers, [23_401: .listening, 23_402: .nobodyListening], "每次 \(size) 个字节")
        }
    }

    /// 日志里有一部分是那台 Mac 发来的。
    func testHostileLinesAreHarmless() {
        var log = ForwardingLog()
        XCTAssertEqual(log.read((String(repeating: "长", count: 1_000_000) + "\n").utf8), [:])
        for line in ["channel : open confirm", "channel 99999999999999999999: open failed: x", "channel -1: open confirm", "Connection to port 99999 forwarding", "Connection to port ", "\u{0}\u{FFFD}", "channel 4"] {
            XCTAssertEqual(log.read((line + "\n").utf8), [:], line)
        }
        XCTAssertEqual(log.read([0xFF, 0xFE, 0x0A]), [:])
        XCTAssertEqual(log.read((arriving(23_401, channel: 4) + confirmed(4)).utf8), [23_401: .listening], "之后照样认得")
    }

    /// 前面是 ssh 自己的说法，冒号后面是那台 Mac 上系统的说法。
    func testFailuresAreToldApart() {
        for (failure, answer): (String, PortAnswer) in [
            ("connect failed: Connection refused", .nobodyListening), ("connect failed: Operation timed out", .silent), ("connect failed: Connection timed out", .silent),
            ("connect failed: No route to host", .silent), ("connect failed: Host is down", .silent), ("connect failed: Network is unreachable", .silent),
            ("connect failed: nodename nor servname provided, or not known", .unknownAddress), ("connect failed: Temporary failure in name resolution", .unknownAddress),
            ("administratively prohibited: open failed", .forbidden), ("administratively prohibited: ", .forbidden), ("connect failed: ", .failed), ("resource shortage: ", .failed), ("", .failed)
        ] { XCTAssertEqual(PortAnswer(failure: failure), answer, failure) }
    }

    /// 上面那几句要和这个系统里的说法一样，不然哪天系统换了说法也没人知道。那台 Mac 用的是同一种系统。
    func testTheSystemStillSaysItThatWay() {
        for (code, answer): (Int32, PortAnswer) in [(ECONNREFUSED, .nobodyListening), (ETIMEDOUT, .silent), (EHOSTUNREACH, .silent), (EHOSTDOWN, .silent), (ENETUNREACH, .silent), (ENETDOWN, .silent)] {
            XCTAssertEqual(PortAnswer(failure: "connect failed: " + String(cString: strerror(code))), answer)
        }
        for code in [EAI_NONAME, EAI_AGAIN, EAI_NODATA, EAI_FAIL] {
            XCTAssertEqual(PortAnswer(failure: "connect failed: " + String(cString: gai_strerror(code))), .unknownAddress, String(cString: gai_strerror(code)))
        }
    }

    // MARK: ssh 自己怎么了

    func testTheLocalPortThatCouldNotBeUsedIsNamed() {
        let log = "bind [127.0.0.1]:23988: Address already in use\r\nchannel_setup_fwd_listener_tcpip: cannot listen to port: 23988\r\nCould not request local forwarding.\r\n"
        XCTAssertEqual(ForwardingLog.refusedPort(in: log), 23_988)
        XCTAssertNil(ForwardingLog.refusedPort(in: opening + arriving(23_988, channel: 4)))
        XCTAssertNil(ForwardingLog.refusedPort(in: "cannot listen to port: 99999\ncannot listen to port: \n"))
    }

    /// 那边的服务拒绝连接，不等于那台 Mac 拒绝登录。
    func testLinesAboutForwardingDoNotExplainTheDisconnection() {
        let forwarding = opening + arriving(23_401, channel: 4) + refused(4)
        XCTAssertEqual(ForwardingLog.withoutForwarding(forwarding), "")
        XCTAssertEqual(ForwardingLog.withoutForwarding(forwarding + "Timeout, server 192.0.2.10 not responding.\r\n" + forwarding), "Timeout, server 192.0.2.10 not responding.")
    }
}

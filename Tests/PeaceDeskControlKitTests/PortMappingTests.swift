import PeaceDeskCore
import PeaceDeskLink
import XCTest
@testable import PeaceDeskControlKit

/// 加一条映射时怎么读人填的字，本机端口怎么挑，哪些东西不许变成 ssh 的参数。
final class PortMappingTests: XCTestCase {
    private func mapping(_ port: UInt16, at address: String? = nil, localPort: UInt16? = nil) -> PortMapping { PortMapping(address: address, port: port, localPort: localPort ?? port) }

    /// 编号每次都是新的，比的时候不看。
    private func read(_ port: String, _ address: String = "", _ localPort: String = "", besides others: [PortMapping] = []) -> String {
        switch PortDraft(port: port, address: address, localPort: localPort).read(besides: others) {
        case .unfinished: "没填完"
        case .problem(let text): text
        case .ready(let mapping): "\(mapping.address ?? "它自己") \(mapping.port) → \(mapping.localPort)"
        }
    }

    // MARK: 填写

    func testANumberIsEnough() {
        XCTAssertEqual(read(""), "没填完")
        XCTAssertEqual(read("", "nas.local"), "没填完")
        XCTAssertEqual(read("3000"), "它自己 3000 → 3000")
        XCTAssertEqual(read(" ３０００ "), "它自己 3000 → 3000", "用中文输入法时，数字可能是全角的")
        XCTAssertEqual(read("80"), "它自己 80 → 8080", "1024 以下的只有系统能用")
        XCTAssertEqual(read("443"), "它自己 443 → 8443")
        XCTAssertEqual(read("65535"), "它自己 65535 → 65535")
        for bad in ["0", "65536", "-1", "+80", "3000x", "三千", "3.5", "99999999999999999999", "３０００x"] { XCTAssertEqual(read(bad), "端口是 1 到 65535 的数字", bad) }
    }

    func testAnotherDeviceOnItsNetwork() {
        XCTAssertEqual(read("80", "192.0.2.30"), "192.0.2.30 80 → 8080")
        XCTAssertEqual(read("5000", " nas.local "), "nas.local 5000 → 5000")
        XCTAssertEqual(read("80", "192．0．2．30"), "192.0.2.30 80 → 8080")
        XCTAssertEqual(read("80", "fd00::30"), "fd00::30 80 → 8080")
        for itself in ["localhost", "LocalHost", "127.0.0.1", "::1", "[::1]"] { XCTAssertEqual(read("3000", itself), "它自己 3000 → 3000", itself) }
        // 端口在另一格里填；网卡编号是这台 Mac 的，到那边就不对了。
        for bad in ["192.0.2.30:80", "http://nas.local", "nas.local/admin", "fe80::1%en0", "-oProxyCommand=id", "a b", "a;id", "$(id)", "*", "网盘", "192.0.2.300"] {
            XCTAssertEqual(read("80", bad), "地址只填 IP，或者像 nas.local 这样的名字", bad)
        }
    }

    func testTheLocalPortCanBeChosen() {
        XCTAssertEqual(read("3000", "", "8000"), "它自己 3000 → 8000")
        XCTAssertEqual(read("3000", "", " ８０００ "), "它自己 3000 → 8000")
        for bad in ["80", "1023", "65536", "x"] { XCTAssertEqual(read("3000", "", bad), "这台 Mac 的端口是 1024 到 65535 的数字", bad) }
    }

    func testTheSamePortTwice() {
        let others = [mapping(3_000), mapping(80, at: "192.0.2.30", localPort: 8_080)]
        XCTAssertEqual(read("3000", besides: others), "这个端口已经加过了")
        XCTAssertEqual(read("3000", "127.0.0.1", besides: others), "这个端口已经加过了")
        XCTAssertEqual(read("80", "192.0.2.30", besides: others), "这个端口已经加过了")
        XCTAssertEqual(read("3000", "", "4000", besides: others), "这个端口已经加过了")
        XCTAssertEqual(read("4000", "", "8080", besides: others), "localhost:8080 已经给了别的一条")
        // 两台设备上的同一个端口，后加的往后挪。
        XCTAssertEqual(read("80", "192.0.2.31", besides: others), "192.0.2.31 80 → 8081")
        XCTAssertEqual(read("3000", "192.0.2.31", besides: others), "192.0.2.31 3000 → 3001")
    }

    // MARK: 记住

    /// 旧版存下的设备列表里没有映射，也要读得出来。
    func testHostsSavedBeforeStillLoad() throws {
        var host = SavedHost.sample(1, "书房的 Mac mini", addresses: ["192.0.2.10"])
        let before = try JSONEncoder().encode(host)
        XCTAssertFalse(String(decoding: before, as: UTF8.self).contains("portMappings"))
        XCTAssertNil(try JSONDecoder().decode(SavedHost.self, from: before).portMappings)
        host.portMappings = [mapping(3_000), mapping(80, at: "192.0.2.30", localPort: 8_080)]
        XCTAssertEqual(try JSONDecoder().decode(SavedHost.self, from: JSONEncoder().encode(host)), host)
    }

    // MARK: 本机端口

    func testEachMappingGetsItsOwnFreePort() {
        let web = mapping(3_000), api = mapping(3_001), printer = mapping(80, at: "192.0.2.30", localPort: 3_000)
        XCTAssertEqual(LocalPort.assign([web, api]) { _ in false }, [web.id: 3_000, api.id: 3_001])
        // 3000 被别的应用占着。先让 3001 用上自己的，再给 3000 找，不能把别人想要的占了。
        XCTAssertEqual(LocalPort.assign([web, api]) { $0 == 3_000 }, [web.id: 3_002, api.id: 3_001])
        XCTAssertEqual(LocalPort.assign([web, printer]) { _ in false }, [web.id: 3_000, printer.id: 3_001])
        // 换过的接着用，打开着的网址不变。
        XCTAssertEqual(LocalPort.assign([web, api], keeping: [web.id: 3_002]) { _ in false }, [web.id: 3_002, api.id: 3_001])
        XCTAssertEqual(LocalPort.assign([web], keeping: [web.id: 3_002]) { $0 == 3_002 }, [web.id: 3_000])
    }

    func testNoFreePortIsReportedByLeavingItOut() {
        let web = mapping(3_000), last = mapping(65_535), low = PortMapping(port: 80, localPort: 80)
        XCTAssertEqual(LocalPort.assign([web]) { _ in true }, [:])
        XCTAssertEqual(LocalPort.assign([last]) { $0 == 65_535 }, [:], "后面没有端口了，不能算到溢出")
        XCTAssertEqual(LocalPort.assign([low]) { _ in false }, [:], "存下的不对，也不去听系统的端口")
    }

    func testAPortInUseIsNoticed() throws {
        let taken = try StandInPort()
        XCTAssertTrue(LocalPort.isTaken(taken.number))
        taken.close()
        XCTAssertFalse(LocalPort.isTaken(taken.number))
        // 浏览器打开 localhost 时先试 IPv6 的，那里有人在听，打开的就是别人的网页。
        let sixth = try StandInPort(isIPv6: true)
        XCTAssertTrue(LocalPort.isTaken(sixth.number))
        sixth.close()
    }

    // MARK: 给 ssh 的参数

    func testOnlyPlainAddressesBecomeArguments() throws {
        XCTAssertEqual(try PortForward(mapping(3_000), localPort: 3_000).argument, "127.0.0.1:3000:localhost:3000")
        XCTAssertEqual(try PortForward(mapping(80, at: "192.0.2.30"), localPort: 8_080).argument, "127.0.0.1:8080:192.0.2.30:80")
        XCTAssertEqual(try PortForward(mapping(80, at: "nas.local"), localPort: 8_080).argument, "127.0.0.1:8080:nas.local:80")
        XCTAssertEqual(try PortForward(mapping(80, at: "fd00::30"), localPort: 8_080).argument, "127.0.0.1:8080:[fd00::30]:80")
        // 存着的设置可能被别的程序改过，也要再查一遍。
        for bad in ["", " nas.local", "nas.local ", "a:1", "a:1:b", "192.0.2.30:80", "[fd00::30]", "fe80::1%en0", "-oProxyCommand=id", "a b", "a\nb", "a\0b", "a;id", "$(id)", "%h", "*", "/tmp/x", "网盘",
                    String(repeating: "a", count: 300)] {
            XCTAssertThrowsError(try PortForward(mapping(80, at: bad), localPort: 8_080), bad)
        }
        XCTAssertThrowsError(try PortForward(mapping(0), localPort: 8_080))
        XCTAssertThrowsError(try PortForward(mapping(80), localPort: 80), "系统的端口听不了")
    }
}

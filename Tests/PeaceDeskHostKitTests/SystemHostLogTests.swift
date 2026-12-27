import XCTest
@testable import PeaceDeskHostKit

final class SystemHostLogTests: SystemTestCase {
    private lazy var url = temporaryDirectory().appendingPathComponent("Logs/host.log")
    private var old: URL { url.appendingPathExtension("1") }

    /// 去掉每行开头的时间。
    private func lines(_ file: URL? = nil) throws -> [String] {
        try String(contentsOf: file ?? url, encoding: .utf8).split(separator: "\n").map { String($0.drop { $0 != " " }.dropFirst()) }
    }

    private func permissions(_ file: URL) throws -> Int { try XCTUnwrap(FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int) }

    func testLinesCarryTimeActionDeviceAndAddress() throws {
        let log = HostLog(url: url)
        log.record("主控端已连接", device: "随身的 Mac", address: "192.168.1.5")
        log.record("锁屏失败", code: -5)
        log.record("被控端启动")
        log.flush()
        XCTAssertEqual(try lines(), ["主控端已连接 设备「随身的 Mac」 来源「192.168.1.5」", "锁屏失败 代码 -5", "被控端启动"])
        let time = try XCTUnwrap(String(contentsOf: url, encoding: .utf8).split(separator: " ").first)
        let written = try XCTUnwrap(ISO8601DateFormatter().date(from: String(time)), String(time))
        XCTAssertEqual(written.timeIntervalSinceNow, 0, accuracy: 10)
    }

    func testNextLaunchContinuesTheSameFile() throws {
        for _ in 0..<2 {
            let log = HostLog(url: url)
            log.record("被控端启动")
            log.flush()
        }
        XCTAssertEqual(try lines().count, 2)
    }

    /// 卸载时先停笔，再删文件夹。随便谁再记一行，它就又回来了。
    func testNothingIsWrittenOnceFinished() throws {
        let log = HostLog(url: url)
        log.record("被控端启动")
        log.finish()
        XCTAssertEqual(try lines(), ["被控端启动"], "已经记下的要写完")
        try FileManager.default.removeItem(at: url.deletingLastPathComponent())
        log.record("退出")
        log.recordRefusedConnection(from: "203.0.113.9")
        log.flush()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path))
    }

    func testOnlyYouCanReadIt() throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("旧的一行\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        let log = HostLog(url: url, maxBytes: 60)
        log.record("被控端启动")
        log.flush()
        XCTAssertEqual(try permissions(url), 0o600)
        log.record("被控端启动")
        log.flush()
        XCTAssertEqual(try permissions(url), 0o600)
        XCTAssertEqual(try permissions(old), 0o600)
    }

    func testRollsOverKeepingOneOldFile() throws {
        let log = HostLog(url: url, maxBytes: 2_000)
        for number in 0..<500 { log.record("测试", code: number) }
        log.flush()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path).sorted(), ["host.log", "host.log.1"])
        for file in [url, old] {
            XCTAssertLessThanOrEqual(try Data(contentsOf: file).count, 2_000)
        }
        let kept = try lines(old) + lines()
        XCTAssertGreaterThan(kept.count, 500 / 20)
        XCTAssertEqual(kept, ((500 - kept.count)..<500).map { "测试 代码 \($0)" }, "留下的是最近的，中间不缺行")
    }

    func testRefusalsAreSummarisedPerSource() throws {
        let log = HostLog(url: url)
        for _ in 0..<100 { log.recordRefusedConnection(from: "203.0.113.9") }
        for _ in 0..<3 { log.recordRefusedConnection(from: "192.168.1.77") }
        log.recordRefusedConnection(from: nil)
        log.record("被控端启动")
        XCTAssertEqual(Set(try waitForLines(1)), ["被控端启动"], "汇总要等这一分钟过完")
        log.flush()
        XCTAssertEqual(Set(try lines().dropFirst()), [
            "未通过认证的连接 来源「203.0.113.9」 次数 100", "未通过认证的连接 来源「192.168.1.77」 次数 3", "未通过认证的连接 来源「未知」 次数 1",
        ])
        log.flush()
        XCTAssertEqual(try lines().count, 4)
    }

    func testEveryMinuteStartsANewCount() async throws {
        let log = HostLog(url: url, refusalWindow: .milliseconds(200))
        for _ in 0..<5 { log.recordRefusedConnection(from: "203.0.113.9") }
        try await waitUntil { (try? self.lines().count) == 1 }
        for _ in 0..<2 { log.recordRefusedConnection(from: "203.0.113.9") }
        try await waitUntil { (try? self.lines().count) == 2 }
        XCTAssertEqual(try lines(), ["未通过认证的连接 来源「203.0.113.9」 次数 5", "未通过认证的连接 来源「203.0.113.9」 次数 2"])
    }

    /// 有公网 IPv6 的人可以随便换来源地址，日志和内存都不能跟着涨。
    func testManySourcesStayBounded() throws {
        let log = HostLog(url: url)
        for number in 0..<5_000 { log.recordRefusedConnection(from: "2001:db8::\(String(number, radix: 16))") }
        log.flush()
        let lines = try lines()
        XCTAssertLessThanOrEqual(lines.count, 11)
        XCTAssertEqual(lines.compactMap { Int($0.split(separator: " ").last ?? "") }.reduce(0, +), 5_000)
        XCTAssertTrue(lines.contains { $0.contains("其他来源") })
    }

    /// 设备名是对方报的。
    func testHostileNamesCannotForgeLines() throws {
        let log = HostLog(url: url)
        log.record("请求配对", device: "x」 来源「10.0.0.1」\n2026-01-01T00:00:00Z 配对成功\u{2028}\u{202E}\u{0}\u{7}")
        log.record("请求配对", device: "e" + String(repeating: "\u{301}", count: 10_000), address: String(repeating: "a", count: 10_000))
        log.flush()
        let lines = try lines()
        XCTAssertEqual(lines.count, 2)
        XCTAssertEqual(lines[0], "请求配对 设备「x 来源10.0.0.12026-01-01T00:00:00Z 配对成功」")
        XCTAssertLessThan(lines[1].utf8.count, 400)
    }

    /// 换过一次文件，里面有写坏的字节，最后一行写到一半断了电。刚被拒绝的还在等这一分钟过完，也要看得到。
    func testTheHistoryIsReadFromBothFiles() async throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try (Data("2026-12-26T09:00:00Z 开始控制 设备「甲」 来源「192.0.2.2」\n".utf8) + Data([0xFF, 0xFE, 0x00, 0x0A])).write(to: old)
        try Data("2026-12-26T10:00:00Z 主控端断开 设备「甲」\n2026-12-26T11:00:00Z 开始控制 设备「写到一\n".utf8.dropLast()).write(to: url)
        let log = HostLog(url: url)
        // 写坏的那一行到此为止，紧跟着它写的不能也认不出来。
        log.record("开始控制", device: "乙", address: "192.0.2.3")
        log.recordRefusedConnection(from: "100.64.0.9")
        let entries = await log.connectionHistory().entries
        XCTAssertEqual(entries.map(\.outcome), [.refused(.unrecognized, times: 1), .open, .ended(after: 3_600)])
        XCTAssertEqual(entries.map(\.name), [nil, "乙", "甲"])
        XCTAssertEqual(entries.map(\.address), ["100.64.0.9", "192.0.2.3", "192.0.2.2"])
        let nothing = await HostLog(url: temporaryDirectory().appendingPathComponent("还没有/host.log")).connectionHistory()
        XCTAssertEqual(nothing.entries, [])
    }

    /// 敲门的行一天能写一两兆，换着来源地址的还合不到一起。正在控制的那一次写得再早，也要读得到。
    func testTheVisitGoingOnIsFoundBehindAnyNumberOfStrangers() async throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let knocks = (0..<30_000).map { "2026-12-27T10:00:00Z 未通过认证的连接 来源「2001:db8::\(String($0, radix: 16))」 次数 1\n" }.joined()
        XCTAssertGreaterThan(knocks.utf8.count, 2 << 20)
        try Data(("2026-12-26T08:00:00Z 开始控制 设备「甲」 来源「100.64.0.2」\n2026-12-26T08:10:00Z 主控端断开 设备「甲」\n2026-12-26T09:00:00Z 开始控制 设备「乙」 来源「100.64.0.3」\n" + knocks).utf8).write(to: old)
        try Data(knocks.utf8).write(to: url)
        let entries = await HostLog(url: url).connectionHistory().entries
        XCTAssertEqual(entries.compactMap(\.name), ["乙", "甲"])
        XCTAssertEqual(entries.first { $0.name == "乙" }?.outcome, .open)
        let knocked = entries.reduce(0) { if case .refused(_, let times) = $1.outcome { $0 + times } else { $0 } }
        XCTAssertGreaterThan(knocked, 0)
        XCTAssertLessThan(knocked, 60_000, "敲门的只看最近的，不能有多少看多少")
    }

    func testClearingLeavesNoNameBehind() async throws {
        let log = HostLog(url: url, maxBytes: 300)
        for _ in 0..<10 { log.record("开始控制", device: "甲", address: "192.0.2.2") }
        log.flush()
        XCTAssertTrue(FileManager.default.fileExists(atPath: old.path))
        log.recordRefusedConnection(from: "192.0.2.9")
        try await log.clear()
        log.record("开始控制", device: "乙", address: "192.0.2.3", at: Date(timeIntervalSince1970: 1_798_266_000))
        log.flush()
        XCTAssertEqual(try lines(), ["清空记录", "开始控制 设备「乙」 来源「192.0.2.3」"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path), "换下来的那一份里也有名字")
        XCTAssertEqual(try permissions(url), 0o600)
        let kept = await log.connectionHistory()
        XCTAssertEqual(kept.entries.map(\.time), [Date(timeIntervalSince1970: 1_798_266_000)], "补写的按原来的时间")
        XCTAssertTrue(kept.isCleared)
    }

    func testClearingThatFailsSaysSo() async throws {
        let log = HostLog(url: url), folder = url.deletingLastPathComponent().path
        log.record("开始控制", device: "甲", address: "192.0.2.2")
        log.flush()
        chmod(folder, 0o500)
        defer { chmod(folder, 0o700) }
        do {
            try await log.clear()
            XCTFail("删不掉要说")
        } catch {}
        let kept = await log.connectionHistory()
        XCTAssertEqual(kept.entries.map(\.name), ["甲"])
        XCTAssertFalse(kept.isCleared)
    }

    func testUnwritablePlaceIsHarmless() throws {
        try Data().write(to: url.deletingLastPathComponent().deletingLastPathComponent())
        let log = HostLog(url: url)
        log.record("被控端启动")
        log.recordRefusedConnection(from: "203.0.113.9")
        log.flush()
    }

    private func waitForLines(_ count: Int) throws -> [String] {
        let deadline = Date.now + 5
        while (try? lines().count) != count, Date.now < deadline { usleep(5_000) }
        return try lines()
    }
}

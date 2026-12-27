@testable import PeaceDeskControlKit
import Foundation
import XCTest

/// 每次连接在日志里留一行，只有数字。
final class LinkLogTests: XCTestCase {
    func testALineSaysHowTheConnectionWent() {
        var tally = LinkTally()
        let start = ContinuousClock.now, time = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(tally.line(at: time).split(separator: "  ").dropFirst().map(String.init), ["-", "首帧 -", "断线 0 次", "最长 -", "往返中位数 -", "P95 -", "结束 -"])

        tally.route = .privateNetwork
        tally.untilPicture = .milliseconds(812)
        tally.lost(at: start)
        tally.lost(at: start + .seconds(1))
        tally.recovered(at: start + .seconds(3))
        tally.recovered(at: start + .seconds(9))
        tally.lost(at: start + .seconds(20))
        tally.recovered(at: start + .milliseconds(20_500))
        for milliseconds in (1...100).shuffled() { tally.add(roundTripMilliseconds: Double(milliseconds)) }
        tally.add(roundTripMilliseconds: 0)
        tally.ending = LinkEnding(.byHost(.takenOver(by: "随身的 MacBook Pro", address: "192.0.2.77", at: time)))
        let fields = tally.line(at: time).split(separator: "  ").map(String.init)
        XCTAssertEqual(try? Date(fields[0], strategy: .iso8601), time)
        XCTAssertEqual(Array(fields.dropFirst()), ["私有网络", "首帧 812 毫秒", "断线 2 次", "最长 3.0 秒", "往返中位数 50.0 毫秒", "P95 95.0 毫秒", "结束 换成另一台控制"], "还没测出往返的 0 不算，谁顶掉的也不写")
        XCTAssertEqual(LoggedLink(tally.line(at: time))?.text.split(separator: "  ").dropFirst().joined(separator: "  "),
                       "换成另一台控制  私有网络  首帧 812 毫秒  断线 2 次  最长 3.0 秒  往返中位数 50.0 毫秒  P95 95.0 毫秒", "自己写的要认得出来")
    }

    /// 每一种都写得出、读得回。
    func testEveryEndingCanBeReadBack() {
        for ending in LinkEnding.allCases {
            var tally = LinkTally()
            (tally.route, tally.ending) = (.localNetwork, ending)
            XCTAssertEqual(LoggedLink(tally.line())?.text.contains("  \(ending.rawValue)  局域网  "), true, ending.rawValue)
        }
    }

    func testAFullLogStartsOverAndOnlyOneOldFileIsKept() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "peacedesk-log-\(UUID().uuidString)"), url = folder.appending(path: "PeaceDesk/link.log")
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = LinkLog(url: url, maxBytes: 15), old = url.path + ".1"
        log.append("第一行")
        log.append("第二行")
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "第一行\n第二行\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: old))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int, 0o600)
        log.append("第三行")
        log.append("第四行")
        log.append("第五行")
        log.append("第六行")
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "第五行\n第六行\n")
        XCTAssertEqual(try String(contentsOfFile: old, encoding: .utf8), "第三行\n第四行\n")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path).sorted(), ["link.log", "link.log.1"])
    }
}

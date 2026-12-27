import XCTest
@testable import PeaceDeskHostKit

/// 从 host.log 里认出谁连过、谁没让连。
final class ConnectionHistoryTests: XCTestCase {
    private let calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }()

    private func time(_ text: String) -> Date { try! Date(text, strategy: .iso8601) }

    /// 只写日期后面的部分，都算 12 月 27 日。
    private func history(_ lines: String...) -> ConnectionHistory { ConnectionHistory(lines.map { "2026-12-27T\($0)" }, calendar: calendar) }

    /// 「10:00 随身的 MacBook Pro 192.0.2.24 32 分」，好比对。
    private func summary(_ history: ConnectionHistory) -> [String] {
        history.entries.map { entry in
            let outcome = switch entry.outcome {
            case .open: "还连着"
            case .ended(after: nil): "不知道多久"
            case .ended(after: let duration?): "\(Int(duration) / 60) 分"
            case .refused(let refusal, let times): "\(refusal) ×\(times)"
            }
            return "\(entry.time.formatted(.iso8601).dropFirst(11).prefix(5)) \(entry.name ?? "-") \(entry.address ?? "-") \(outcome)"
        }
    }

    func testTellsWhoConnectedFromWhereAndForHowLong() {
        XCTAssertEqual(summary(history("09:00:00Z 启动", "09:00:01Z 开始接受连接", "10:00:00Z 开始控制 设备「随身的 MacBook Pro」 来源「192.0.2.24」", "10:32:10Z 主控端断开 设备「随身的 MacBook Pro」", "10:32:11Z 已锁屏",
                                       "11:00:00Z 开始控制 设备「客厅的 MacBook Air」 来源「100.64.0.7」", "11:05:00Z 连接中断 设备「客厅的 MacBook Air」",
                                       "12:00:00Z 开始控制 设备「客厅的 MacBook Air」 来源「100.64.0.7」", "12:01:00Z 本机结束会话 设备「客厅的 MacBook Air」",
                                       "14:05:00Z 开始控制 设备「随身的 MacBook Pro」 来源「100.64.0.24」")),
                       ["14:05 随身的 MacBook Pro 100.64.0.24 还连着", "12:00 客厅的 MacBook Air 100.64.0.7 1 分", "11:00 客厅的 MacBook Air 100.64.0.7 5 分", "10:00 随身的 MacBook Pro 192.0.2.24 32 分"])
    }

    /// 网络抖一下，它自己连回来，日志里就是一次「被接替」加一次「开始控制」。一条条列出来，看着像连了几十次。
    func testComingBackByItselfIsStillTheSameVisit() {
        XCTAssertEqual(summary(history("10:00:00Z 开始控制 设备「甲」 来源「100.64.0.2」", "10:10:00Z 被接替 设备「甲」", "10:10:00Z 开始控制 设备「甲」 来源「100.64.0.2」",
                                       "10:20:00Z 被接替 设备「甲」", "10:20:01Z 开始控制 设备「甲」 来源「100.64.0.2」", "10:30:00Z 主控端断开 设备「甲」")), ["10:00 甲 100.64.0.2 30 分"])
    }

    func testAnotherMacOrAnotherAddressIsANewVisit() {
        XCTAssertEqual(summary(history("10:00:00Z 开始控制 设备「甲」 来源「192.0.2.2」", "10:10:00Z 被接替 设备「甲」", "10:10:00Z 开始控制 设备「甲」 来源「100.64.0.2」",
                                       "10:20:00Z 被接替 设备「甲」", "10:20:03Z 已锁屏", "10:20:04Z 开始控制 设备「乙」 来源「100.64.0.3」")),
                       ["10:20 乙 100.64.0.3 还连着", "10:10 甲 100.64.0.2 10 分", "10:00 甲 192.0.2.2 10 分"])
        // 接替它的那台没能开始，它过了一阵又来，当中没有连着。
        XCTAssertEqual(summary(history("10:00:00Z 开始控制 设备「甲」 来源「100.64.0.2」", "10:10:00Z 被接替 设备「甲」", "10:10:01Z 会话没能开始 设备「乙」 来源「100.64.0.3」",
                                       "12:00:00Z 开始控制 设备「甲」 来源「100.64.0.2」", "12:01:00Z 主控端断开 设备「甲」")),
                       ["12:00 甲 100.64.0.2 1 分", "10:10 乙 100.64.0.3 failedToStart ×1", "10:00 甲 100.64.0.2 10 分"])
    }

    /// 断电、崩溃的时候来不及写。不能算到下一次启动，那可能是好几天以后。
    func testAVisitCutShortHasNoDuration() {
        XCTAssertEqual(summary(history("10:00:00Z 开始控制 设备「甲」 来源「100.64.0.2」", "18:00:00Z 启动", "18:00:01Z 上次会话没有正常结束", "18:00:02Z 主控端断开 设备「甲」")), ["10:00 甲 100.64.0.2 不知道多久"])
        XCTAssertEqual(summary(history("10:00:00Z 开始控制 设备「甲」 来源「100.64.0.2」", "11:00:00Z 开始控制 设备「乙」 来源「100.64.0.3」")), ["11:00 乙 100.64.0.3 还连着", "10:00 甲 100.64.0.2 不知道多久"])
        XCTAssertEqual(summary(history("10:00:00Z 开始控制 设备「甲」 来源「100.64.0.2」", "09:00:00Z 主控端断开 设备「甲」")), ["10:00 甲 100.64.0.2 0 分"], "时钟往回调过")
    }

    func testSaysWhySomeoneWasNotLetIn() {
        XCTAssertEqual(summary(history("10:00:00Z 未通过认证的连接 来源「100.64.0.9」 次数 1", "10:01:00Z 版本对不上 设备「甲」 来源「100.64.0.2」", "10:02:00Z 在这边断开过，没让它自己连回来 设备「甲」 来源「100.64.0.2」",
                                       "10:03:00Z 另一台正在控制，没让它自己连回来 设备「甲」 来源「100.64.0.2」", "10:04:00Z 未通过认证的连接 来源「203.0.113.9」 次数 1", "10:05:00Z 未通过认证的连接 来源「未知」 次数 1")),
                       ["10:05 - - unrecognized ×1", "10:04 - 203.0.113.9 fromPublicAddress ×1", "10:03 甲 100.64.0.2 anotherInControl ×1", "10:02 甲 100.64.0.2 disconnectedHere ×1",
                        "10:01 甲 100.64.0.2 versionMismatch ×1", "10:00 - 100.64.0.9 unrecognized ×1"])
    }

    /// 取消过配对的，在认人的时候和没配对过的一个样。它以前从这个地址连上过，就说得出多半是谁。
    func testAnUnpairedMacIsRecognisedByItsAddress() {
        let left = ["10:00:00Z 开始控制 设备「甲」 来源「100.64.0.2」", "10:10:00Z 取消配对 设备「甲」", "10:10:00Z 本机结束会话 设备「甲」", "10:11:00Z 未通过认证的连接 来源「100.64.0.2」 次数 2"]
        XCTAssertEqual(summary(ConnectionHistory(left.map { "2026-12-27T\($0)" }, calendar: calendar)), ["10:11 甲 100.64.0.2 unpaired ×2", "10:00 甲 100.64.0.2 10 分"])
        // 重新配对、又连上过，再从那里来的就不能说是它取消过配对。
        let back = left + ["11:00:00Z 开始控制 设备「甲」 来源「100.64.0.2」", "11:01:00Z 主控端断开 设备「甲」", "11:02:00Z 未通过认证的连接 来源「100.64.0.2」 次数 1"]
        XCTAssertEqual(summary(ConnectionHistory(back.map { "2026-12-27T\($0)" }, calendar: calendar)).first, "11:02 - 100.64.0.2 unrecognized ×1")
    }

    /// 一台不停地试的，不能把别的都挤掉。
    func testRepeatedAttemptsBecomeOneRowADay() {
        let attempts = (0..<1_440).map { "2026-12-26T\(String(format: "%02d:%02d", $0 / 60, $0 % 60)):00Z 未通过认证的连接 来源「100.64.0.9」 次数 2" }
        let lines = ["2026-12-26T09:00:30Z 开始控制 设备「甲」 来源「100.64.0.2」", "2026-12-26T09:10:30Z 主控端断开 设备「甲」"] + attempts + ["2026-12-27T00:00:00Z 未通过认证的连接 来源「100.64.0.9」 次数 1"]
        XCTAssertEqual(summary(ConnectionHistory(lines, calendar: calendar)), ["00:00 - 100.64.0.9 unrecognized ×1", "23:59 - 100.64.0.9 unrecognized ×2880", "09:00 甲 100.64.0.2 10 分"])
    }

    /// 有公网 IPv6 的人随便换来源地址，几分钟就能敲出几百行。真正连过的一次都不能被挤掉，也不能要人翻过几百条才看得到昨天。
    func testStrangersWithManyAddressesCannotPushOutWhoReallyConnected() {
        let visits = ["2026-12-26T09:00:00Z 开始控制 设备「甲」 来源「100.64.0.2」", "2026-12-26T09:10:00Z 主控端断开 设备「甲」", "2026-12-27T08:00:00Z 开始控制 设备「乙」 来源「100.64.0.3」"]
        let knocks = (1...300).map { "2026-12-27T10:\(String(format: "%02d:%02d", $0 / 60, $0 % 60))Z 未通过认证的连接 来源「2001:db8::\(String($0, radix: 16))」 次数 2" }
        let rest = ["2026-12-27T10:30:00Z 未通过认证的连接 来源「其他来源」 次数 40", "2026-12-27T11:00:00Z 未通过认证的连接 来源「192.168.1.9」 次数 1", "2026-12-27T11:01:00Z 未通过认证的连接 来源「2001:db8::1」 次数 1"]
        let all = summary(ConnectionHistory(visits + knocks + rest, calendar: calendar))
        XCTAssertEqual(all.filter { !$0.contains("×") }, ["08:00 乙 100.64.0.3 还连着", "09:00 甲 100.64.0.2 10 分"])
        XCTAssertEqual(all.prefix(3), ["11:01 - 2001:db8::1 fromPublicAddress ×3", "11:00 - 192.168.1.9 unrecognized ×1", "10:30 - 其他来源 fromPublicAddress ×620"], "列不下的合成一条，次数还在")
        XCTAssertEqual(all.count, 2 + 10 + 1 + 1, "同一个网络里的另外算，不会跟着被合进去")
        // 第二天从头数起。
        let nextDay = knocks.map { $0.replacing("12-27T", with: "12-28T") }
        XCTAssertEqual(summary(ConnectionHistory(visits + knocks + nextDay, calendar: calendar)).count, 2 + 11 + 11)
    }

    /// 没让连的再多，也占不到连上过的位置。
    func testVisitsAndRefusalsAreLimitedSeparately() {
        let lines = (0..<300).flatMap { number in
            let start = time("2026-01-01T00:00:00Z").addingTimeInterval(Double(number) * 86_400), written = { (time: Date) in time.formatted(.iso8601) }
            return ["\(written(start)) 开始控制 设备「甲」 来源「100.64.0.2」", "\(written(start + 60)) 主控端断开 设备「甲」", "\(written(start + 120)) 版本对不上 设备「乙」 来源「100.64.0.3」"]
        }
        let entries = ConnectionHistory(lines, calendar: calendar).entries
        XCTAssertEqual(entries.map(\.name), Array(repeating: ["乙", "甲"], count: 200).flatMap(\.self), "最近的在前")
        XCTAssertEqual(entries.last?.time, time("2026-04-11T00:00:00Z"))
        XCTAssertEqual(Set(entries.map(\.id)).count, 400)
    }

    /// 名字是那台 Mac 配对时报的。开头是音调、肤色这类记号的，会和前面的「并成一个字；有的字还会并走后面的」。
    func testNamesThatMergeWithTheBracketsAreRead() {
        for name in ["\u{301}甲", "\u{FE0F}甲", "\u{1F3FD}甲", "甲\u{D4E}"] {
            XCTAssertEqual(summary(history("10:00:00Z 开始控制 设备「\(name)」 来源「100.64.0.2」", "10:10:00Z 主控端断开 设备「\(name)」")), ["10:00 \(name) 100.64.0.2 10 分"], "\(name.unicodeScalars.map(\.value))")
        }
    }

    func testLinesItCannotReadAreSkipped() {
        let broken = ["", "乱七八糟", "2026-12-27T10:00:00Z", "2026-13-40T10:00:00Z 开始控制 设备「甲」 来源「x」", "2026-12-27T10:00:00Z 开始控制 设备「写到一半", "10:00 开始控制 设备「甲」 来源「x」",
                      "2026-12-27T10:00:00Z 以后才有的动作 设备「甲」 来源「x」", "2026-12-27T10:00:00Z 开始控制 设备「甲」 来源「x」 多出来的", "2026-12-27T10:00:00Z 未通过认证的连接 来源「x」 次数 99999999999999999999",
                      "2026-12-27T10:00:00Z 主控端断开 设备「甲」", "2026-12-27T10:00:00Z 被接替 设备「甲」", "\u{0}\u{7}\u{FFFD}", String(repeating: "x", count: 100_000)]
        XCTAssertEqual(ConnectionHistory(broken, calendar: calendar).entries, [])
        let whole = "2026-12-27T14:05:00+0800 开始控制 设备「甲」 来源「100.64.0.2」"
        XCTAssertEqual(summary(ConnectionHistory(broken + [whole] + broken.filter { !$0.contains("断开") && !$0.contains("接替") }, calendar: calendar)), ["06:05 甲 100.64.0.2 还连着"], "换过时区也读得对")
        XCTAssertEqual(ConnectionHistory([], calendar: calendar).entries, [])
        // 没写地址的空着，别的照样有。
        XCTAssertEqual(summary(history("10:00:00Z 开始控制 设备「甲」", "10:01:00Z 主控端断开 设备「甲」")), ["10:00 甲 - 1 分"])
    }

    func testClearingStartsOver() {
        let cleared = history("09:00:00Z 开始控制 设备「甲」 来源「100.64.0.2」", "09:10:00Z 取消配对 设备「甲」", "09:20:00Z 清空记录")
        XCTAssertEqual(cleared.entries, [])
        XCTAssertTrue(cleared.isCleared, "清空过的不能说「还没有人连过」")
        XCTAssertFalse(history("09:00:00Z 启动").isCleared)
        let later = history("09:00:00Z 开始控制 设备「甲」 来源「100.64.0.2」", "09:20:00Z 清空记录", "09:00:00Z 开始控制 设备「甲」 来源「100.64.0.2」", "09:30:00Z 主控端断开 设备「甲」")
        XCTAssertEqual(summary(later), ["09:00 甲 100.64.0.2 30 分"], "清空时正连着的那一次接着记")
    }

    func testNewestFirstAndNoMoreThanTwoHundred() {
        let lines = (0..<300).flatMap { number in
            let start = time("2026-12-01T00:00:00Z").addingTimeInterval(Double(number) * 3_600), written = { (time: Date) in time.formatted(.iso8601) }
            return ["\(written(start)) 开始控制 设备「\(number)」 来源「100.64.0.2」", "\(written(start + 60)) 主控端断开 设备「\(number)」"]
        }
        let entries = ConnectionHistory(lines, calendar: calendar).entries
        XCTAssertEqual(entries.count, 200)
        XCTAssertEqual(entries.first?.name, "299")
        XCTAssertEqual(entries.last?.name, "100")
        XCTAssertEqual(Set(entries.map(\.id)).count, 200)
    }

    func testDaysAreNamedTheWayPeopleSayThem() {
        let lines = ["2025-12-27", "2026-12-03", "2026-12-26", "2026-12-27"].flatMap { ["\($0)T00:00:00Z 开始控制 设备「甲」 来源「100.64.0.2」", "\($0)T23:59:59Z 主控端断开 设备「甲」"] }
        let history = ConnectionHistory(lines, calendar: calendar)
        XCTAssertEqual(history.days(now: time("2026-12-27T23:59:59Z"), calendar: calendar).map(\.title), ["今天", "昨天", "12 月 3 日", "2025 年 12 月 27 日"])
        XCTAssertEqual(history.days(now: time("2027-01-01T08:00:00Z"), calendar: calendar).map(\.title), ["2026 年 12 月 27 日", "2026 年 12 月 26 日", "2026 年 12 月 3 日", "2025 年 12 月 27 日"])
        XCTAssertEqual(history.days(calendar: calendar).flatMap(\.entries), history.entries)
    }
}

@testable import PeaceDeskCore
import Foundation
import XCTest

/// 网上来的回答怎么读。这里一个请求都不发。
final class PublishedReleaseTests: XCTestCase {
    private let latestPage = "https://github.com/ai-tricky-monkey/PeaceDesk/releases/latest"

    private func reply(_ changes: [String: Any?] = [:]) throws -> Data {
        var fields: [String: Any] = ["tag_name": "v0.9.1", "html_url": "https://github.com/ai-tricky-monkey/PeaceDesk/releases/tag/v0.9.1", "body": "修好了断线后连不回来。",
                                     "draft": false, "prerelease": false, "id": 1, "assets": [["name": "PeaceDesk-0.9.1.zip"]]]
        for (name, value) in changes { fields[name] = value }
        return try JSONSerialization.data(withJSONObject: fields)
    }

    private func read(_ changes: [String: Any?] = [:]) throws -> PublishedRelease { try PublishedRelease(reply: reply(changes)) }

    private func assertProblem(_ problem: UpdateProblem, _ data: Data, _ what: String = "", line: UInt = #line) {
        XCTAssertThrowsError(try PublishedRelease(reply: data), what, line: line) { XCTAssertEqual($0 as? UpdateProblem, problem, what, line: line) }
    }

    func testOrdinaryReply() throws {
        let release = try read()
        XCTAssertEqual(release.version, AppVersion("0.9.1"))
        XCTAssertEqual(release.page.absoluteString, "https://github.com/ai-tricky-monkey/PeaceDesk/releases/tag/v0.9.1")
        XCTAssertEqual(release.summary, "修好了断线后连不回来。")
    }

    func testMissingFields() throws {
        XCTAssertEqual(try read(["html_url": nil]).page.absoluteString, latestPage)
        XCTAssertEqual(try read(["body": nil]).summary, "")
        XCTAssertEqual(try read(["body": NSNull()]).summary, "", "没写说明时 GitHub 给的是 null")
        XCTAssertEqual(try read(["draft": nil, "prerelease": nil]).version, AppVersion("0.9.1"))
        assertProblem(.unreadable, try reply(["tag_name": nil]), "没有版本号")
        assertProblem(.unreadable, try reply(["tag_name": 9]), "版本号不是文字")
        for text in ["", "[]", "{}", "null", "<html>请先登录网络</html>", "{\"tag_name\":"] { assertProblem(.unreadable, Data(text.utf8), text) }
        assertProblem(.unreadable, Data([0xFF, 0xFE, 0x00]))
    }

    /// 试用版和草稿不推给人；版本号带着不认识的后缀也一样。
    func testOnlyRealReleasesCount() throws {
        assertProblem(.nothingPublished, try reply(["prerelease": true]))
        assertProblem(.nothingPublished, try reply(["draft": true]))
        assertProblem(.unreadable, try reply(["tag_name": "v0.9.1-beta"]))
    }

    func testAnOversizedReplyIsNotRead() throws {
        assertProblem(.unreadable, try reply(["body": String(repeating: "长", count: 200_000)]))
        XCTAssertEqual(try read(["body": String(repeating: "长", count: 100_000)]).summary.count, 61, "没超过上限的照读，只留开头")
    }

    /// 「去下载」会用浏览器打开它，所以只认我们自己仓库里的页面。
    func testAPageAnywhereElseIsReplacedByOurOwn() throws {
        for page in ["https://evil.example/ai-tricky-monkey/PeaceDesk/releases", "http://github.com/ai-tricky-monkey/PeaceDesk/releases", "https://github.com/evil/PeaceDesk/releases",
                     "https://github.com/ai-tricky-monkey/PeaceDesk-evil/releases", "https://github.com/ai-tricky-monkey/PeaceDesk", "https://github.com.evil.example/ai-tricky-monkey/PeaceDesk/",
                     "https://github.com@evil.example/ai-tricky-monkey/PeaceDesk/", "https://me:pass@github.com/ai-tricky-monkey/PeaceDesk/", "https://github.com:8443/ai-tricky-monkey/PeaceDesk/",
                     "https://github.com/ai-tricky-monkey/PeaceDesk/../../evil/repo", "https://github.com/ai-tricky-monkey/PeaceDesk/%2e%2e/%2E%2E/evil/repo", "https://github.com/ai-tricky-monkey/PeaceDesk/..\\..\\evil",
                     "https://github.com/ai-tricky-monkey/PeaceDesk/releases/tag/v0.9.1?next=https://evil.example", "https://github.com/ai-tricky-monkey/PeaceDesk/releases/\u{202E}gpj.exe",
                     "file:///Applications/Calculator.app", "javascript:alert(1)", "x-apple.systempreferences:", "//github.com/ai-tricky-monkey/PeaceDesk/", " https://github.com/ai-tricky-monkey/PeaceDesk/releases", "",
                     "https://github.com/ai-tricky-monkey/PeaceDesk/" + String(repeating: "a", count: 10_000)] {
            XCTAssertEqual(try read(["html_url": page]).page.absoluteString, latestPage, page)
        }
    }

    /// 说明要放进提示框：只留前几行，去掉标记，还不能把提示框撑破或者把文字的方向改掉。
    func testSummaryIsShortPlainText() throws {
        func summary(_ body: String) throws -> String { try read(["body": body]).summary }
        XCTAssertEqual(try summary("## 新功能\r\n\r\n- **文件**：拖进来就传\r\n- 断线后自己连回来\r\n"), "新功能\n- 文件：拖进来就传\n- 断线后自己连回来")
        XCTAssertEqual(try summary("一\n二\n三\n四\n五\n六\n七"), "一\n二\n三\n四\n五")
        XCTAssertEqual(try summary(String(repeating: "字", count: 300)), String(repeating: "字", count: 60) + "…")
        XCTAssertEqual(try summary("  \n\t\n###\n**\n"), "")
        XCTAssertEqual(try summary("一\n\n---\n\n- 二\n--- 三"), "一\n- 二\n--- 三", "分隔线占掉一行，提示框里却只有三个横杠")
        XCTAssertEqual(try summary("安\u{0}全\u{1B}[31m\u{202E}修复\u{200B}\u{7}\u{2028}下一行"), "安全[31m修复\n下一行")
        XCTAssertEqual(try summary("一家人 👨‍👩‍👧"), "一家人 👨‍👩‍👧", "拼起来的表情不能拆开")
        XCTAssertEqual(try summary("a" + String(repeating: "\u{301}", count: 50_000)).unicodeScalars.count, 200, "一个字符后面可以跟着几万个音调符号")
    }

    func testSurvivesBeingSaved() throws {
        let release = try read()
        XCTAssertEqual(try JSONDecoder().decode(PublishedRelease.self, from: JSONEncoder().encode(release)), release)
    }

    func testWhatEachAnswerMeans() {
        XCTAssertNil(UpdateProblem(status: 200))
        for status in [403, 429] { XCTAssertEqual(UpdateProblem(status: status), .askedTooOften) }
        XCTAssertEqual(UpdateProblem(status: 404), .nothingPublished)
        for status in [0, 204, 301, 302, 400, 401, 500, 502, 503] { XCTAssertEqual(UpdateProblem(status: status), .unreadable, "\(status)") }

        for code in [URLError.notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff] { XCTAssertEqual(UpdateProblem(URLError(code)), .offline) }
        for code in [URLError.timedOut, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .networkConnectionLost, .secureConnectionFailed, .serverCertificateUntrusted] {
            XCTAssertEqual(UpdateProblem(URLError(code)), .unreachable, "\(code)")
        }
        for code in [URLError.cannotDecodeContentData, .cannotParseResponse, .badServerResponse] { XCTAssertEqual(UpdateProblem(URLError(code)), .unreadable, "\(code)") }
        XCTAssertEqual(UpdateProblem(CocoaError(.fileReadUnknown)), .unreadable)
    }

    /// 每种说的都不一样，不出现错误码和英文术语。
    func testEveryProblemIsExplainedInPlainWords() {
        let all: [UpdateProblem] = [.offline, .unreachable, .askedTooOften, .nothingPublished, .unreadable]
        XCTAssertEqual(Set(all.map(\.explanation)).count, all.count)
        for problem in all {
            XCTAssertFalse(problem.explanation.contains(/[0-9]|HTTP|API|Release|JSON|错误/), problem.explanation)
            XCTAssertTrue(problem.explanation.hasSuffix("。"))
        }
    }
}

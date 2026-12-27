@testable import PeaceDeskCore
import Foundation
import Synchronization
import XCTest

/// 真正发出去的那个请求。对面是 127.0.0.1 上的假 GitHub，绝不碰外网。
final class GitHubQuestionTests: XCTestCase {
    private func answer(_ status: String, headers: [String] = [], body: String = "") -> [UInt8] {
        Array((["HTTP/1.1 \(status)", "Content-Length: \(body.utf8.count)"] + headers + ["", body]).joined(separator: "\r\n").utf8)
    }

    private let release = #"{"tag_name":"v0.9.1","html_url":"https://github.com/ai-tricky-monkey/PeaceDesk/releases/tag/v0.9.1","body":"修好了断线后连不回来。"}"#

    /// 对人说的是「不说你是谁、装的是哪一版」，所以一个字节一个字节地看。多出一项，就得先改那句话。
    func testNothingAboutThisMacGoesOut() async throws {
        let gitHub = try FakeGitHub([answer("200 OK", headers: ["Set-Cookie: who=me; Path=/", "ETag: \"1\"", "Cache-Control: max-age=3600"], body: release), answer("200 OK", body: release)])
        for _ in 0..<2 {
            let latest = await PublishedRelease.latest(from: gitHub.address)
            XCTAssertEqual(latest, .success(.sample("0.9.1")))
        }
        XCTAssertEqual(gitHub.requests.count, 2, "第二次不拿缓存来充数")
        for request in gitHub.requests {
            XCTAssertEqual(request.first, "GET /latest HTTP/1.1")
            XCTAssertEqual(Set(request.dropFirst()), ["Host: \(gitHub.address.host()!):\(gitHub.address.port!)", "User-Agent: PeaceDesk", "Accept: application/vnd.github+json", "Accept-Language: *",
                                                      "Accept-Encoding: gzip, deflate", "Connection: keep-alive"])
        }
    }

    func testAsksOnlyGitHub() {
        XCTAssertEqual(PublishedRelease.queryAddress.absoluteString, "https://api.github.com/repos/ai-tricky-monkey/PeaceDesk/releases/latest")
        let configuration = URLSessionConfiguration.leavingNoTrace
        XCTAssertNil(configuration.httpCookieStorage)
        XCTAssertNil(configuration.urlCache)
        XCTAssertNil(configuration.urlCredentialStorage)
        XCTAssertEqual(configuration.timeoutIntervalForRequest, 15)
        XCTAssertEqual(configuration.timeoutIntervalForResource, 15)
        XCTAssertFalse(configuration.waitsForConnectivity)
    }

    func testEachAnswerIsToldApart() async throws {
        let answers: [([UInt8], UpdateProblem)] = [
            (answer("403 Forbidden", body: #"{"message":"API rate limit exceeded"}"#), .askedTooOften), (answer("429 Too Many Requests"), .askedTooOften),
            (answer("404 Not Found", body: #"{"message":"Not Found"}"#), .nothingPublished), (answer("500 Internal Server Error"), .unreadable), (answer("200 OK", body: "<html>请先登录</html>"), .unreadable),
            // 说好了更长，说到一半断了。
            (Array("HTTP/1.1 200 OK\r\nContent-Length: 999\r\n\r\n\(release)".utf8), .unreachable)
        ]
        let gitHub = try FakeGitHub(answers.map(\.0))
        for (index, (_, problem)) in answers.enumerated() {
            let latest = await PublishedRelease.latest(from: gitHub.address)
            XCTAssertEqual(latest, .failure(problem), "第 \(index + 1) 种")
        }
    }

    /// 没有尽头的回答读够就停，不等它发完。
    func testAnEndlessAnswerIsCutOff() async throws {
        let gitHub = try FakeGitHub([Array("HTTP/1.1 200 OK\r\n\r\n".utf8)], isEndless: true)
        let latest = await PublishedRelease.latest(from: gitHub.address)
        XCTAssertEqual(latest, .failure(.unreadable))
        let deadline = ContinuousClock.now + .seconds(10)
        while !gitHub.isCutOff, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(gitHub.isCutOff)
    }

    func testNobodyAnswers() async throws {
        let silent = try FakeGitHub([nil]), hurried = URLSessionConfiguration.leavingNoTrace
        hurried.timeoutIntervalForRequest = 0.2
        var latest = await PublishedRelease.latest(from: silent.address, using: hurried)
        XCTAssertEqual(latest, .failure(.unreachable), "一直不回答")
        let closed = try FakeGitHub([])
        latest = await PublishedRelease.latest(from: closed.address)
        XCTAssertEqual(latest, .failure(.unreachable), "连不上")
    }

    /// 仓库改名以后，GitHub 会让人转到同一台主机上的新地址。不跟的话，改名以前装的就再也查不到。
    func testFollowsARedirectOnTheSameHost() async throws {
        let gitHub = try FakeGitHub([answer("301 Moved Permanently", headers: ["Location: /repositories/1/releases/latest"]), answer("200 OK", body: release)])
        let latest = await PublishedRelease.latest(from: gitHub.address)
        XCTAssertEqual(latest, .success(.sample("0.9.1")))
        XCTAssertEqual(gitHub.requests.map(\.first), ["GET /latest HTTP/1.1", "GET /repositories/1/releases/latest HTTP/1.1"])
        XCTAssertEqual(Set(gitHub.requests[1].dropFirst()), Set(gitHub.requests[0].dropFirst()), "转过去也不多带什么")
    }

    /// 说好了只问 GitHub，叫人去别处的一律不跟。
    func testDoesNotFollowARedirectElsewhere() async throws {
        let gitHub = try FakeGitHub([answer("302 Found", headers: ["Location: http://localhost:9/elsewhere"])])
        let latest = await PublishedRelease.latest(from: gitHub.address)
        XCTAssertEqual(latest, .failure(.unreadable), "跟过去的话会是「连不上」")

        // 只建出来，从不开始，所以什么都没发。
        let task = URLSession.shared.dataTask(with: PublishedRelease.queryAddress), response = HTTPURLResponse()
        for (address, isFollowed) in [("https://api.github.com/repositories/1/releases/latest", true), ("http://api.github.com/repositories/1/releases/latest", false), ("https://evil.example/latest", false),
                                      ("https://api.github.com.evil.example/latest", false), ("https://api.github.com@evil.example/latest", false), ("file:///etc/hosts", false)] {
            let next = await StaysOnSameHost().urlSession(.shared, task: task, willPerformHTTPRedirection: response, newRequest: URLRequest(url: try XCTUnwrap(URL(string: address))))
            XCTAssertEqual(next?.url?.absoluteString, isFollowed ? address : nil, address)
        }
    }
}

/// 只在本机听的假 GitHub：来一个连接，按顺序给一个回答，记下对方说的每一行。
private final class FakeGitHub: Sendable {
    private struct Heard { var requests: [[String]] = [], isCutOff = false }

    let address: URL
    private let heard: Shared

    private final class Shared: Sendable { let state = Mutex(Heard()) }

    var requests: [[String]] { heard.state.withLock { $0.requests } }
    /// 话没说完，对方就挂断了。
    var isCutOff: Bool { heard.state.withLock { $0.isCutOff } }

    /// - Parameters:
    ///   - answers: 每个连接的回答，nil 是一直不回答。都答完就不再听了。
    ///   - isEndless: 答完以后一直说废话，直到对方挂断。
    init(_ answers: [[UInt8]?], isEndless: Bool = false) throws {
        let listener = socket(AF_INET, SOCK_STREAM, 0), heard = Shared()
        self.heard = heard
        var port: UInt16 = 0
        for _ in 0..<50 {
            port = .random(in: 20_000..<45_000)
            var local = sockaddr_in()
            (local.sin_family, local.sin_port, local.sin_addr.s_addr) = (sa_family_t(AF_INET), port.bigEndian, INADDR_LOOPBACK.bigEndian)
            if withUnsafePointer(to: &local, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(listener, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 } }) { break }
            port = 0
        }
        guard port != 0, listen(listener, 8) == 0 else { throw POSIXError(.EADDRINUSE) }
        address = URL(string: "http://127.0.0.1:\(port)/latest")!
        Thread.detachNewThread {
            var silent: [Int32] = []
            for answer in answers {
                let connection = accept(listener, nil, nil)
                guard connection >= 0 else { break }
                var yes: Int32 = 1
                setsockopt(connection, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
                var request: [UInt8] = [], buffer = [UInt8](repeating: 0, count: 4_096)
                while !request.suffix(4).elementsEqual("\r\n\r\n".utf8) {
                    let count = read(connection, &buffer, buffer.count)
                    guard count > 0 else { break }
                    request += buffer[..<count]
                }
                heard.state.withLock { $0.requests.append(String(decoding: request, as: UTF8.self).split(separator: "\r\n").map(String.init)) }
                guard let answer else {
                    silent.append(connection)
                    continue
                }
                func say(_ bytes: [UInt8]) -> Bool {
                    var sent = 0
                    while sent < bytes.count {
                        let count = bytes[sent...].withUnsafeBytes { write(connection, $0.baseAddress, $0.count) }
                        guard count > 0 else { return false }
                        sent += count
                    }
                    return true
                }
                var isListening = say(answer)
                while isEndless, isListening { isListening = say(Array(repeating: UInt8(ascii: "a"), count: 65_536)) }
                if !isListening { heard.state.withLock { $0.isCutOff = true } }
                close(connection)
            }
            close(listener)
            // 不回答的那几个等对方自己放弃。
            for connection in silent {
                var byte: UInt8 = 0
                _ = read(connection, &byte, 1)
                close(connection)
            }
        }
    }
}

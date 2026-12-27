import PeaceDeskCore
import PeaceDeskLink
import Foundation
import XCTest
@testable import PeaceDeskControlKit

/// 「反馈问题…」要拷的文字。人会把它贴到网上，谁都看得到。
@MainActor final class ProblemReportTests: XCTestCase {
    private let mac = ReportedMac(version: "1.2", system: "macOS 26.7.1", model: "Mac16,5", chip: "Apple M4 Max")
    private let folder = FileManager.default.temporaryDirectory.appending(path: "peacedesk-report-\(UUID().uuidString)")
    private var log: LinkLog { LinkLog(url: folder.appending(path: "link.log")) }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }

    private func session(_ host: SavedHost, _ phase: ConnectionPhase = .connected) -> RemoteSessionModel {
        let session = RemoteSessionModel(id: host.id, hostName: host.name)
        (session.phase, session.hostVersion, session.hostSystem, session.macModel) = (phase, "1.2", "Mac mini · macOS 26.4", "Mac16,10")
        return session
    }

    func testItSaysBothVersionsAndHowTheLastConnectionsWent() {
        let host = SavedHost.sample(1, "书房的 Mac mini"), model = ControllerModel()
        model.hosts = [host]
        model.sessions[host.id] = session(host)
        log.append("2026-12-27T09:58:40+0800  私有网络  首帧 -  断线 0 次  最长 -  往返中位数 -  P95 -")
        log.append("2026-12-27T10:02:11+0800  局域网  首帧 812 毫秒  断线 1 次  最长 3.0 秒  往返中位数 3.2 毫秒  P95 5.0 毫秒  结束 这边断开的")
        XCTAssertEqual(ProblemReport.text(on: mac, about: model, recent: log.recentLinks()), """
        这台 Mac：PeaceDesk 1.2，macOS 26.7.1，Mac16,5，Apple M4 Max
        那台 Mac：PeaceDeskHost 1.2，macOS 26.4，Mac16,10，连着

        最近的连接，最新的在最上面：
        12 月 27 日 10:02  这边断开的  局域网  首帧 812 毫秒  断线 1 次  最长 3.0 秒  往返中位数 3.2 毫秒  P95 5.0 毫秒
        12 月 27 日 09:58  私有网络  首帧 -  断线 0 次  最长 -  往返中位数 -  P95 -

        """)
    }

    /// 一次都没连上过，日志里就什么都没有。这时最要紧的是连不上的原因。
    func testAWindowThatNeverConnectedSaysWhy() {
        let host = SavedHost.sample(1, "书房的 Mac mini"), model = ControllerModel(), session = RemoteSessionModel(id: host.id, hostName: host.name)
        (session.phase, session.unreachableReason) = (.ended(.unreachable), .hostNotRunning)
        model.hosts = [host]
        model.sessions[host.id] = session
        XCTAssertEqual(ProblemReport.text(on: mac, about: model, recent: []), """
        这台 Mac：PeaceDesk 1.2，macOS 26.7.1，Mac16,5，Apple M4 Max
        那台 Mac：PeaceDeskHost 版本不知道，系统不知道，机型不知道，断了没连回来，它开着，PeaceDeskHost 没接受连接

        还没有连接的记录。

        """)
    }

    /// 开着窗口的才写，有好几台就编上号。一个都没开着，写最近连过的那台。
    func testItTellsTheMacsApartWithoutTheirNames() {
        var study = SavedHost.sample(1, "书房的 Mac mini", minutesAgo: 90), bedroom = SavedHost.sample(2, "卧室的 MacBook Air", minutesAgo: 5)
        (study.macModel, bedroom.macModel, bedroom.hostVersion) = ("Mac16,10", "Mac16,12", "1.2")
        let model = ControllerModel()
        model.hosts = [study, bedroom, .sample(3, "从没连过的")]
        func others() -> [Substring] { ProblemReport.text(on: mac, about: model, recent: []).split(separator: "\n").filter { $0.hasPrefix("那台 Mac") } }
        XCTAssertEqual(others(), ["那台 Mac：PeaceDeskHost 1.2，系统不知道，Mac16,12"])
        model.sessions = [study.id: session(study), bedroom.id: session(bedroom, .connecting)]
        XCTAssertEqual(others(), ["那台 Mac 1：PeaceDeskHost 1.2，macOS 26.4，Mac16,10，连着", "那台 Mac 2：PeaceDeskHost 1.2，macOS 26.4，Mac16,10，正在连"])
        model.hosts = []
        model.sessions = [:]
        XCTAssertEqual(others(), [])
    }

    func testOnlyTheLastFortyLinesAreCopied() {
        for minute in 0..<60 { log.append("2026-12-27T10:\(String(format: "%02d", minute)):00+0800  局域网  首帧 812 毫秒  断线 0 次  最长 -  往返中位数 3.2 毫秒  P95 5.0 毫秒  结束 这边断开的") }
        let links = log.recentLinks()
        XCTAssertEqual(links.count, 40)
        XCTAssertTrue(links.first!.text.hasPrefix("12 月 27 日 10:59"))
        XCTAssertTrue(links.last!.text.hasPrefix("12 月 27 日 10:20"))
    }

    // MARK: 不能带出去的

    private static let secrets = ["张三", "zhangsan", "zhang.san@example.com", "example.com", "书房", "公司", "192.0.2.10", "192.0.2.77", "100.64.0.12", "fd7a:115c", "2001:db8", "study.tail1234.ts.net", "ssh-ed25519", "C02ZX0ABCDEF", "+0800"]

    /// 每一个放得下文字的地方都塞上假的名字、地址、用户名和邮箱，走遍每一种状态，拷出来的一个都不能有。
    func testNothingPersonalIsEverCopied() {
        var study = SavedHost(peer: PairedPeer(id: .sample(1), name: "张三 书房的 Mac mini", certificate: Data("zhang.san@example.com".utf8), pairedAt: .now), addresses: ["192.0.2.10", "study.tail1234.ts.net"],
                              lastAddress: "100.64.0.12", lastConnectedAt: .now, terminal: TerminalAccess(userName: "zhangsan", hostKeys: ["ssh-ed25519 AAAA zhangsan"], isRemoteLoginOn: true, isKeyAuthorized: true))
        (study.givenName, study.macModel, study.learnedAddresses) = ("张三的电脑", "张三16,10", ["fd7a:115c:a1e0::1"])
        let office = SavedHost.sample(2, "随身的 MacBook Pro", addresses: ["192.0.2.77"], lastAddress: "192.0.2.77", minutesAgo: 3), model = ControllerModel()
        model.hosts = [study, office]
        model.nearby = [NearbyHost(id: .sample(3), name: "张三的 iMac")]
        model.pairing = .comparing(code: "481926", hostName: "张三的 iMac")

        for line in [
            "2026-12-27T10:02:11+0800 开始控制 设备「张三的 MacBook Pro」 来源「192.0.2.10」",
            "2026-12-27T10:02:12+0800  局域网  首帧 812 毫秒  断线 1 次  最长 3.0 秒  往返中位数 3.2 毫秒  P95 5.0 毫秒  结束 张三断开的",
            "2026-12-27T10:02:13+0800  局域网  首帧 812 毫秒  断线 1 次  最长 3.0 秒  往返中位数 3.2 毫秒  P95 5.0 毫秒  192.0.2.10",
            "2026-12-27T10:02:14+0800  张三的 MacBook Pro  首帧 812 毫秒  断线 1 次  最长 3.0 秒  往返中位数 3.2 毫秒  P95 5.0 毫秒",
            "zhang.san@example.com  局域网  首帧 812 毫秒  断线 1 次  最长 3.0 秒  往返中位数 3.2 毫秒  P95 5.0 毫秒",
            "2026-12-27T10:02:15+0800  局域网  首帧 zhangsan 毫秒  断线 1 次  最长 3.0 秒  往返中位数 3.2 毫秒  P95 5.0 毫秒",
            "study.tail1234.ts.net\r2026-12-27T10:02:16+0800  局域网  首帧 812 毫秒  断线 1 次  最长 3.0 秒  往返中位数 3.2 毫秒  P95 5.0 毫秒",
            "2026-12-27T10:02:17+0800  局域网  首帧 812 毫秒  断线 1 次  最长 3.0 秒  往返中位数 3.2 毫秒  P95 5.0 毫秒  结束 那边断开的",
        ] { log.append(line) }
        let links = log.recentLinks()
        XCTAssertEqual(links.map(\.text), ["12 月 27 日 10:02  那边断开的  局域网  首帧 812 毫秒  断线 1 次  最长 3.0 秒  往返中位数 3.2 毫秒  P95 5.0 毫秒"], "只有最后一行是我们写得出来的")

        let session = RemoteSessionModel(id: study.id, hostName: "张三 书房的 Mac mini")
        (session.hostVersion, session.hostSystem, session.macModel) = ("192.0.2.10", "张三的 Mac mini · macOS 192.0.2.10", "C02ZX0ABCDEF")
        (session.notice, session.inputSource, session.terminal) = ("没能连上 zhangsan@192.0.2.10", "张三输入法", study.terminal)
        (session.route, session.privateNetworkAddresses) = (ConnectionRoute(kind: .privateNetwork, address: "100.64.0.12"), ["fd7a:115c:a1e0::1"])
        session.displays = [DisplayInfo(id: 1, name: "张三的显示器", width: 3_024, height: 1_964, refreshRate: 60, scale: 2, isMain: true, isVirtual: false, supportsHDR: false)]
        session.hostCall = .failed("zhangsan@192.0.2.10 没有回音")
        let endings: [ConnectionEnd] = [.disconnected, .byHost(.takenOver(by: "张三的 MacBook Pro", address: "2001:db8::7", at: .now)), .byHost(.unpaired), .byHost(.stoppedAtHost), .byHost(.hostQuit), .byHost(.versionMismatch(host: 9)),
                                        .asleep, .shutDown, .unreachable, .localNetworkDenied, .refused, .notAuthenticated, .realtimeBlocked, .hostLocalNetworkDenied]
        for sessions in [[:], [study.id: session]] {
            model.sessions = sessions
            for reason in [nil, UnreachableReason.offline, .noPrivateNetwork, .privateAddressUnknown, .hostNotRunning, .portBlocked, .silent] {
                for phase in [ConnectionPhase.connecting, .connected, .reconnecting(since: .now)] + endings.map(ConnectionPhase.ended) {
                    (session.unreachableReason, session.phase) = (reason, phase)
                    let text = ProblemReport.text(on: mac, about: model, recent: links)
                    XCTAssertTrue(text.hasPrefix("这台 Mac：PeaceDesk 1.2，macOS 26.7.1，Mac16,5，Apple M4 Max\n那台 Mac：PeaceDeskHost 版本不知道，系统不知道，机型不知道"), text)
                    for secret in Self.secrets { XCTAssertFalse(text.localizedCaseInsensitiveContains(secret), "「\(secret)」在里面：\n\(text)") }
                }
            }
        }
    }
}

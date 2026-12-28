import AppKit
import PeaceDeskCore
import PeaceDeskLink
import XCTest
@testable import PeaceDeskControlKit

/// 快捷网址点开以后：找到是哪一台，问一句，再去连。
@MainActor final class QuickLinkDeskTests: XCTestCase {
    private let study = SavedHost.sample(1, "书房的 Mac mini", minutesAgo: 90), livingRoom = SavedHost.sample(2, "客厅的 MacBook Air")
    private let did = Recorder<ControllerAction>()
    private var asked: [QuickLinkQuestion] = []
    private var answer: (@MainActor (QuickLinkDesk.Answer) -> Void)?
    /// 「我的 Mac」每次被带到前面时，顶上写的话。
    private var shown: [String?] = []
    private var hasOpenWindow = true
    private lazy var model = {
        let model = ControllerModel { [did] in did.record($0) }
        model.hosts = [study, livingRoom]
        return model
    }()
    private lazy var desk = QuickLinkDesk(ask: { [unowned self] question, answer in
        asked.append(question)
        self.answer = answer
    }, hasOpenWindow: { [unowned self] in hasOpenWindow }, showDevices: { [unowned self] in shown.append($0) })

    override func setUp() async throws { Offscreen.prepare() }

    private func open(_ rest: String...) { desk.open(rest.map { URL(string: "\(QuickLink.scheme)://\($0)")! }) }

    private func session(_ phase: ConnectionPhase, of host: SavedHost) {
        let session = RemoteSessionModel(id: host.id, hostName: host.name)
        session.phase = phase
        model.sessions[host.id] = session
    }

    // MARK: 先问一句

    /// 任何网页都能让浏览器打开网址，连上又会把正在用那台 Mac 的人顶掉。
    func testNothingIsConnectedUntilThePersonAgrees() {
        desk.start(model)
        open("connect/书房的 MAC MINI")
        XCTAssertEqual(asked, [QuickLinkQuestion(action: .connect, hostName: "书房的 Mac mini", canBeTrusted: false)], "说的是列表里的名字，不是网址里写的")
        XCTAssertEqual(did.take(), [])
        answer?(.agreed(trusts: false))
        XCTAssertEqual(did.take(), [.connect(study.id)])
        XCTAssertEqual(shown, [])
        open("terminal/\(livingRoom.id)")
        XCTAssertEqual(asked.last, QuickLinkQuestion(action: .terminal, hostName: "客厅的 MacBook Air", canBeTrusted: true))
        answer?(.cancelled)
        XCTAssertEqual(did.take(), [])
        open("terminal/\(livingRoom.id)")
        answer?(.agreed(trusts: false))
        XCTAssertEqual(did.take(), [.openTerminal(livingRoom.id)])
        XCTAssertEqual(asked.count, 3, "没说不用问，就每次都问")
    }

    func testItStopsAskingAboutAMacOnceToldTo() {
        desk.start(model)
        open("connect/\(study.id)")
        answer?(.agreed(trusts: true))
        XCTAssertEqual(did.take(), [.setTrustsQuickLinks(study.id, true), .connect(study.id)])
        model.hosts[0].trustsQuickLinks = true
        open("connect/\(study.id)", "terminal/\(study.id)")
        XCTAssertEqual(did.take(), [.connect(study.id), .openTerminal(study.id)])
        XCTAssertEqual(asked.count, 1)
        // 按那台 Mac 记住，别的还是要问。
        open("connect/\(livingRoom.id)")
        XCTAssertEqual(asked.count, 2)
        answer?(.cancelled)
        // 反悔了，又开始问。
        model.hosts[0].trustsQuickLinks = false
        open("connect/\(study.id)")
        XCTAssertEqual(asked.count, 3)
    }

    /// 名字谁都猜得中：网页上的陌生人写一个「Mac mini」，就能不经人答应把正在用它的人顶掉。
    func testAGuessedNameIsAskedAboutEvenIfThatMacIsTrusted() {
        desk.start(model)
        model.hosts[0].trustsQuickLinks = true
        for (count, action) in ["connect", "terminal"].enumerated() {
            open("\(action)/书房的 Mac mini")
            XCTAssertEqual(asked.count, count + 1)
            XCTAssertEqual(asked.last?.canBeTrusted, false, "也不能从这一句里勾上不再问")
            XCTAssertEqual(did.take(), [])
            answer?(.cancelled)
        }
    }

    /// 网页一秒能打开几百个。
    func testOnlyOneQuestionIsAskedAtATime() {
        desk.start(model)
        model.hosts[1].trustsQuickLinks = true
        open("connect/\(study.id)", "connect/\(study.id)", "terminal/\(study.id)")
        for _ in 0..<300 { open("connect/\(study.id)", "connect/\(livingRoom.id)", "connect/没有这台", "看不懂") }
        XCTAssertEqual(asked.count, 1)
        XCTAssertEqual(did.take(), [])
        XCTAssertEqual(shown, [])
        answer?(.agreed(trusts: false))
        XCTAssertEqual(did.take(), [.connect(study.id)], "答的是问的那一个")
        open("terminal/\(study.id)")
        XCTAssertEqual(asked.count, 2, "答完了才接着理")
    }

    /// 已经连着的只是把窗口带到前面，谁也不会被顶掉。
    func testAMacThatIsAlreadyOpenIsJustBroughtForward() {
        desk.start(model)
        for phase in [ConnectionPhase.connecting, .connected, .reconnecting(since: .now)] {
            session(phase, of: study)
            open("connect/\(study.id)")
            XCTAssertEqual(did.take(), [.connect(study.id)], "\(phase)")
        }
        XCTAssertEqual(asked, [])
        // 断了以后窗口可能还开着，再连就是一次新的。
        session(.ended(.unreachable), of: study)
        open("connect/\(study.id)")
        XCTAssertEqual(asked.count, 1)
        answer?(.cancelled)
        // 开着画面不等于开着终端。
        session(.connected, of: study)
        open("terminal/\(study.id)")
        XCTAssertEqual(asked.last?.action, .terminal)
    }

    func testATerminalThatIsAlreadyOpenIsJustBroughtForward() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "peacedesk-link-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }
        let agent = try SSHAgent(key: .temporary(), in: folder)
        // 只做出来，不显示，也就不会去连。
        let window = TerminalWindowController(host: study.id, hostName: study.name, agent: agent, sshPath: "/usr/bin/false", pasteboard: NSPasteboard(name: .init("peacedesk-test-\(UUID().uuidString)")),
                                              allowsClipboardWrite: { false }, makeShell: { _ in throw LinkError.closed })
        desk.start(model)
        open("terminal/\(study.id)")
        XCTAssertEqual(did.take(), [.openTerminal(study.id)])
        XCTAssertEqual(asked, [])
        window.close()
        agent.stop()
        open("terminal/\(study.id)")
        XCTAssertEqual(asked.count, 1)
    }

    // MARK: 连不了的说清楚

    func testAMacThatIsNotOnTheListIsNeverContacted() {
        desk.start(model)
        // 就在附近、还没配对的也一样，不能从网址开始配对。
        model.nearby = [NearbyHost(id: .sample(9), name: "卧室的 iMac")]
        open("connect/卧室的 iMac")
        open("terminal/\(DeviceID.sample(9))")
        XCTAssertEqual(did.take(), [])
        XCTAssertEqual(asked, [])
        XCTAssertEqual(shown.count, 2)
        XCTAssertEqual(shown[0]?.hasPrefix("配对过的 Mac 里没有叫「卧室的 iMac」的。"), true, "\(shown)")
        XCTAssertEqual(shown[0]?.contains("「⋯」"), true)
        // 一台都没有的时候，窗口里没有「⋯」。
        model.hosts = []
        open("connect/书房的 Mac mini")
        XCTAssertEqual(shown.last, "配对过的 Mac 里没有叫「书房的 Mac mini」的。")
        open("remove/书房的 Mac mini")
        XCTAssertEqual(shown.last, "看不懂这个快捷网址。")
    }

    /// 网址里写的是别人的话，再长也不能把窗口撑坏。
    func testAnEndlessNameIsCutShort() throws {
        desk.start(model)
        open("connect/" + String(repeating: "长", count: 300))
        let said = try XCTUnwrap(shown.last ?? nil)
        XCTAssertTrue(said.contains("长…」"), said)
        XCTAssertLessThan(said.count, 100)
    }

    func testTwoMacsWithTheSameNameAreLeftToThePerson() {
        desk.start(model)
        model.hosts = [.sample(3, "Mac mini"), .sample(4, "Mac mini"), study]
        open("connect/mac mini")
        XCTAssertEqual(did.take(), [])
        XCTAssertEqual(asked, [])
        XCTAssertEqual(shown.count, 1)
        XCTAssertEqual(shown[0]?.hasPrefix("有 2 台 Mac 都叫「Mac mini」"), true, "\(shown)")
    }

    // MARK: 点网址打开应用

    /// 点网址启动应用时，网址比「启动完成」先到，名单还没读出来。
    func testLinksThatArriveBeforeTheListIsReadWait() {
        open("connect/\(study.id)")
        XCTAssertEqual(asked, [])
        XCTAssertEqual(shown, [], "名单还没读出来，不能说没有这台")
        XCTAssertTrue(desk.start(model))
        XCTAssertEqual(asked, [QuickLinkQuestion(action: .connect, hostName: "书房的 Mac mini", canBeTrusted: true)])
        answer?(.agreed(trusts: false))
        XCTAssertEqual(did.take(), [.connect(study.id)])
    }

    /// 打开的是磁盘映像里的那一份，它让装好的那一份接着跑。网址要跟着过去，不能丢。
    func testLinksThatArriveEarlyCanBeHandedToAnotherCopy() {
        open("connect/\(study.id)", "看不懂")
        XCTAssertEqual(desk.takeWaiting().map(\.absoluteString), ["\(QuickLink.scheme)://connect/\(study.id)", "\(QuickLink.scheme)://看不懂"].map { URL(string: $0)!.absoluteString })
        XCTAssertEqual(desk.takeWaiting(), [], "只交一次")
        XCTAssertFalse(desk.start(model))
        XCTAssertEqual(asked, [])
    }

    /// 平常打开应用会直接连上唯一的那台。点网址打开的不行：可能只要开终端，可能是网页发来的、人会取消，也可能根本看不懂。
    func testALinkThatOpenedTheAppDecidesWhatToOpen() {
        XCTAssertFalse(desk.start(model), "平常打开的，照旧")
        for link in ["connect/\(study.id)", "terminal/书房的 Mac mini", "connect/没有这台", "看不懂"] {
            let desk = QuickLinkDesk(ask: { $1(.cancelled) }, hasOpenWindow: { false }, showDevices: { [unowned self] in shown.append($0) })
            shown = []
            desk.open([URL(string: "\(QuickLink.scheme)://\(link)")!])
            XCTAssertTrue(desk.start(model), link)
            XCTAssertEqual(shown.count, 1, "没去连，就要有「我的 Mac」：\(link)")
        }
        XCTAssertEqual(did.take(), [])
    }

    /// 应用开着却一个窗口都没有，像是坏了。
    func testThereIsAlwaysAWindowInTheEnd() {
        hasOpenWindow = false
        open("connect/\(study.id)")
        desk.start(model)
        XCTAssertEqual(shown, [], "正问着，先不急")
        answer?(.cancelled)
        XCTAssertEqual(shown, [nil])
        // 答应了也可能开不出来，例如没连过的 Mac 开不了终端。
        open("terminal/\(study.id)")
        answer?(.agreed(trusts: false))
        XCTAssertEqual(shown, [nil, nil])
        model.hosts[0].trustsQuickLinks = true
        open("terminal/\(study.id)")
        XCTAssertEqual(shown, [nil, nil, nil])
        hasOpenWindow = true
        open("terminal/\(study.id)")
        XCTAssertEqual(shown.count, 3)
    }

    // MARK: 弹窗

    func testTheQuestionSaysWhatWillHappen() {
        let connect = QuickLinkQuestion(action: .connect, hostName: "书房的\nMac\u{202E} mini", canBeTrusted: true).makeAlert(), terminal = QuickLinkQuestion(action: .terminal, hostName: "书房的 Mac mini", canBeTrusted: true).makeAlert()
        XCTAssertEqual([connect.messageText, terminal.messageText], ["连上「书房的Mac mini」？", "打开「书房的 Mac mini」的终端？"])
        XCTAssertEqual([connect, terminal].map { $0.buttons.map(\.title) }, [["连接", "取消"], ["打开", "取消"]])
        for alert in [connect, terminal] {
            XCTAssertTrue(alert.showsSuppressionButton)
            XCTAssertEqual(alert.suppressionButton?.title, "以后打开这个快捷网址时不再问")
            XCTAssertEqual(alert.suppressionButton?.state, .off)
            XCTAssertFalse(alert.informativeText.contains("快捷方式"), "同一个框里，下面那一行叫它快捷网址")
        }
        let guessed = QuickLinkQuestion(action: .connect, hostName: "书房的 Mac mini", canBeTrusted: false).makeAlert()
        XCTAssertFalse(guessed.showsSuppressionButton)
        XCTAssertTrue(guessed.informativeText.contains("「⋯」里拷一个快捷网址"), "不能勾，要说怎么才能不再问")
        XCTAssertTrue(connect.informativeText.contains("断开"), "会顶掉别人，要先说")
        XCTAssertFalse(terminal.informativeText.contains("断开"), "开终端不影响画面")
    }

    /// 框是突然弹出来的，人可能正在远程画面里打字，那一下回车不能算作答应。
    func testAKeyMeantForSomethingElseDoesNotAgree() {
        for action in [QuickLink.Action.connect, .terminal] {
            XCTAssertEqual(QuickLinkQuestion(action: action, hostName: "书房的 Mac mini", canBeTrusted: true).makeAlert().buttons.map(\.keyEquivalent), ["", "\u{1B}"])
        }
    }

    /// 没有人答的话，框会一直开着。这时这台 Mac 也要能注销、重启，PeaceDesk 也要退得出去。
    func testAnUnansweredQuestionDoesNotKeepTheMacFromRestarting() {
        for canBeTrusted in [true, false] {
            XCTAssertFalse(QuickLinkQuestion(action: .connect, hostName: "书房的 Mac mini", canBeTrusted: canBeTrusted).makeAlert().window.preventsApplicationTerminationWhenModal)
        }
    }
}

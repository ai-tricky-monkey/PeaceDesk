import AppKit
import PeaceDeskCore
import PeaceDeskLink
import SwiftUI
import XCTest
@testable import PeaceDeskControlKit

/// 快捷网址在「我的 Mac」里的样子：从「⋯」拷走，没连成时说为什么。
@MainActor final class QuickLinkEntryTests: XCTestCase {
    private let did = Recorder<ControllerAction>()
    private let study = SavedHost.sample(1, "书房的 Mac mini", addresses: ["100.64.0.12"], minutesAgo: 90)
    private lazy var model = {
        let model = ControllerModel { [did] in did.record($0) }
        model.hosts = [study]
        return model
    }()

    override func setUp() async throws { Offscreen.prepare() }

    // MARK: 「⋯」

    private func menu(_ host: SavedHost) -> Offscreen { Offscreen(VStack { HostMenu(host: host, state: DevicesWindowState(model: model)) }, width: 260) }

    func testTheLinkIsCopiedFromTheMenu() throws {
        let copy = try XCTUnwrap(menu(study).buttons.first { $0.label.contains("拷贝快捷网址") })
        XCTAssertTrue(copy.label.contains("书签") && copy.label.contains("快捷指令"), "不说能放哪儿，人不知道拷来做什么：\(copy.label)")
        _ = copy.press()
        XCTAssertEqual(did.take(), [.copyQuickLink(study.id)])
    }

    /// 勾过「不再问」的，要有个地方改回来。没勾过的不列，免得让人琢磨。
    func testNotAskingCanBeTakenBack() throws {
        func toggle(_ host: SavedHost) -> Offscreen.Element? { menu(host).elements.first { $0.role == "AXCheckBox" && $0.label == "打开它的快捷网址时不再问" } }
        XCTAssertNil(toggle(study))
        for trusts in [true, false] {
            var host = study
            host.trustsQuickLinks = trusts
            _ = try XCTUnwrap(toggle(host)).press()
            XCTAssertEqual(did.take(), [.setTrustsQuickLinks(study.id, !trusts)])
        }
    }

    // MARK: 真的拷走、真的记住

    func testWhatWasAgreedIsKeptWithThatMac() throws {
        var copied: [String] = []
        let folder = FileManager.default.temporaryDirectory.appending(path: "peacedesk-links-\(UUID().uuidString)"), book = try HostBook(url: nil)
        try book.add(study.peer, address: "100.64.0.12")
        let runtime = ControllerRuntime(book: book, system: .init(
            computerName: "这台 Mac", unlockIdentity: { throw LinkError.closed }, isAccessibilityGranted: { false }, requestAccessibility: {}, open: { _ in }, copy: { copied.append($0) }, showFailure: { XCTFail($0) },
            show: { _ in }, showDevices: {}, capturesSystemShortcuts: false, saveCapturesSystemShortcuts: { _ in }), terminals: RemoteTerminals(folder: folder))
        runtime.model.perform(.copyQuickLink(study.id))
        XCTAssertEqual(copied, [QuickLink.address(of: study.id)])

        XCTAssertNil(book[study.id]?.trustsQuickLinks)
        runtime.model.perform(.setTrustsQuickLinks(study.id, true))
        XCTAssertEqual(book[study.id]?.trustsQuickLinks, true)
        XCTAssertEqual(runtime.model.hosts, book.hosts, "下一个网址马上就按新的来")
        XCTAssertEqual(try JSONDecoder().decode([SavedHost].self, from: JSONEncoder().encode(book.hosts)), book.hosts)
        // 旧版存下的没有这一项。
        let old = try JSONEncoder().encode(study)
        XCTAssertFalse(String(decoding: old, as: UTF8.self).contains("trustsQuickLinks"))
        XCTAssertNil(try JSONDecoder().decode(SavedHost.self, from: old).trustsQuickLinks)
        // 删掉再配对，就是一台新的，重新问。
        runtime.model.perform(.removeHost(study.id))
        try book.add(study.peer, address: "100.64.0.12")
        XCTAssertNil(book[study.id]?.trustsQuickLinks)
    }

    // MARK: 窗口顶上的一条

    func testWhyALinkDidNotWorkIsSaidFirst() {
        let controller = ControllerWindowController(model: model, privateNetworkAddresses: { [] }), screen = Offscreen(controller.window!)
        XCTAssertTrue(screen.says("不在家的话"))
        model.isLocalNetworkDenied = true
        controller.state.linkProblem = "配对过的 Mac 里没有叫「客厅」的。"
        screen.settle()
        XCTAssertTrue(screen.says("配对过的 Mac 里没有叫「客厅」的。"))
        XCTAssertFalse(screen.says("没给「本地网络」授权"), "一次只说一件")
        // 正在配对也要说：窗口跳出来却什么都没变，人会以为没点上。
        controller.state.pairByAddress()
        screen.settle()
        XCTAssertEqual(controller.state.page, .pairing)
        XCTAssertTrue(screen.says("配对过的 Mac 里没有叫「客厅」的。"))
    }

    /// 看过就收起来，不能留到下次打开。
    func testItIsGoneOnceThePersonMovesOn() {
        let controller = ControllerWindowController(model: model, privateNetworkAddresses: { ["100.64.0.5"] }), screen = Offscreen(controller.window!)
        controller.state.linkProblem = "配对过的 Mac 里没有叫「客厅」的。"
        screen.window.resignKey()
        XCTAssertNil(controller.state.linkProblem)
        controller.state.linkProblem = "配对过的 Mac 里没有叫「客厅」的。"
        controller.close()
        XCTAssertNil(controller.state.linkProblem)
    }
}

import AppKit
import PeaceDeskCore
import PeaceDeskLink
import XCTest
@testable import PeaceDeskControlKit

/// 右键点程序坞的图标，直接选连哪一台。
@MainActor final class DockMenuTests: XCTestCase {
    private let did = Recorder<ControllerAction>()
    private var devicesShown = 0
    private lazy var model = ControllerModel { [did] in did.record($0) }

    override func setUp() async throws { Offscreen.prepare() }

    /// 交给程序坞之前，系统会把每一项问一遍，勾是那时打上的。
    private func makeMenu() -> NSMenu {
        let menu = ControllerMenu.makeDockMenu(model: model) { [unowned self] in devicesShown += 1 }
        menu.update()
        return menu
    }

    private func titles(_ menu: NSMenu) -> [String] { menu.items.map { $0.isSeparatorItem ? "—" : $0.title } }

    private func open(_ host: SavedHost, _ phase: ConnectionPhase) {
        let session = RemoteSessionModel(id: host.id, hostName: host.name)
        session.phase = phase
        model.sessions[host.id] = session
    }

    func testTheMacsUsedLastComeFirst() {
        model.hosts = [.sample(1, "没连过的"), .sample(2, "昨天连的", minutesAgo: 1_440), .sample(3, "刚才连的", minutesAgo: 5)]
        XCTAssertEqual(titles(makeMenu()), ["刚才连的", "昨天连的", "没连过的", "—", "我的 Mac"])
        model.hosts = (1...20).map { .sample($0, "第 \($0) 台", minutesAgo: Double($0)) }
        XCTAssertEqual(titles(makeMenu()), (1...8).map { "第 \($0) 台" } + ["—", "我的 Mac"], "再多就到「我的 Mac」里找")
        model.hosts = []
        XCTAssertEqual(titles(makeMenu()), ["我的 Mac"], "一台都没有时不留一条孤零零的分隔线")
    }

    func testChoosingAMacConnectsIt() {
        let study = SavedHost.sample(1, "书房的 Mac mini", minutesAgo: 5), livingRoom = SavedHost.sample(2, "客厅的 MacBook Air")
        model.hosts = [livingRoom, study]
        let menu = makeMenu()
        menu.performActionForItem(at: menu.indexOfItem(withTitle: "客厅的 MacBook Air"))
        XCTAssertEqual(did.take(), [.connect(livingRoom.id)], "人自己选的，不用再问")
        menu.performActionForItem(at: menu.indexOfItem(withTitle: "我的 Mac"))
        XCTAssertEqual(devicesShown, 1)
        XCTAssertEqual(did.take(), [])
    }

    func testConnectedMacsAreTicked() {
        let hosts = (1...5).map { SavedHost.sample($0, "第 \($0) 台", minutesAgo: Double($0)) }
        model.hosts = hosts
        for (host, phase) in zip(hosts, [ConnectionPhase.connected, .connecting, .reconnecting(since: .now), .ended(.unreachable)]) { open(host, phase) }
        let items = makeMenu().items
        XCTAssertEqual(items.prefix(5).map(\.state), [.on, .off, .off, .off, .off])
        XCTAssertTrue(items.allSatisfy { $0.isEnabled || $0.isSeparatorItem })
    }

    /// 名字是对方报来的。
    func testStrangeNamesAreTamed() throws {
        model.hosts = [.sample(1, "书房\n的\u{202E} Mac", minutesAgo: 1), .sample(2, String(repeating: "长", count: 100_000))]
        let titles = titles(makeMenu())
        XCTAssertEqual(titles[0], "书房的 Mac")
        XCTAssertEqual(titles[1], String(repeating: "长", count: 40) + "…")
    }
}

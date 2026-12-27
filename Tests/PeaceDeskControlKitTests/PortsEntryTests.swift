import AppKit
import PeaceDeskCore
import PeaceDeskLink
import SwiftUI
import XCTest
@testable import PeaceDeskControlKit

/// 从哪里打开「端口映射」。旧版的那台 Mac 做不到，就没有这一项，点了也没有用。
@MainActor final class PortsEntryTests: XCTestCase {
    override func setUp() async throws { Offscreen.prepare() }

    func testTheRemoteWindowOffersItIfThatMacCan() throws {
        let asked = Recorder<SessionAction>(), session = RemoteSessionModel(id: .sample(1), hostName: "书房的 Mac mini") { asked.record($0) }
        session.phase = .connected
        let controller = RemoteWindowController(model: session, screenView: StandInPicture()), screen = Offscreen(try XCTUnwrap(controller.window))
        func more() throws -> NSMenu {
            let menu = try XCTUnwrap(screen.window.toolbar?.items.first { $0.itemIdentifier.rawValue == "更多" } as? NSMenuToolbarItem).menu
            menu.update()
            return menu
        }
        XCTAssertNil(try more().item(withTitle: "端口映射…"))
        session.abilities = [.forwardsPorts]
        screen.settle()
        let menu = try more()
        menu.performActionForItem(at: menu.indexOfItem(withTitle: "端口映射…"))
        XCTAssertEqual(asked.take(), [.showPorts])
    }

    /// 没连着的那台，看它上次怎么说的。
    func testTheListOffersItIfThatMacSaidItCan() {
        let did = Recorder<ControllerAction>(), state = DevicesWindowState(model: ControllerModel { did.record($0) })
        var host = SavedHost.sample(1, "书房的 Mac mini")
        for (canForward, isOffered) in [(nil, false), (false, true), (true, true)] as [(Bool?, Bool)] {
            host.terminal = TerminalAccess(userName: "me", hostKeys: [], isRemoteLoginOn: true, isKeyAuthorized: true, isForwardingAuthorized: canForward)
            let screen = Offscreen(VStack { HostMenu(host: host, state: state) }, width: 200)
            XCTAssertEqual(screen.buttonNames.contains("端口映射…"), isOffered)
            if isOffered { screen.press("端口映射…") }
        }
        XCTAssertEqual(did.take(), [.showPorts(host.id), .showPorts(host.id)])
        host.terminal = nil
        XCTAssertFalse(Offscreen(VStack { HostMenu(host: host, state: state) }, width: 200).buttonNames.contains("端口映射…"), "还没连过")
    }
}

import AppKit
import PeaceDeskCore
import PeaceDeskLink
import SwiftUI
import XCTest
@testable import PeaceDeskControlKit

/// 从别处一下连上要看的几样，各存一张图：程序坞的菜单、「⋯」、问的那句话、没连成时窗口顶上的一条。平时跳过，要看时设 `PEACEDESK_SHOTS=<文件夹>` 再跑。
@MainActor final class QuickLinkScreenshotTests: XCTestCase {
    private var study: SavedHost { host(1, "书房的 Mac mini", "Mac16,10", minutesAgo: 90) }
    private var livingRoom: SavedHost { host(2, "客厅的 MacBook Air", "Mac15,12", minutesAgo: 60 * 30) }
    private var longName: SavedHost { host(3, "工作室里那台名字特别特别长长到一行放不下还要再长一点点的 Mac Studio（二楼靠窗）", "Mac16,9") }

    override func setUp() async throws {
        try XCTSkipIf(Offscreen.shotsFolder == nil, "没设 PEACEDESK_SHOTS")
        Offscreen.prepare()
    }

    private func host(_ seed: UInt8, _ name: String, _ macModel: String, minutesAgo: Double? = nil) -> SavedHost {
        var host = SavedHost.sample(seed, name, addresses: ["100.64.0.12"], minutesAgo: minutesAgo)
        host.macModel = macModel
        return host
    }

    private func model(_ hosts: [SavedHost]) -> ControllerModel {
        let model = ControllerModel()
        model.hosts = hosts
        return model
    }

    // MARK: 问的那句话

    func testQuestions() {
        for (name, question, dark) in [
            ("connect", QuickLinkQuestion(action: .connect, hostName: study.name, canBeTrusted: true), false), ("connect-dark", .init(action: .connect, hostName: study.name, canBeTrusted: true), true),
            ("connect-by-name", .init(action: .connect, hostName: study.name, canBeTrusted: false), false), ("terminal", .init(action: .terminal, hostName: study.name, canBeTrusted: true), false),
            ("terminal-long-name-dark", .init(action: .terminal, hostName: longName.name, canBeTrusted: true), true),
        ] {
            let alert = question.makeAlert()
            alert.layout()
            Offscreen(alert.window, dark: dark).save("link-question-\(name)")
        }
    }

    // MARK: 菜单

    /// 菜单由系统来画，这里照着它的样子把每一行列出来看。
    private func save(_ menu: NSMenu, _ name: String, dark: Bool = false) {
        let rows = VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(menu.items.enumerated()), id: \.offset) { _, item in
                if item.isSeparatorItem {
                    Divider().padding(.vertical, 5).padding(.horizontal, 8)
                } else if !item.isHidden {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Image(systemName: "checkmark").font(.caption.bold()).opacity(item.state == .on ? 1 : 0).frame(width: 14)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(verbatim: item.title).foregroundStyle(item.isEnabled ? .primary : .tertiary)
                            if let subtitle = item.subtitle { Text(verbatim: subtitle).font(.subheadline).foregroundStyle(.secondary) }
                        }
                    }
                    .padding(.vertical, 3)
                }
            }
        }
        Offscreen(rows.fixedSize().padding(.vertical, 5).padding(.trailing, 16).padding(.leading, 6), width: 600, dark: dark).save(name)
    }

    func testDockMenu() {
        let model = model([longName, livingRoom, study]), session = RemoteSessionModel(id: study.id, hostName: study.name)
        session.phase = .connected
        model.sessions = [study.id: session]
        save(ControllerMenu.makeDockMenu(model: model) {}, "link-dock-menu")
        save(ControllerMenu.makeDockMenu(model: self.model([])) {}, "link-dock-menu-none-dark", dark: true)
    }

    func testMoreMenu() throws {
        var trusted = study
        trusted.trustsQuickLinks = true
        trusted.terminal = TerminalAccess(userName: "demo", hostKeys: [], isRemoteLoginOn: true, isKeyAuthorized: true, isForwardingAuthorized: true)
        for (name, host, dark) in [("new", study, false), ("trusted-dark", trusted, true)] {
            let screen = Offscreen(ControllerView(state: DevicesWindowState(model: model([host]))), width: 420, height: 420)
            let button = try XCTUnwrap(screen.find(NSPopUpButton.self)), menu = try XCTUnwrap(button.menu)
            // SwiftUI 要到菜单打开的那一刻才往里填，这里照系统打开时的做法叫它填，不真的弹出来。
            let fill = NSSelectorFromString("popUpButtonCell:willShowMenu:")
            if let filler = menu.delegate as? NSObject, filler.responds(to: fill) { _ = filler.perform(fill, with: button.cell, with: menu) }
            XCTAssertFalse(menu.items.isEmpty)
            save(menu, "link-more-menu-\(name)", dark: dark)
        }
    }

    // MARK: 没连成的时候

    func testProblems() {
        func save(_ name: String, _ hosts: [SavedHost], _ link: String, dark: Bool = false) {
            let controller = ControllerWindowController(model: model(hosts), privateNetworkAddresses: { ["100.64.0.5"] })
            let desk = QuickLinkDesk(ask: { _, _ in XCTFail("不该问") }, hasOpenWindow: { true }) { controller.state.linkProblem = $0 }
            desk.start(controller.state.model)
            desk.open([URL(string: "\(QuickLink.scheme)://\(link)")!])
            Offscreen(controller.window!, dark: dark).save("link-problem-\(name)")
        }
        save("unknown", [study], "connect/客厅的 iMac")
        save("unknown-long-dark", [study, livingRoom], "connect/" + String(repeating: "名字特别长的那一台", count: 30), dark: true)
        save("same-name", [host(4, "Mac mini", "Mac16,10", minutesAgo: 90), host(5, "Mac mini", "Mac14,3"), livingRoom], "connect/mac mini")
        save("nonsense-dark", [study], "remove/书房的 Mac mini", dark: true)
        save("nobody", [], "connect/书房的 Mac mini")
    }
}

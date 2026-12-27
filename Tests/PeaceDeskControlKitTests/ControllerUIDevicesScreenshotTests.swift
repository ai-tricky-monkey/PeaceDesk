import AppKit
import PeaceDeskCore
import PeaceDeskLink
import SwiftUI
import XCTest
@testable import PeaceDeskControlKit

/// 「我的 Mac」的每个状态存一张图，给人看。平时跳过，要看时设 `PEACEDESK_SHOTS=<文件夹>` 再跑。
@MainActor final class ControllerUIDevicesScreenshotTests: XCTestCase {
    override func setUp() async throws {
        try XCTSkipIf(Offscreen.shotsFolder == nil, "没设 PEACEDESK_SHOTS")
        Offscreen.prepare()
    }

    private func host(_ seed: UInt8, _ name: String, _ macModel: String? = nil, addresses: [String] = [], learned: [String]? = nil, minutesAgo: Double? = nil) -> SavedHost {
        var host = SavedHost.sample(seed, name, addresses: addresses, lastAddress: "192.0.2.10", minutesAgo: minutesAgo)
        (host.macModel, host.learnedAddresses) = (macModel, learned)
        return host
    }

    private var study: SavedHost { host(1, "书房的 Mac mini", "Mac16,10", learned: ["100.64.0.12"], minutesAgo: 90) }
    private var livingRoom: SavedHost { host(2, "客厅的 MacBook Air", "Mac15,12", addresses: ["100.64.0.13"], minutesAgo: 60 * 30) }
    private var office: SavedHost { host(3, "工作室里那台名字特别特别长长到一行放不下的 Mac Studio（二楼靠窗）", "Mac16,9") }
    private let bedroom = NearbyHost(id: .sample(9), name: "卧室的 iMac")

    private func model(_ hosts: [SavedHost] = [], nearby: [NearbyHost] = [], reach: [DeviceID: HostReach] = [:], change: (ControllerModel) -> Void = { _ in }) -> ControllerModel {
        let model = ControllerModel()
        (model.hosts, model.nearby, model.reach) = (hosts, nearby, reach)
        change(model)
        return model
    }

    private func near(_ host: SavedHost) -> NearbyHost { NearbyHost(id: host.id, name: host.name) }

    private func session(_ host: SavedHost, _ phase: ConnectionPhase) -> RemoteSessionModel {
        let session = RemoteSessionModel(id: host.id, hostName: host.name)
        session.phase = phase
        return session
    }

    private func save(_ name: String, _ model: ControllerModel, dark: Bool = false, isOnPrivateNetwork: Bool = true, wait: Double = 0, change: (DevicesWindowState) -> Void = { _ in }) {
        let controller = ControllerWindowController(model: model, privateNetworkAddresses: { isOnPrivateNetwork ? ["100.64.0.5"] : [] })
        change(controller.state)
        let screen = Offscreen(controller.window!, dark: dark)
        screen.wait(upTo: wait)
        screen.save(name)
    }

    func testOneMac() {
        save("one-nearby", model([study], nearby: [near(study)]))
        save("one-private-network-dark", model([study], reach: [study.id: .reachable]), dark: true)
        save("one-silent", model([study], reach: [study.id: .silent]))
        save("one-host-not-running", model([study], reach: [study.id: .hostNotRunning]))
        save("one-in-use-dark", model([study]) { $0.sessions = [self.study.id: self.session(self.study, .connected)] }, dark: true)
        save("one-pair-again", model([study]) { $0.sessions = [self.study.id: self.session(self.study, .ended(.refused))] })
        save("one-unknown-model", model([host(4, "实验室的 MacBook Pro")]))
        save("one-not-tried-yet", model([study]))
        save("one-long-name-dark", model([office], nearby: [near(office)]), dark: true)
        for (look, dark) in [("", false), ("-dark", true)] {
            save("one-with-neighbour" + look, model([study], nearby: [near(study), bedroom]), dark: dark)
            save("one-not-on-private-network" + look, model([study], reach: [study.id: .silent]), dark: dark, isOnPrivateNetwork: false)
        }
        save("one-local-network-denied-dark", model([study]) { $0.isLocalNetworkDenied = true }, dark: true)
    }

    func testNoMac() {
        save("none", model())
        save("none-dark", model(), dark: true)
        save("none-local-network-denied", model { $0.isLocalNetworkDenied = true })
        save("none-neighbour", model(nearby: [near(study)]))
        save("none-neighbour-dark", model(nearby: [bedroom]), dark: true)
        save("none-neighbour-long-name", model(nearby: [near(office)]))
        save("none-many-neighbours", model(nearby: [bedroom, near(study), near(office), NearbyHost(id: .sample(8), name: "实验室的 MacBook Pro"), NearbyHost(id: .sample(7), name: "机房的 Mac Pro")]))
    }

    func testSeveralMacs() {
        save("two", model([study, livingRoom], nearby: [near(study)], reach: [livingRoom.id: .silent]))
        save("three-dark", model([study, livingRoom, office], reach: [study.id: .reachable, livingRoom.id: .hostNotRunning]), dark: true)
        save("three-with-neighbour", model([study, livingRoom, office], nearby: [near(study), bedroom], reach: [livingRoom.id: .silent]) { $0.sessions = [self.study.id: self.session(self.study, .connected)] })
        save("two-local-network-denied", model([study, livingRoom], reach: [study.id: .reachable]) { $0.isLocalNetworkDenied = true })
        let many = model((1...9).map { host($0, "第 \($0) 台 Mac", "Mac16,10", minutesAgo: Double($0)) })
        save("many", many)
        // 滚下去以后，内容不能和标题叠在一起。
        let controller = ControllerWindowController(model: many, privateNetworkAddresses: { ["100.64.0.5"] }), screen = Offscreen(controller.window!)
        screen.find(NSScrollView.self)?.documentView?.scroll(NSPoint(x: 0, y: 60))
        screen.save("many-scrolled")
    }

    func testPairing() {
        save("pairing-address", model()) {
            $0.pairByAddress("192.0.2.10")
        }
        save("pairing-connecting", model { $0.pairing = .connecting(address: "192.0.2.20") }) { $0.pair(with: self.near(self.study)) }
        for (look, dark) in [("", false), ("-dark", true)] { save("pairing-start-there" + look, model { $0.pairing = .connecting(address: "192.0.2.20") }, dark: dark, wait: 3) { $0.pair(with: self.near(self.study)) } }
        save("pairing-start-there-long-name", model { $0.pairing = .connecting(address: "192.0.2.20") }, wait: 3) { $0.pair(with: self.near(self.office)) }
        save("pairing-start-there-address-dark", model { $0.pairing = .connecting(address: "192.0.2.20") }, dark: true, wait: 3) { $0.pairByAddress("192.0.2.20") }
        save("pairing-gave-up", model { $0.pairing = .gaveUpWaiting }) { $0.pair(with: self.near(self.study)) }
        save("pairing-gave-up-long-name-dark", model { $0.pairing = .gaveUpWaiting }, dark: true) { $0.pair(with: self.near(self.office)) }
        save("pairing-code", model { $0.pairing = .comparing(code: "482913", hostName: "书房的 Mac mini") }, wait: 1.2)
        save("pairing-code-dark", model { $0.pairing = .comparing(code: "482913", hostName: "书房的 Mac mini") }, dark: true, wait: 1.2)
        save("pairing-code-long-name", model { $0.pairing = .comparing(code: "107117", hostName: self.office.name) }, wait: 1.2)
        save("pairing-waiting", model { $0.pairing = .waitingForOther(hostName: "书房的 Mac mini") })
        save("pairing-paired", model([host(1, "书房的 Mac mini")]) { $0.pairing = .paired(self.study.id, hostName: "书房的 Mac mini") })
        save("pairing-paired-again-dark", model([study]) { $0.pairing = .paired(self.study.id, hostName: "书房的 Mac mini") }, dark: true)
        save("pairing-failed", model { $0.pairing = .failed(reason: "连到一半断开了，没有配对") }) { $0.pair(with: self.near(self.study)) }
        save("pairing-failed-nearby-dark", model(nearby: [bedroom]) { $0.pairing = .failed(reason: "数字不一致，没有配对。如果两边看到的数字确实不同，说明有别的机器夹在中间，换个网络再配对") }, dark: true) { $0.pair(with: self.bedroom) }
    }

    func testSheets() {
        func save(_ name: String, _ view: some View, width: CGFloat, dark: Bool = false) { Offscreen(view, width: width, dark: dark).save(name) }
        save("sheet-rename", RenameSheet(host: study, save: { _ in }, close: {}), width: 340)
        save("sheet-addresses", AddressSheet(host: host(1, "书房的 Mac mini", addresses: ["mac-mini.example.net"], learned: ["100.64.0.12"]), save: { _ in }, close: {}), width: 360)
        save("sheet-addresses-none", AddressSheet(host: host(1, office.name), save: { _ in }, close: {}), width: 360)
        save("sheet-addresses-wrong-dark", AddressSheet(host: host(1, "书房的 Mac mini", addresses: ["100.64.0.12", "书房"], learned: ["100.64.0.12", "100.64.0.77"]), save: { _ in }, close: {}), width: 360, dark: true)
        for (look, dark) in [("", false), ("-dark", true)] { save("sheet-how-to-update" + look, HowToUpdateSheet(copyAddress: {}, close: {}), width: 400, dark: dark) }
        save("sheet-emergency", EmergencySheet(host: study, perform: { _ in }, close: {}), width: 400)
        save("sheet-emergency-dark", EmergencySheet(host: office, perform: { _ in }, close: {}), width: 400, dark: true)
    }
}

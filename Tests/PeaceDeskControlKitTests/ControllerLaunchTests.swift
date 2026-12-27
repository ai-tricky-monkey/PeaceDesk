import AppKit
import PeaceDeskCore
import PeaceDeskLink
import Foundation
import XCTest
@testable import PeaceDeskControlKit

/// 打开应用时直接连哪一台，退出前问不问。
@MainActor final class ControllerLaunchTests: XCTestCase {
    private let study = SavedHost.sample(1, "书房的 Mac mini", minutesAgo: 90)

    private func choice(_ hosts: [SavedHost], connectsOnLaunch: Bool = true, isOptionHeld: Bool = false, isOpenedAtLogin: Bool = false) -> DeviceID? {
        ControllerApplication.hostToConnectAtLaunch(hosts, connectsOnLaunch: connectsOnLaunch, isOptionHeld: isOptionHeld, isOpenedAtLogin: isOpenedAtLogin)
    }

    func testTheOnlyMacIsConnectedRightAway() {
        XCTAssertEqual(choice([study]), study.id)
        XCTAssertNil(choice([]))
        XCTAssertNil(choice([study, .sample(2, "客厅的 MacBook Air", minutesAgo: 5)]), "有好几台时不替人挑")
        XCTAssertNil(choice([.sample(1, "书房的 Mac mini")]), "从没连上过，突然要指纹会让人摸不着头脑")
    }

    func testThereIsAWayToSeeTheListInstead() {
        XCTAssertNil(choice([study], isOptionHeld: true))
        XCTAssertNil(choice([study], connectsOnLaunch: false))
    }

    /// 连上会顶掉正在用那台 Mac 的另一台，所以只有人自己打开应用才算。
    func testLoggingInDoesNotConnectByItself() {
        XCTAssertNil(choice([study], isOpenedAtLogin: true))
    }

    // MARK: 退出

    private func session(_ states: FilePanelModel.Transfer.State..., phase: ConnectionPhase = .connected) -> RemoteSessionModel {
        let session = RemoteSessionModel(id: study.id, hostName: study.name)
        session.phase = phase
        session.files.transfers = states.map { .init(name: "录屏.mov", direction: .toHost, state: $0) }
        return session
    }

    /// 全部退出、什么都没在传时直接退，不打断人。
    func testQuittingAsksOnlyWhenFilesAreStillGoing() {
        var asked: [String] = []
        func quits(_ sessions: RemoteSessionModel..., answer: Int) -> Bool {
            ControllerApplication.agreesToQuit(sessions) { title, _, buttons in
                asked.append(title)
                XCTAssertEqual(buttons, ["继续传", "退出"], "回车是接着传")
                return answer
            }
        }
        XCTAssertTrue(quits(answer: 0))
        XCTAssertTrue(quits(session(.finished, .cancelled, .failed(reason: "磁盘满了")), session(), answer: 0))
        XCTAssertTrue(quits(session(.waitingToResume, phase: .ended(.byHost(.unpaired))), answer: 0), "那边已经断了，留下来也不会接着传")
        XCTAssertEqual(asked, [])
        // 断线等着接着传的也算没传完，几台 Mac 的加在一起。
        XCTAssertFalse(quits(session(.running(bytesPerSecond: 1), .finished), session(.waitingToResume, phase: .reconnecting(since: .now)), answer: 0))
        XCTAssertTrue(quits(session(.running(bytesPerSecond: 1)), answer: 1))
        XCTAssertEqual(asked, ["还有东西没传完", "还有东西没传完"])
    }

    /// 普通的下次接着传。拖到访达的、复制粘贴的、从别的应用拖来的图片停下就什么都不留，不能答应人会接着传。退出和关窗口说的一样。
    func testStoppingSaysWhichOnesMustStartOver() {
        let sending = session(.running(bytesPerSecond: 1)), dragging = session(), pasting = session(), both = session(.running(bytesPerSecond: 1)), withPictures = session(.running(bytesPerSecond: 1))
        dragging.files.transfers = [.init(name: "录屏.mov", direction: .fromHost, startsOver: true)]
        pasting.copiedFiles = .sending(count: 2, progress: 0.5, pastes: true)
        both.copiedFiles = .fetching(count: 2, progress: 0.5)
        withPictures.files.transfers.append(.init(name: "图片 等 3 项", direction: .toHost, startsOver: true, waitsFor: "图片"))
        let mixed = "复制粘贴的、拖到访达的，还有从别的应用拖来的图片和附件，下次要从头再来，其余的会接着传。"
        for (session, next) in [(sending, "下次再传同一个文件，会接着传。"), (dragging, "下次要从头再来。"), (pasting, "下次要从头再来。"), (both, mixed), (withPictures, mixed)] {
            XCTAssertEqual(leaving([session]), "退出就停了。" + next)
            XCTAssertEqual(RemoteWindowController.transferAlert(unfinished: session.unfinishedFiles).informativeText, "关掉窗口就停了。" + next)
        }
        XCTAssertEqual(leaving([sending, pasting]), "退出就停了。" + mixed, "几台 Mac 的合在一起说")
    }

    /// 退出前问的那句说明。
    private func leaving(_ sessions: [RemoteSessionModel]) -> String {
        var said = ""
        XCTAssertFalse(ControllerApplication.agreesToQuit(sessions) { _, detail, _ in
            said = detail
            return 0
        })
        return said
    }

    // MARK: PeaceDeskHost 没在运行

    func testTheStartCommandIsReadyToPaste() throws {
        var copied: [String] = []
        let folder = FileManager.default.temporaryDirectory.appending(path: "peacedesk-launch-\(UUID().uuidString)")
        let runtime = ControllerRuntime(book: try HostBook(url: nil), system: .init(
            computerName: "随身的 Mac", unlockIdentity: { throw LinkError.closed }, isAccessibilityGranted: { false }, requestAccessibility: {}, open: { _ in }, copy: { copied.append($0) }, showFailure: { _ in },
            show: { _ in }, showDevices: {}, capturesSystemShortcuts: false, saveCapturesSystemShortcuts: { _ in }), terminals: RemoteTerminals(folder: folder))
        runtime.model.perform(.copyHostStartCommand)
        XCTAssertEqual(copied, ["launchctl kickstart -k gui/$(id -u)/io.peacedesk.host"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }
}

import AppKit
import PeaceDeskCore
import PeaceDeskLink
import PeaceDeskShare
import SwiftUI
import XCTest
@testable import PeaceDeskControlKit

/// 每个状态存一张图，给人看。平时跳过，要看时设 `PEACEDESK_SHOTS=<文件夹>` 再跑。
@MainActor final class ControllerUIScreenshotTests: XCTestCase {
    override func setUp() async throws {
        try XCTSkipIf(Offscreen.shotsFolder == nil, "没设 PEACEDESK_SHOTS")
        Offscreen.prepare()
        addTeardownBlock { @MainActor [rules = RemoteTips.rules] in RemoteTips.rules = rules }
    }

    private let study = SavedHost.sample(1, "书房的 Mac mini", addresses: ["100.64.0.12"], lastAddress: "192.0.2.10", minutesAgo: 90)

    // MARK: 远程窗口

    private static let longName = "工作室里那台名字特别特别长长到一行放不下的 Mac Studio（二楼靠窗）", smallest = NSSize(width: 640, height: 420), mini = NSSize(width: 400, height: 250)

    private func makeSession(_ phase: ConnectionPhase = .connected, name: String? = nil) -> RemoteSessionModel {
        let model = RemoteSessionModel(id: study.id, hostName: name ?? study.name)
        (model.phase, model.hasPicture) = (phase, phase == .connected)
        (model.hostSystem, model.hostVersion) = ("Mac mini · macOS 26.4", "1.2")
        model.route = ConnectionRoute(kind: .localNetwork, address: "192.0.2.10")
        model.features = [.sound, .clipboard, .files, .virtualDisplay]
        model.abilities = [.lockDelay, .power]
        model.displays = [.sample(1, "内建显示器", isMain: true), .sample(2, "外接显示器", supportsHDR: true)]
        model.showing = 1
        model.isControlling = true
        model.terminal = TerminalAccess(userName: "demo", hostKeys: [], isRemoteLoginOn: true, isKeyAuthorized: true)
        model.statistics.shownFrames = 60
        model.statistics.receivedBitsPerSecond = 38_240_000
        model.statistics.roundTrip = 3.2
        model.statistics.loss = 0.004
        model.statistics.latency = PictureLatency(encode: 5.1, network: 1.6, decode: 3.2, display: 8.7)
        model.statistics.soundBuffer = 24
        model.statistics.host = HostStatistics(width: 3024, height: 1964, capturedFrames: 60, encodedFrames: 60, targetFrames: 60, encodeMicroseconds: 5_100, bitsPerSecond: 38_000_000)
        return model
    }

    /// - Parameter waiting: 画之前先等一会儿，看等久了是什么样。
    private func saveRemoteWindow(_ name: String, _ model: RemoteSessionModel, dark: Bool = false, size: NSSize = NSSize(width: 1000, height: 620), waiting: Double = 0,
                                  prepare: (RemoteWindowController) -> Void = { _ in }) {
        // 没连上过就没有旧画面，窗口里是黑的。
        let hasOldPicture = if case .reconnecting = model.phase { true } else { model.hasPicture }
        let controller = RemoteWindowController(model: model, screenView: hasOldPicture ? StandInPicture() : NSView(), noticeLifetime: { _ in .seconds(60) })
        (controller.openLocalNetworkSettings, controller.showDevices, controller.openWebPage) = ({}, {}, { _ in })
        controller.window!.setContentSize(size)
        prepare(controller)
        let screen = Offscreen(controller.window!, dark: dark)
        screen.wait(upTo: waiting)
        screen.save(name)
        controller.close()
    }

    /// 标题栏和工具栏：平时、传着文件、有没传成的。
    func testRemoteWindow() {
        saveRemoteWindow("remote-connected", makeSession())
        let sharing = makeSession(name: Self.longName), sending = makeSession(), failed = makeSession(), watching = makeSession()
        sharing.sendsClipboard = true
        saveRemoteWindow("remote-sharing-longest-name-smallest-dark", sharing, dark: true, size: Self.smallest)
        sending.files.transfers = [.init(name: "录屏.mov", direction: .toHost, doneBytes: 1_100_000_000, totalBytes: 2_600_000_000)]
        saveRemoteWindow("remote-files-under-way", sending)
        saveRemoteWindow("remote-files-under-way-dark", sending, dark: true)
        failed.files.transfers = [.init(name: "备份.dmg", direction: .toHost, state: .failed(reason: "那台 Mac 的磁盘满了。"))]
        saveRemoteWindow("remote-files-failed", failed)
        saveRemoteWindow("remote-files-failed-dark", failed, dark: true)
        watching.isControlling = false
        watching.displays.removeLast()
        saveRemoteWindow("remote-one-screen-not-controlling", watching)
        saveRemoteWindow("remote-dropping", makeSession()) { controller in
            let area = controller.window!.contentView!, drag = DragStub([URL(fileURLWithPath: "/tmp/报告.pdf")])
            _ = area.draggingEntered(drag)
            drag.draggingPasteboard.releaseGlobally()
        }
    }

    /// 从点下连接到看见画面。
    func testCardsBeforeThePicture() {
        for (index, step) in [ConnectionStep.finding, .confirmingOwner, .opening, .waitingForPicture].enumerated() {
            let model = makeSession(.connecting)
            model.step = step
            saveRemoteWindow("card-connecting-\(index + 1)", model, dark: index % 2 == 1, waiting: step == .waitingForPicture ? 6 : step == .finding ? 3 : 0)
        }
        let early = makeSession(.connecting, name: Self.longName)
        early.unreachableReason = .noPrivateNetwork
        saveRemoteWindow("card-finding-no-private-network-longest-name", early, size: Self.smallest)
    }

    /// 锁着屏拿不到画面。点了「打开屏幕共享」却没开着的，在同一张卡片里说。
    func testCardsBehindALockedScreen() {
        func save(_ name: String, of hostName: String? = nil, dark: Bool = false, size: NSSize = NSSize(width: 1000, height: 620), change: (RemoteSessionModel) -> Void = { _ in }) {
            let model = makeSession(name: hostName)
            (model.screen, model.problems, model.hasPicture) = (.locked, [.captureFailed], false)
            change(model)
            saveRemoteWindow(name, model, dark: dark, size: size)
        }
        save("card-locked")
        save("card-locked-longest-name-smallest-dark", of: Self.longName, dark: true, size: Self.smallest)
        save("card-locked-screen-sharing-off-dark", dark: true) { $0.notice = ControllerRuntime.screenSharingIsOff }
        save("card-locked-screen-sharing-off-longest-name-smallest", of: Self.longName, size: Self.smallest) { $0.notice = ControllerRuntime.screenSharingIsOff }
        save("card-mini-locked", dark: true, size: Self.mini) { $0.isMini = true }
        save("card-login-window") { $0.screen = .loginWindow }
        save("card-login-window-longest-name-smallest-dark", of: Self.longName, dark: true, size: Self.smallest) { $0.screen = .loginWindow }
    }

    /// 标题栏里的那一行小字。
    func testSubtitles() {
        (RemoteTips.rules.untilNetworkChanged, RemoteTips.rules.untilResizeIsSaid) = (.zero, .zero)
        func save(_ name: String, of hostName: String? = nil, dark: Bool = false, size: NSSize = NSSize(width: 1000, height: 620), change: (RemoteSessionModel) -> Void) {
            let model = makeSession(name: hostName)
            change(model)
            saveRemoteWindow(name, model, dark: dark, size: size, waiting: 0.5)
        }
        let slow: (RemoteSessionModel) -> Void = { ($0.statistics.roundTrip, $0.route) = (120.4, ConnectionRoute(kind: .privateNetwork, address: "100.64.0.12")) }
        save("subtitle-slow", change: slow)
        save("subtitle-slow-longest-name-smallest", of: Self.longName, size: Self.smallest, change: slow)
        save("subtitle-slow-longest-name-smallest-dark", of: Self.longName, dark: true, size: Self.smallest, change: slow)
        save("subtitle-resizing-dark", dark: true) { $0.request.virtualDisplay = .window(960, 560) }
        save("subtitle-resizing-longest-name-smallest", of: Self.longName, size: Self.smallest) { $0.request.virtualDisplay = .window(640, 368) }
    }

    func testCardsWhileReconnecting() {
        let since = Date.now.addingTimeInterval(-75)
        saveRemoteWindow("card-reconnecting", makeSession(.reconnecting(since: since)))
        saveRemoteWindow("card-reconnecting-dark", makeSession(.reconnecting(since: since)), dark: true)
        let stopped = makeSession(.reconnecting(since: since)), owner = makeSession(.reconnecting(since: since))
        stopped.unreachableReason = .hostNotRunning
        saveRemoteWindow("card-reconnecting-host-not-running-smallest", stopped, size: Self.smallest)
        owner.waitsForOwner = true
        saveRemoteWindow("card-reconnecting-owner", owner)
        let restarting = makeSession(.reconnecting(since: since)), calling = makeSession(.reconnecting(since: since))
        (restarting.powerCommand, restarting.powerProgress) = (.restart, .committed)
        saveRemoteWindow("card-reconnecting-restarting", restarting)
        (calling.unreachableReason, calling.hostCall) = (.hostNotRunning, .calling)
        saveRemoteWindow("card-reconnecting-calling-dark", calling, dark: true)
        for (name, phase) in [("reconnecting", ConnectionPhase.reconnecting(since: since)), ("unreachable", .ended(.unreachable))] {
            let watching = makeSession(phase, name: name == "unreachable" ? Self.longName : nil)
            watching.isMini = true
            saveRemoteWindow("card-mini-\(name)", watching, dark: true, size: Self.mini)
        }
    }

    /// 连不上的每一种原因。
    func testCardsForEveryUnreachableReason() {
        for (index, (name, reason)) in [("offline", UnreachableReason.offline), ("no-private-network", .noPrivateNetwork), ("private-address-unknown", .privateAddressUnknown), ("host-not-running", .hostNotRunning), ("port-blocked", .portBlocked), ("silent", .silent)].enumerated() {
            let model = makeSession(.ended(.unreachable))
            model.unreachableReason = reason
            saveRemoteWindow("unreachable-\(name)", model, dark: index % 2 == 1)
        }
        let cannotCall = makeSession(.ended(.unreachable)), back = makeSession(.ended(.unreachable)), copied = makeSession(.ended(.unreachable), name: Self.longName)
        (cannotCall.unreachableReason, cannotCall.terminal) = (.hostNotRunning, nil)
        saveRemoteWindow("unreachable-host-not-running-cannot-call", cannotCall)
        back.isBackOnline = true
        saveRemoteWindow("unreachable-back-online", back)
        for (name, call) in [("calling", HostCall.calling), ("call-failed", .failed("没能把 PeaceDeskHost 叫起来：那台 Mac 可能停在登录窗口，或者没有让它登录后自动运行")), ("called-but-not-accepting", .started)] {
            let called = makeSession(.ended(.unreachable))
            (called.unreachableReason, called.hostCall) = (.hostNotRunning, call)
            saveRemoteWindow("unreachable-\(name)", called, dark: name == "call-failed")
        }
        let away = makeSession(.ended(.unreachable), name: Self.longName)
        (away.unreachableReason, away.hostCall, away.mayNeedPrivateNetwork) = (.hostNotRunning, .started, true)
        saveRemoteWindow("unreachable-longest-smallest", away, size: Self.smallest)
        copied.notice = "解锁命令已拷贝。那台 Mac 重启后磁盘还锁着时，到「终端」里粘贴运行。"
        saveRemoteWindow("unreachable-command-copied-longest-name-smallest-dark", copied, dark: true, size: Self.smallest)
    }

    /// 「反馈问题…」的小窗。
    func testProblemReport() {
        var host = study
        host.macModel = "Mac16,10"
        let model = ControllerModel(), lines = (0..<9).map { "2026-12-\(27 - $0 / 3)T\(20 - $0):0\($0):11+0800  \($0 % 3 == 2 ? "私有网络" : "局域网")  首帧 \(640 + $0 * 37) 毫秒  断线 \($0 % 4) 次  最长 \($0 % 4 == 0 ? "-" : "3.2 秒")  往返中位数 3.4 毫秒  P95 9.8 毫秒  结束 \($0 % 4 == 1 ? "断了没连回来" : "这边断开的")" }
        model.hosts = [host]
        model.sessions[host.id] = makeSession()
        let text = ProblemReport.text(on: ReportedMac(version: "1.2", system: "macOS 26.7.1", model: "Mac16,5", chip: "Apple M4 Max"), about: model, recent: lines.compactMap(LoggedLink.init))
        for isDark in [false, true] {
            let controller = ProblemReportWindowController(text: text) {}
            Offscreen(controller.window!, dark: isDark).save("problem-report" + (isDark ? "-dark" : ""))
            controller.close()
        }
    }

    /// 会话结束的其余原因。
    func testEndedStates() {
        let ends: [(String, ConnectionEnd)] = [
            ("taken-over", .byHost(.takenOver(by: "随身的 MacBook Pro", address: "192.0.2.77", at: .now))), ("unpaired", .byHost(.unpaired)), ("stopped-at-host", .byHost(.stoppedAtHost)),
            ("host-quit", .byHost(.hostQuit)), ("update-that-mac", .byHost(.versionMismatch(host: SessionProtocol.version - 1))), ("update-this-mac", .byHost(.versionMismatch(host: SessionProtocol.version + 1))),
            ("local-network-denied", .localNetworkDenied), ("host-local-network-denied", .hostLocalNetworkDenied), ("refused", .refused), ("not-authenticated", .notAuthenticated), ("picture-blocked", .realtimeBlocked),
            ("asleep", .asleep), ("shut-down", .shutDown)
        ]
        for (index, (name, end)) in ends.enumerated() { saveRemoteWindow("ended-\(name)", makeSession(.ended(end)), dark: index % 3 == 1) }
        saveRemoteWindow("ended-taken-over-longest-name-smallest", makeSession(.ended(.byHost(.takenOver(by: Self.longName, address: "fd7a:115c:a1e0:1111:2222:3333:4444:5555", at: .now)))), size: Self.smallest)
    }

    /// 那台 Mac 报来的每一种问题。给不出画面的是卡片，其余是提示。
    func testHostProblems() {
        for (index, problem) in HostProblem.allCases.enumerated() {
            let model = makeSession()
            model.problems = [problem]
            if model.blockingProblem != nil { model.hasPicture = false }
            if problem == .virtualDisplayFailed { model.request.virtualDisplay = VirtualDisplayShape(width: 1512, height: 945, scale: 2) }
            // 声音先自己重开一次，还不行才说。
            if problem == .soundFailed { RemoteTips.rules.untilSoundIsBroken = .zero }
            saveRemoteWindow("problem-\(problem.rawValue)", model, dark: index % 3 == 1, waiting: problem == .soundFailed ? 0.5 : 0)
        }
        let old = makeSession()
        (old.problems, old.hostVersion, old.hasPicture) = ([.noDisplay], nil, false)
        saveRemoteWindow("problem-noDisplay-old-host", old)
    }

    func testTips() {
        RemoteTips.rules = .inMemory()
        func save(_ name: String, dark: Bool = false, size: NSSize = NSSize(width: 1000, height: 620), pressing button: String? = nil, change: (RemoteSessionModel) -> Void) {
            let model = makeSession()
            change(model)
            RemoteTips.rules.setTimes(RemoteTips.shortcutsKey, 0)
            saveRemoteWindow(name, model, dark: dark, size: size) { controller in if let button { Offscreen(controller.window!).press(button) } }
        }
        func canUnlock(_ model: RemoteSessionModel) { (model.screen, model.abilities, model.unlock.userName) = (.locked, [.unlock], "demo") }
        save("tip-locked", change: canUnlock)
        save("tip-locked-smallest-dark", dark: true, size: Self.smallest, change: canUnlock)
        save("tip-locked-old-host") { $0.screen = .locked }
        save("tip-login-window") { $0.screen = .loginWindow }
        save("tip-login-window-smallest-dark", dark: true, size: Self.smallest) { $0.screen = .loginWindow }
        /// 按着 ⌘ 切走过，又回来了。
        func cameBack(_ hint: InputHint) -> (RemoteSessionModel) -> Void { { ($0.inputHint, $0.leftHoldingCommand) = (hint, true) } }
        save("tip-shortcuts", change: cameBack(.shortcutsStayLocal))
        save("tip-shortcuts-smallest-dark", dark: true, size: Self.smallest, change: cameBack(.shortcutsStayLocal))
        for version in [OperatingSystemVersion.macOS(26, 7), .macOS(27, 1), .macOS(27, 3)] {
            RemoteTips.rules.systemVersion = version
            let name = "\(version.majorVersion).\(version.minorVersion)", isNewest = version.minorVersion == 3
            save("tip-shortcuts-\(name)-dark", dark: true, pressing: "让它发到那边…", change: cameBack(.shortcutsStayLocal))
            save("tip-cannot-control-\(name)") { ($0.problems, $0.hostSystem) = ([.accessibilityDenied], "Mac mini · macOS \(name)") }
            guard isNewest else { continue }
            save("tip-shortcuts-\(name)-smallest", size: Self.smallest, pressing: "让它发到那边…", change: cameBack(.shortcutsStayLocal))
            save("tip-shortcuts-chosen-apps-smallest-dark", dark: true, size: Self.smallest, pressing: "让它发到那边…", change: cameBack(.onlyChosenAppsAllowed))
            save("tip-cannot-control-\(name)-smallest-dark", dark: true, size: Self.smallest) { ($0.problems, $0.hostSystem) = ([.accessibilityDenied], "Mac mini · macOS \(name)") }
            save("tip-chosen-apps") { ($0.problems, $0.hostSystem, $0.controlsOnlyChosenApps) = ([.accessibilityDenied], "Mac mini · macOS \(name)", true) }
            save("tip-chosen-apps-smallest-dark", dark: true, size: Self.smallest) { ($0.problems, $0.hostSystem, $0.controlsOnlyChosenApps) = ([.accessibilityDenied], "Mac mini · macOS \(name)", true) }
        }
        save("tip-secure-input") { $0.inputHint = .secureInputActive }
        save("tip-clipboard-question") { ($0.asksAboutClipboard, $0.abilities) = (true, [.copiesFiles]) }
        save("tip-clipboard-question-dark", dark: true) { ($0.asksAboutClipboard, $0.abilities) = (true, [.copiesFiles]) }
        save("tip-clipboard-question-smallest-dark", dark: true, size: Self.smallest) { $0.asksAboutClipboard = true }
        // 窗口最小，又开着文件面板：画面只剩三百多点宽。
        save("tip-clipboard-question-beside-files", size: Self.smallest) { ($0.asksAboutClipboard, $0.abilities, $0.files.isShown) = (true, [.copiesFiles], true) }
        save("tip-files-pasting") { $0.copiedFiles = .sending(count: 3, progress: 0.42, pastes: true) }
        save("tip-files-fetching-dark", dark: true) { $0.copiedFiles = .fetching(count: 12, progress: 0.07) }
        save("tip-files-not-fetched") { $0.copiedFiles = .notFetched(FileCopy(id: UUID(), count: 12, bytes: 2_100_000_000)) }
        save("tip-files-not-fetched-smallest-dark", dark: true, size: Self.smallest) { $0.copiedFiles = .notFetched(FileCopy(id: UUID(), count: 1_280, bytes: 2_100_000_000)) }
        save("tip-power-waiting") { $0.powerProgress = .waitingForApps }
        save("tip-power-cancelled") { $0.powerProgress = .cancelled }
        save("tip-owner") { $0.waitsForOwner = true }
        save("tip-notice") { $0.notice = "剪贴板内容太大，没有同步" }
        save("tip-notice-longest-smallest", size: Self.smallest) { $0.notice = ClipboardEvent.skippedByPeer(.accessDenied).notice }
        let howToAllow = Wording.howToAllowControl(onHost: "Mac mini · macOS 27.3", controlsOnlyChosenApps: true)
        save("tip-notice-chosen-apps-smallest-dark", dark: true, size: Self.smallest) { $0.notice = "没能遮住：" + howToAllow }
        for isOn in [true, false] {
            func switchSound(_ model: RemoteSessionModel) { (model.request.playsSound, model.notice) = (isOn, RemoteTips.soundSwitched(isOn: isOn)) }
            save("tip-sound-\(isOn ? "on" : "off")", change: switchSound)
            save("tip-sound-\(isOn ? "on" : "off")-smallest-dark", dark: true, size: Self.smallest, change: switchSound)
            save("tip-sound-\(isOn ? "on" : "off")-mini", size: Self.mini) { $0.isMini = true; switchSound($0) }
        }
        save("tip-screen-sharing-off") { $0.notice = ControllerRuntime.screenSharingIsOff }
        save("tip-screen-sharing-off-smallest-dark", dark: true, size: Self.smallest) { $0.notice = ControllerRuntime.screenSharingIsOff }
        save("tip-mini", size: Self.mini) { ($0.isMini, $0.problems) = (true, [.pictureRecovering]) }
        // 窗口比画面高，提示从画面的顶边算起，不压在黑边上。
        save("tip-tall-window", size: NSSize(width: 800, height: 800)) { $0.asksAboutClipboard = true }
        RemoteTips.rules = .inMemory(keyboardHints: 0)
        save("tip-keyboard") { _ in }
    }

    func testStatistics() {
        func save(_ name: String, isDetailed: Bool = false, dark: Bool = false, size: NSSize = NSSize(width: 1000, height: 620), change: (RemoteSessionModel) -> Void = { _ in }) {
            let model = makeSession()
            model.showsStatistics = true
            change(model)
            saveRemoteWindow(name, model, dark: dark, size: size) { controller in if isDetailed { Offscreen(controller.window!).press("详细") } }
        }
        save("statistics")
        save("statistics-detailed", isDetailed: true) { $0.route = ConnectionRoute(kind: .privateNetwork, address: "100.64.0.12") }
        save("statistics-detailed-dark", isDetailed: true, dark: true) { ($0.request.framesPerSecond, $0.request.isFrameRateAutomatic) = (120, false) }
        save("statistics-detailed-smallest", isDetailed: true, size: Self.smallest) { ($0.request.framesPerSecond, $0.request.isFrameRateAutomatic) = (120, false) }
        save("statistics-with-a-tip-smallest", size: Self.smallest) { $0.problems = [.accessibilityDenied] }
    }

    /// 回不了头的事先问的那一句。
    func testQuestions() {
        let model = makeSession()
        for (index, command) in [PowerCommand.sleep, .restart, .shutDown].enumerated() {
            let alert = RemoteQuestion(about: command, model: model)!.makeAlert()
            alert.layout()
            Offscreen(alert.window, dark: index % 2 == 1).save("question-\(command.rawValue)")
        }
    }

    // MARK: 文件面板和终端

    func testTerminalPanel() {
        func save(_ name: String, isRemoteLoginOn: Bool = true, dark: Bool = false) {
            let model = makeSession()
            model.terminal = TerminalAccess(userName: "demo", hostKeys: [], isRemoteLoginOn: isRemoteLoginOn, isKeyAuthorized: false)
            Offscreen(TerminalPanel(model: model) {}, width: 300, dark: dark).save(name)
        }
        save("terminal-question")
        save("terminal-question-dark", dark: true)
        save("terminal-remote-login-off", isRemoteLoginOn: false)
    }
}

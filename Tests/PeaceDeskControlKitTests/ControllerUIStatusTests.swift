import AppKit
import PeaceDeskCore
import PeaceDeskLink
import PeaceDeskShare
import SwiftUI
import XCTest
@testable import PeaceDeskControlKit

/// 远程窗口里说的话：没有画面时的卡片，看得到画面时的提示、统计，标题栏里的一行。
@MainActor final class ControllerUIStatusTests: XCTestCase {
    private let did = Recorder<SessionAction>()
    private let window = RemoteWindowState()
    private lazy var model = RemoteSessionModel(id: .sample(1), hostName: "书房的 Mac mini") { [did] in did.record($0) }
    private lazy var screen = makeScreen()

    private var closed = 0

    override func setUp() async throws {
        Offscreen.prepare()
        change { $0 = .inMemory() }
        window.close = { [weak self] in self?.closed += 1 }
        model.hostSystem = "Mac mini · macOS 26.4"
        model.hostVersion = "1.2"
        model.features = [.sound, .clipboard, .files, .virtualDisplay]
        model.isControlling = true
    }

    /// 换掉说话的规矩，测完还原。
    private func change(_ change: (inout RemoteTips.Rules) -> Void) {
        let before = RemoteTips.rules
        change(&RemoteTips.rules)
        addTeardownBlock { @MainActor in RemoteTips.rules = before }
    }

    /// 从这里起，提示等多久由测试自己拨。
    private func useHandClock() -> HandClock {
        let clock = HandClock()
        change { $0.wait = clock.wait }
        return clock
    }

    private func makeScreen(width: CGFloat = 900, height: CGFloat = 560) -> Offscreen {
        let view = RemoteOverlayView(rootView: RemoteOverlay(model: model, window: window, areas: ClickableAreas(), keyDelay: .milliseconds(200)))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height), styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.setContentSize(NSSize(width: width, height: height))
        return Offscreen(window)
    }

    private var card: RemoteStatus? { RemoteStatusWording(model: model, window: window).card }

    private func enter(_ phase: ConnectionPhase = .connected, hasPicture: Bool = true, problems: [HostProblem] = [], file: StaticString = #filePath, line: UInt = #line) {
        (model.phase, model.hasPicture, model.problems) = (phase, hasPicture, problems)
        settle(file: file, line: line)
        _ = did.take()
    }

    private func settle(file: StaticString = #filePath, line: UInt = #line) {
        screen.settle()
        // 有错误状态才会用到的图标，写错名字时系统只是不画，要专门查。
        for symbol in [card?.symbol, window.tips.current?.symbol].compactMap(\.self) {
            XCTAssertNotNil(NSImage(systemSymbolName: symbol, accessibilityDescription: nil), "没有图标 \(symbol)", file: file, line: line)
        }
    }

    private func assertSays(_ texts: String..., file: StaticString = #filePath, line: UInt = #line) {
        for text in texts { XCTAssertTrue(screen.says(text), "没说「\(text)」，只说了 \(screen.texts)", file: file, line: line) }
    }

    private func assertButtons(_ names: [String], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(screen.buttonNames.sorted(), names.sorted(), file: file, line: line)
    }

    // MARK: 从点下连接到看见画面

    /// 第一帧画面没上屏就不算连上了。以前控制通道一通卡片就没了，剩下一块黑的，人不知道在等什么。
    func testACardStaysUntilThePictureIsHere() {
        for (step, title) in [(ConnectionStep.finding, "正在找「书房的 Mac mini」"), (.confirmingOwner, "等你按指纹"), (.opening, "正在连接「书房的 Mac mini」"), (.waitingForPicture, "连上了，等第一帧画面")] {
            model.step = step
            enter(.connecting, hasPicture: false)
            assertSays(title)
            assertButtons(["取消"])
        }
        enter(.connected, hasPicture: false)
        assertSays("连上了，等第一帧画面")
        screen.press("取消")
        XCTAssertEqual(closed, 1, "不连了，窗口留着也没用")
        model.hasPicture = true
        screen.settle()
        XCTAssertEqual(screen.texts, [])
        XCTAssertNil(card)
    }

    func testWaitingTooLongSaysHowLongAndWhatToCheck() {
        enter(.connected, hasPicture: false)
        XCTAssertFalse(screen.says("已经"), "一下就过去的不用数")
        XCTAssertTrue(screen.wait(upTo: 60) { screen.says("已经 2 秒") })
        XCTAssertFalse(screen.says("授权弹窗"))
        XCTAssertTrue(screen.wait(upTo: 60) { screen.says("授权弹窗") })
        assertButtons(["取消", "打开屏幕共享"])
        screen.press("打开屏幕共享")
        XCTAssertEqual(did.take(), [.openScreenSharing])
    }

    /// 锁着屏拿不到画面，和授权弹窗没有关系。照那句去找，人会白跑一趟。
    func testWaitingForALockedMacSaysTheScreenIsLocked() throws {
        change { $0.untilFirstPictureIsOverdue = .seconds(60) }
        model.screen = .locked
        enter(.connected, hasPicture: false)
        assertSays("连上了，等第一帧画面")
        XCTAssertNil(try XCTUnwrap(card).late, "锁着的时候不提授权弹窗")

        change { $0.untilFirstPictureIsOverdue = .zero }
        enter()
        enter(.connected, hasPicture: false)
        XCTAssertTrue(screen.wait(upTo: 10) { screen.says("那台 Mac 锁着屏，看不到画面") }, "\(screen.texts)")
        assertSays("用系统的「屏幕共享」解锁，解开以后这里会自己接上。")
        assertButtons(["刷新画面", "打开屏幕共享"])
        XCTAssertEqual(try XCTUnwrap(card).buttons.first { $0.role == .recommended }?.title, "打开屏幕共享")
        screen.press("打开屏幕共享")
        screen.press("刷新画面")
        XCTAssertEqual(did.take(), [.openScreenSharing, .rebuildPicture])

        model.screen = .unlocked
        settle()
        assertSays("连上了，等第一帧画面")
        XCTAssertNotNil(try XCTUnwrap(card).late, "没锁还等不到，才可能是授权弹窗")
        model.screen = .locked
        settle()
        assertSays("那台 Mac 锁着屏，看不到画面")
        model.hasPicture = true
        settle()
        XCTAssertNil(card, "画面来了就不说")
    }

    /// 还在找的时候就查出来是这边没网，先说，不用等到放弃。没有回音说明不了什么。
    func testFindingSaysTheReasonAsSoonAsItIsKnown() {
        model.unreachableReason = .noPrivateNetwork
        enter(.connecting, hasPicture: false)
        assertSays("正在找「书房的 Mac mini」", "这台 Mac 没有连着私有网络。")
        model.unreachableReason = .silent
        screen.settle()
        XCTAssertFalse(screen.says("找不到"))
    }

    func testReconnectingShowsHowLongItHasBeen() {
        enter(.reconnecting(since: .now.addingTimeInterval(-75)))
        assertSays("连接断了，正在重连", "已经断开 1 分 1", "停在断开前")
        assertButtons(["断开", "现在重试"])
        screen.press("现在重试")
        XCTAssertEqual(did.take(), [.reconnect])
        screen.press("断开")
        XCTAssertEqual(closed, 1)
    }

    /// 用着用着断的会一直试下去。那台 Mac 重启以后磁盘还锁着，要从这里拿到解锁的办法。
    func testReconnectingOffersOtherWaysOnceTheReasonIsKnown() throws {
        enter(.reconnecting(since: .now))
        XCTAssertEqual(try XCTUnwrap(card).detours.map(\.title), [])
        model.unreachableReason = .silent
        XCTAssertEqual(try XCTUnwrap(card).detours.map(\.title), ["打开屏幕共享", "拷贝解锁命令"])
        model.unreachableReason = .hostNotRunning
        model.terminal = TerminalAccess(userName: "demo", hostKeys: [], isRemoteLoginOn: true, isKeyAuthorized: true)
        settle()
        assertSays("那台 Mac 开着，但没接受连接。")
        try XCTUnwrap(card).detours.first { $0.title == "把它叫起来" }?.press()
        XCTAssertEqual(did.take(), [.startHostApp])
        model.hostCall = .calling
        settle()
        assertSays("正在把 PeaceDeskHost 叫起来。")
        XCTAssertEqual(try XCTUnwrap(card).detours.first { $0.title == "正在叫…" }?.isEnabled, false)
        model.unreachableReason = .offline
        XCTAssertEqual(try XCTUnwrap(card).detours.map(\.title), [], "这边自己没网，别的办法也走不通")
    }

    /// 人自己让它重启的，不是出了故障。它起来以后停在登录窗口，端口被拒，这时叫也叫不起来。
    func testRestartingIsNotCalledAFault() throws {
        (model.powerCommand, model.powerProgress, model.unreachableReason) = (.restart, .committed, .hostNotRunning)
        model.terminal = TerminalAccess(userName: "demo", hostKeys: [], isRemoteLoginOn: true, isKeyAuthorized: true)
        enter(.reconnecting(since: .now))
        assertSays("那台 Mac 重启了", "先登录一次")
        XCTAssertFalse(screen.says("正在重连"))
        XCTAssertFalse(screen.says("停在断开前"))
        XCTAssertEqual(try XCTUnwrap(card).buttons.map(\.title), ["断开", "现在重试"])
        XCTAssertEqual(try XCTUnwrap(card).detours.map(\.title), ["打开屏幕共享", "拷贝解锁命令"])
        model.powerProgress = .waitingForApps
        settle()
        assertSays("正在重连")
    }

    func testReconnectingMayNeedTheOwnerAgain() {
        model.waitsForOwner = true
        enter(.reconnecting(since: .now))
        assertSays("要再按一次指纹")
        screen.press("重新连接")
        XCTAssertEqual(did.take(), [.reconnect])
    }

    // MARK: 结束的每一种原因

    /// 人自己让它睡的、关的。回车不能重连：手快按一下，就把刚睡着的叫醒了。
    func testPuttingItToSleepOrShuttingItDownIsSaidAsItIs() throws {
        for (end, title, detail) in [(ConnectionEnd.asleep, "那台 Mac 睡着了", "碰一下它的键盘"), (.shutDown, "那台 Mac 关机了", "电源键")] {
            enter(.ended(end))
            assertSays(title, detail)
            assertButtons(["关闭窗口", "现在重试"])
            XCTAssertFalse(try XCTUnwrap(card).buttons.contains { $0.role == .recommended })
            screen.press("现在重试")
            XCTAssertEqual(did.take(), [.reconnect])
        }
    }

    /// 人自己做的事不用再告诉他。
    func testDisconnectingByHandLeavesNoCard() {
        enter(.ended(.disconnected))
        XCTAssertNil(card)
        XCTAssertEqual(screen.texts, [])
    }

    func testTakenOverSaysWhoFromWhereAndWhen() {
        enter(.ended(.byHost(.takenOver(by: "随身的 MacBook Pro", address: "192.0.2.77", at: .now))))
        assertSays("「随身的 MacBook Pro」", "从 192.0.2.77 连过来的", "今天", "不认识")
        assertButtons(["重新连接", "关闭窗口"])
        enter(.ended(.byHost(.takenOver(by: "随身的 MacBook Pro", address: nil, at: .now))))
        assertSays("「随身的 MacBook Pro」")
    }

    /// 重新连接只会再被拒绝一次，所以不给这个按钮。
    func testUnpairedAndRefusedAskToPairAgain() {
        for end in [ConnectionEnd.byHost(.unpaired), .refused] {
            window.showDevices = nil
            enter(.ended(end))
            assertSays("重新配对")
            assertButtons(["关闭窗口"])
            var shown = 0
            window.showDevices = { shown += 1 }
            screen.settle()
            screen.press("去重新配对")
            XCTAssertEqual(shown, 1)
        }
    }

    func testStoppedOrQuitAtTheHost() {
        enter(.ended(.byHost(.stoppedAtHost)))
        // 那边点「断开」和「断开并停止」，发来的是同一句。前一种马上就能再连，不能说成非要去那边恢复。
        assertSays("那台 Mac 断开了连接", "连不回去的话")
        assertButtons(["重新连接", "关闭窗口"])
        enter(.ended(.byHost(.hostQuit)))
        assertSays("退出了")
        assertButtons(["重新连接", "其他办法…", "关闭窗口"])
        XCTAssertEqual(card?.detours.map(\.title), ["打开屏幕共享", "拷贝解锁命令"], "它没再打开的话，要有别的路进去")
    }

    func testVersionMismatchSaysWhichSideToUpdate() {
        enter(.ended(.byHost(.versionMismatch(host: SessionProtocol.version - 1))))
        assertSays("更新那台 Mac 上的 PeaceDeskHost")
        enter(.ended(.byHost(.versionMismatch(host: SessionProtocol.version + 1))))
        assertSays("更新这台 Mac 上的 PeaceDesk")
    }

    /// 每种原因要人做的事都不一样，一句「连不上」帮不上忙。
    func testEveryReasonForNotReachingItSaysWhatToDo() throws {
        let waysAround = ["打开屏幕共享", "拷贝解锁命令"]
        for (reason, title, detours) in [
            (UnreachableReason.offline, "这台 Mac 没有连上网络", []), (.noPrivateNetwork, "这台 Mac 没有连着私有网络", []), (.portBlocked, "那台 Mac 开着，但它不让 PeaceDesk 连", waysAround),
            (.silent, "找不到「书房的 Mac mini」", waysAround), (nil, "找不到「书房的 Mac mini」", waysAround)
        ] {
            model.unreachableReason = reason
            enter(.ended(.unreachable))
            assertSays(title)
            XCTAssertEqual(try XCTUnwrap(card).detours.map(\.title), detours, title)
            screen.press("重新连接")
            XCTAssertEqual(did.take(), [.reconnect], title)
        }
        assertSays("多半关机了、睡着了，或者那边断网了。", "找到它会自己连上。")
    }

    /// 叫它要走终端。那台 Mac 没开着「远程登录」时，点了也叫不到，不能放一个没用的按钮。
    func testAHostThatIsNotRunningCanBeCalledOverTheTerminal() throws {
        model.unreachableReason = .hostNotRunning
        enter(.ended(.unreachable))
        assertSays("那台 Mac 开着，但没接受连接", "PeaceDeskHost 可能退出了", "停止接受连接", "用「屏幕共享」进去")
        XCTAssertFalse(screen.buttonNames.contains("把它叫起来"))
        screen.press("打开屏幕共享")
        XCTAssertEqual(did.take(), [.openScreenSharing])
        model.terminal = TerminalAccess(userName: "demo", hostKeys: [], isRemoteLoginOn: true, isKeyAuthorized: false)
        settle()
        XCTAssertEqual(try XCTUnwrap(card).detours.map(\.title), ["重新连接", "打开屏幕共享", "拷贝解锁命令"])
        screen.press("把它叫起来")
        XCTAssertEqual(did.take(), [.startHostApp])
    }

    /// 每个地址最多试一分钟。以前「正在叫」几秒就没了，再点又没有反应；没叫成的原因也是一闪而过。
    func testCallingTheHostSaysHowFarItGot() throws {
        (model.unreachableReason, model.hostCall) = (.hostNotRunning, .calling)
        model.terminal = TerminalAccess(userName: "demo", hostKeys: [], isRemoteLoginOn: true, isKeyAuthorized: true)
        enter(.ended(.unreachable))
        assertSays("正在把 PeaceDeskHost 叫起来。")
        XCTAssertFalse(screen.buttonNames.contains("把它叫起来"))
        XCTAssertEqual(screen.buttons.first { $0.label == "正在叫…" }?.isEnabled, false, "再点也没有用")

        model.hostCall = .failed("没能把 PeaceDeskHost 叫起来：那台 Mac 没有回音")
        settle()
        assertSays("那台 Mac 没有回音")
        screen.press("把它叫起来")
        XCTAssertEqual(did.take(), [.startHostApp])

        // 重新打开以后还是不接受：再叫多少次都一样。
        model.hostCall = .started
        settle()
        assertSays("恢复接受连接")
        XCTAssertEqual(try XCTUnwrap(card).buttons.map(\.title), ["关闭窗口", "打开屏幕共享"])
        XCTAssertEqual(try XCTUnwrap(card).detours.map(\.title), ["重新连接", "拷贝解锁命令"])
    }

    /// 配好对没在家连过就出了门。那台 Mac 好好的，不能说它关机了。
    func testNotKnowingItsPrivateAddressSaysHowToAddIt() throws {
        model.unreachableReason = .privateAddressUnknown
        enter(.ended(.unreachable))
        assertSays("还不知道它在私有网络里的地址", "地址…")
        XCTAssertFalse(screen.says("关机"))
        XCTAssertEqual(try XCTUnwrap(card).detours.map(\.title), [], "知道的地址都到不了它")
    }

    /// 从没装过私有网络的人，光看「打开 Tailscale 一类的应用」还是不知道从哪里开始。
    func testNeedingThePrivateNetworkLeadsToTheGuide() {
        var opened: [WebPage] = []
        for reason in [UnreachableReason.noPrivateNetwork, .privateAddressUnknown] {
            model.unreachableReason = reason
            window.openWebPage = nil
            enter(.ended(.unreachable))
            XCTAssertFalse(screen.buttonNames.contains("怎么设置…"))
            window.openWebPage = { opened.append($0) }
            screen.settle()
            screen.press("怎么设置…")
        }
        XCTAssertEqual(opened, [.awayFromHome, .awayFromHome])
        model.unreachableReason = .offline
        enter(.ended(.unreachable))
        XCTAssertFalse(screen.buttonNames.contains("怎么设置…"), "没连上 Wi-Fi，和私有网络没有关系")
    }

    /// 咖啡馆的网段和家里一样时，看不出人在不在家。不提私有网络，人会以为家里那台坏了。
    func testAnyReasonMayComeFromBeingAwayWithoutThePrivateNetwork() {
        model.mayNeedPrivateNetwork = true
        for reason in [UnreachableReason.silent, .hostNotRunning, .portBlocked] {
            model.unreachableReason = reason
            enter(.ended(.unreachable))
            assertSays("不在家的话，先打开 Tailscale 一类的应用。")
        }
    }

    /// 它又有回音了，但是要人按指纹才能连。
    func testBeingBackOnlineIsSaid() {
        (model.unreachableReason, model.isBackOnline) = (nil, true)
        enter(.ended(.unreachable))
        assertSays("又找到「书房的 Mac mini」了")
        screen.press("重新连接")
        XCTAssertEqual(did.take(), [.reconnect])
    }

    /// 没有画面时没有提示，「已拷贝」要写在卡片里。会话自己有话要说时，用它的。
    func testCopyingTheUnlockCommandIsAnsweredOnTheCard() throws {
        enter(.ended(.unreachable))
        let copy = try XCTUnwrap(card?.detours.first { $0.title == "拷贝解锁命令" })
        copy.press()
        settle()
        XCTAssertEqual(did.take(), [.copyUnlockCommand])
        assertSays("解锁命令已拷贝", "到「终端」里粘贴")
        model.perform = { [model] _ in model.notice = "还没连过它，拼不出解锁命令" }
        copy.press()
        settle()
        assertSays("拼不出")
    }

    /// 是这台 Mac 自己没给授权，不能说成那边没开。
    func testLocalNetworkDeniedPointsAtThisMac() {
        enter(.ended(.localNetworkDenied))
        assertSays("「本地网络」", "这台 Mac")
        assertButtons(["重新连接", "关闭窗口"])
        var opened = 0
        window.openLocalNetworkSettings = { opened += 1 }
        screen.settle()
        screen.press("去打开")
        XCTAssertEqual(opened, 1)
        // 没给授权之前，再连多少次都连不上，所以回车也是打开设置。
        XCTAssertTrue(screen.wait(upTo: 10) { pressReturn() })
        XCTAssertEqual(opened, 2)
        XCTAssertEqual(did.take(), [])
    }

    func testPicturesThatCannotGetThrough() {
        enter(.ended(.realtimeBlocked))
        assertSays("画面过不来", "换个网络")
        assertButtons(["重新连接", "打开屏幕共享"])
        enter(.ended(.hostLocalNetworkDenied))
        assertSays("那台 Mac", "「本地网络」")
        assertButtons(["重新连接", "打开屏幕共享"])
        enter(.ended(.notAuthenticated))
        assertSays("没有确认是你本人", "指纹")
        screen.press("重新连接")
        XCTAssertEqual(did.take(), [.reconnect])
    }

    // MARK: 连着，但那边给不出画面

    func testPermissionsMissingOverThere() {
        for (problem, pane) in [(HostProblem.screenRecordingDenied, "录屏与系统录音"), (.localNetworkDenied, "「本地网络」")] {
            enter(problems: [problem])
            assertSays("那台 Mac 没给", pane, "PeaceDeskHost")
            screen.press("打开屏幕共享")
            XCTAssertEqual(did.take(), [.openScreenSharing])
        }
    }

    func testCaptureAndEncoderFailures() {
        enter(problems: [.captureFailed])
        assertSays("拿不到屏幕画面", "停止共享", "授权窗口")
        screen.press("刷新画面")
        XCTAssertEqual(did.take(), [.rebuildPicture])
        // 刷新画面换不掉卡住的编码器，换一次连接才行。
        enter(problems: [.encoderFailed])
        assertSays("送不出画面", "省流量")
        screen.press("重新连接")
        XCTAssertEqual(did.take(), [.reconnect])
    }

    /// 锁着屏拿不到画面，和「停止共享」、授权窗口都没有关系。
    func testCaptureFailingBehindALockedScreenSaysSo() throws {
        model.screen = .locked
        enter(problems: [.captureFailed])
        assertSays("那台 Mac 锁着屏，看不到画面", "用系统的「屏幕共享」解锁，解开以后这里会自己接上。")
        for wrong in ["停止共享", "授权"] { XCTAssertFalse(screen.says(wrong), wrong) }
        assertButtons(["刷新画面", "打开屏幕共享"])
        model.screen = .unlocked
        settle()
        assertSays("拿不到屏幕画面", "停止共享", "授权窗口")
    }

    /// 存过密码的，就在这张卡片上按指纹。以前「按指纹解锁」被卡片盖着，只剩菜单里有，人只好绕去系统的「屏幕共享」。
    func testALockedMacOutOfSightOffersTheFingerprint() throws {
        func recommended() -> String? { card?.buttons.first { $0.role == .recommended }?.title }
        var unlocks = 0
        model.unlock.perform = { if case .unlock = $0 { unlocks += 1 } }
        (model.abilities, model.unlock.userName, model.unlock.hasPassword, model.screen) = ([.unlock], "demo", true, .locked)
        enter(problems: [.captureFailed])
        assertSays("那台 Mac 锁着屏，看不到画面", "按一下指纹就能解开，解开以后画面自己出来。")
        assertButtons(["打开屏幕共享", "按指纹解锁"])
        XCTAssertEqual(recommended(), "按指纹解锁")
        screen.press("按指纹解锁")
        XCTAssertEqual(unlocks, 1)
        model.unlock.stage = .unlocking
        settle()
        assertSays("正在解锁…")
        assertButtons(["打开屏幕共享"])

        // 看不到画面，就别叫人在画面里手动输。
        for (failure, says, buttons) in [
            (UnlockModel.Failure.rejected, "密码可能改过了", ["刷新画面", "打开屏幕共享"]), (.neverWorked, "存着的密码可能打错了", ["刷新画面", "打开屏幕共享"]), (.notReady, "一个字都没打", ["再试一次", "打开屏幕共享"]),
            (.interrupted, "停下了", ["刷新画面", "打开屏幕共享"]), (.noAnswer, "没说解开没有", ["再试一次", "打开屏幕共享"]), (.unreadable, "打不开", ["刷新画面", "打开屏幕共享"]),
        ] {
            model.unlock.stage = .failed(failure)
            settle()
            assertSays(says, "用系统的「屏幕共享」解锁，解开以后这里会自己接上。")
            XCTAssertFalse(screen.says("手动"), "\(screen.texts)")
            assertButtons(buttons)
            XCTAssertEqual(recommended(), "打开屏幕共享", "\(failure)")
        }

        // 解开了桌面就露出来，没遮住要在他点之前说。
        (model.unlock.stage, model.screenCover.failure) = (.idle, .takenBackRecently)
        settle()
        assertSays("那台 Mac 的屏幕没遮住")
        assertButtons(["打开屏幕共享", "照样解锁"])
        screen.press("照样解锁")
        XCTAssertEqual(unlocks, 2)

        // 第一帧一直不来，说的也是这张。
        change { $0.untilFirstPictureIsOverdue = .zero }
        model.screenCover.failure = nil
        enter()
        enter(.connected, hasPicture: false)
        XCTAssertTrue(screen.wait(upTo: 10) { screen.says("按一下指纹就能解开") }, "\(screen.texts)")
    }

    /// 停在登录窗口也一样。以前叫人去等一个不会有的授权窗口。
    func testCaptureFailingAtTheLoginWindowSaysSo() {
        change { $0.untilFirstPictureIsOverdue = .zero }
        model.screen = .loginWindow
        for hasPicture in [true, false] {
            enter()
            enter(.connected, hasPicture: hasPicture, problems: hasPicture ? [.captureFailed] : [])
            XCTAssertTrue(screen.wait(upTo: 10) { screen.says("那台 Mac 停在登录窗口，看不到画面") }, "\(screen.texts)")
            assertSays("用系统的「屏幕共享」登录，登录后这里会自己接上。")
            for wrong in ["停止共享", "授权", "锁着屏"] { XCTAssertFalse(screen.says(wrong), wrong) }
            assertButtons(["刷新画面", "打开屏幕共享"])
        }
    }

    /// 新版的被控端会自己建一块，报了就是没建成。旧版不会，要人点一下。
    func testNoDisplayIsHandledByTheHostItself() {
        window.localScreenShape = { VirtualDisplayShape(width: 1512, height: 945, scale: 2) }
        enter(problems: [.noDisplay])
        assertSays("没有接显示器", "没建成")
        assertButtons(["刷新画面"])
        model.hostVersion = nil
        screen.settle()
        screen.press("建一块")
        XCTAssertEqual(model.request.virtualDisplay, VirtualDisplayShape(width: 1512, height: 945, scale: 2))
        XCTAssertEqual(did.take(), [.show(model.request)])
    }

    /// 被控机可能同时报好几个，也可能重复报。一次只说最要紧的那个。
    func testManyProblemsAtOnceSayOneThing() {
        enter(problems: HostProblem.allCases + HostProblem.allCases)
        assertSays("录屏与系统录音")
        assertButtons(["打开屏幕共享"])
        XCTAssertNil(window.tips.current)
    }

    /// 断线时那些问题都是旧的，只说断线。
    func testProblemsAreForgottenWhileDisconnected() {
        enter(.reconnecting(since: .now), problems: [.soundFailed, .screenRecordingDenied])
        assertButtons(["断开", "现在重试"])
    }

    // MARK: 键盘

    private func pressReturn() -> Bool { screen.window.performKeyEquivalent(with: .pressing("\r", code: 36, in: screen.window)) }
    private func pressEsc() -> Bool { screen.window.performKeyEquivalent(with: .pressing("\u{1B}", code: 53, in: screen.window)) }

    /// 人可能正在给被控机打字，断线的一瞬间按下的回车和 Esc 不能算作对着按钮按的。
    func testReturnWorksOnlyAfterAMomentAndNeverWhileConnected() {
        enter(problems: [.captureFailed])
        XCTAssertFalse(screen.wait(upTo: 0.4) { pressReturn() }, "连着的时候，回车要送给那台 Mac")
        enter(.reconnecting(since: .now))
        XCTAssertFalse(pressReturn())
        XCTAssertTrue(screen.wait(upTo: 10) { pressReturn() })
        XCTAssertEqual(did.take(), [.reconnect])
    }

    /// 还没见过画面，键盘就还没有别处可去。
    func testEscGivesUpWaitingForThePicture() {
        enter(.connected, hasPicture: false)
        XCTAssertFalse(pressEsc(), "刚换上来的卡片，先看清楚再认")
        XCTAssertTrue(screen.wait(upTo: 10) { pressEsc() })
        XCTAssertEqual(closed, 1)
    }

    /// 被接管后手快按一下回车就抢回来，两边会互相抢。
    func testReturnDoesNotTakeBackControl() {
        enter(.ended(.byHost(.takenOver(by: "随身的 MacBook Pro", address: nil, at: .now))))
        screen.wait(upTo: 0.4)
        _ = pressReturn()
        screen.settle()
        XCTAssertEqual(did.take(), [])
    }

    // MARK: 提示：一次一条

    private var tip: String? { window.tips.current?.title }

    /// 要紧的先说，处理完一条再说下一条。
    func testTipsAreSaidOneAtATimeInOrder() {
        change { $0.untilSoundIsBroken = .zero }
        model.request.virtualDisplay = VirtualDisplayShape(width: 1512, height: 945, scale: 2)
        (model.screen, model.powerProgress, model.inputHint, model.waitsForOwner, model.asksAboutClipboard) = (.loginWindow, .waitingForApps, .shortcutsStayLocal, true, true)
        (model.leftHoldingCommand, model.screenCover.failure) = (true, .interrupted)
        enter(problems: [.accessibilityDenied, .pictureRecovering, .lockFailed, .virtualDisplayFailed, .soundFailed])
        var said: [String] = []
        func closeTip() {
            said.append(tip ?? "")
            XCTAssertLessThanOrEqual(screen.elements.filter { $0.label == "关掉这条提示" }.count, 1)
            screen.press("关掉这条提示")
        }
        for _ in 0..<2 { closeTip() }
        said.append(tip ?? "")
        XCTAssertFalse(screen.buttonNames.contains("关掉这条提示"), "关掉的话，人会把旧画面当成现在的")
        (model.screen, model.problems) = (.unlocked, [.lockFailed, .virtualDisplayFailed, .soundFailed])
        screen.settle()
        for _ in 0..<7 { closeTip() }
        said.append(tip ?? "")
        XCTAssertEqual(said, ["停在登录窗口，这里输不进密码", "看得到，但控制不了", "画面正在恢复，现在看到的不是最新的", "那台 Mac 没锁上屏", "有应用在问要不要保存，去画面里处理", "那台 Mac 的屏幕没遮住",
                              "要再按一次指纹，才能接着同步剪贴板、传文件", "没能换成和这块屏幕一样大", "声音出错了，现在听不到", "两台 Mac 共用剪贴板吗？", "⌘Tab 这类按键留在了这台 Mac 上"])
    }

    /// 点了上面的按钮，那一条就是读过了。没做成的话马上说，不等它读完：人会以为没点上，一遍一遍地点。
    func testWhatAButtonOnATipCouldNotDoIsSaidAtOnce() {
        let atLogin = "停在登录窗口，这里输不进密码", reason = "那台 Mac 的「屏幕共享」没开"
        change { $0.reading = { $0 == reason ? .milliseconds(50) : .seconds(60) } }
        model.screen = .loginWindow
        enter()
        model.perform = { [model] _ in model.notice = reason }
        var said: [String?] = []
        let watching = ModelFollower { [window] in said.append(window.tips.current?.title) }
        screen.press("打开屏幕共享")
        XCTAssertTrue(screen.wait(upTo: 10) { said == [atLogin, reason, atLogin] }, "说完了再回到它：\(said)")
        withExtendedLifetime(watching) {}
    }

    func testTipsDoWhatTheirButtonsSay() {
        model.screen = .loginWindow
        enter()
        screen.press("打开屏幕共享")
        XCTAssertEqual(did.take(), [.openScreenSharing])
        model.screen = .unlocked
        enter(problems: [.lockFailed])
        screen.press("现在锁屏")
        XCTAssertEqual(did.take(), [.lockScreen])
        enter(problems: [.pictureRecovering])
        screen.press("刷新画面")
        XCTAssertEqual(did.take(), [.rebuildPicture])
        model.request.virtualDisplay = VirtualDisplayShape(width: 1512, height: 945, scale: 2)
        enter(problems: [.virtualDisplayFailed])
        screen.press("看原来的")
        XCTAssertNil(model.request.virtualDisplay)
        XCTAssertEqual(screen.texts, [], "人自己改回去了，就不用等那边来撤掉")
        model.request.virtualDisplay = .window(1120, 704)
        enter(problems: [.virtualDisplayFailed])
        assertSays("没能换成和窗口一样大")
        screen.press("看原来的")
        XCTAssertNil(model.request.virtualDisplay)
    }

    /// 权限的名字跟着被控机的系统走，不是跟着这台 Mac。
    func testAccessibilityDeniedUsesTheNameOnThatMac() {
        enter(problems: [.accessibilityDenied])
        assertSays("控制不了", "辅助功能")
        model.hostSystem = "Mac mini · macOS 27.3"
        screen.settle()
        assertSays("系统与 App 保护覆盖", "点「＋」加上 PeaceDeskHost", "左下角的「覆盖系统保护」", "别点「选取 App」")
        model.controlsOnlyChosenApps = true
        screen.settle()
        assertSays("只能控制那台 Mac 上的几个 App", "移除 PeaceDeskHost（−），再加一次，这回点左下角的「覆盖系统保护」。已经点的是它，就断开，过十几秒再连，PeaceDeskHost 会趁这时自己重新打开。")
        XCTAssertFalse(screen.says("控制不了"))
    }

    /// 不用人动手的，读完自己走；同一件事还在，也不再说。
    func testWhatNeedsNoHandsLeavesByItself() {
        change { $0.reading = { _ in .milliseconds(600) } }
        model.screen = .locked
        enter()
        assertSays("已锁屏，直接输密码")
        XCTAssertFalse(screen.buttonNames.contains("关掉这条提示"))
        XCTAssertTrue(screen.wait(upTo: 30) { tip == nil })
        model.inputSource = "ABC"
        model.problems = [.lockFailed]
        screen.wait(upTo: 0.3)
        XCTAssertNil(tip)
        // 要人动手的不会自己走。
        RemoteTips.rules.reading = { _ in .zero }
        (model.screen, model.problems) = (.unlocked, [.lockFailed])
        screen.wait(upTo: 0.3)
        assertSays("没锁上屏")
    }

    /// 长的要照着去做事，6 秒读不完。
    func testATipStaysAsLongAsItTakesToRead() throws {
        let reading = RemoteTips.Rules().reading
        XCTAssertEqual(reading("解锁命令已拷贝"), .seconds(6))
        XCTAssertGreaterThan(reading(try XCTUnwrap(ClipboardEvent.skippedByPeer(.accessDenied).notice)), .seconds(8))
    }

    /// 关掉以后，断线重连不算解决。真的好了又坏，才重新说。
    func testAClosedTipComesBackOnlyAfterTheProblemWasSolved() {
        change { $0.untilSolved = .zero }
        enter(problems: [.lockFailed])
        screen.press("关掉这条提示")
        XCTAssertNil(tip)
        enter(.reconnecting(since: .now))
        // 刚连上时，那台 Mac 要过一会儿才把问题再报一遍。
        RemoteTips.rules.untilSolved = .seconds(60)
        enter(problems: [])
        enter(problems: [.lockFailed])
        XCTAssertNil(tip)
        RemoteTips.rules.untilSolved = .zero
        enter(problems: [])
        enter(problems: [.lockFailed])
        assertSays("没锁上屏")
    }

    /// 一闪而过的不能因为有更要紧的占着就不见了：等它够人读完一遍，插进来说完，再还给它。
    func testANoticeIsNotSwallowed() {
        change { $0.reading = { _ in .seconds(1) } }
        enter(problems: [.lockFailed])
        model.notice = "剪贴板内容太大，没有同步"
        screen.settle()
        assertSays("没锁上屏")
        // 模型上的那一句别人会清掉。
        model.notice = nil
        XCTAssertTrue(screen.wait(upTo: 30) { tip == "剪贴板内容太大，没有同步" })
        XCTAssertTrue(screen.wait(upTo: 30) { tip == "那台 Mac 没锁上屏" })
    }

    func testNoticesAreSaidOneAfterAnother() {
        change { $0.reading = { _ in .seconds(1) } }
        enter()
        for notice in ["第一句", "第二句\n带换行"] {
            model.notice = notice
            screen.settle()
        }
        XCTAssertEqual(tip, "第一句")
        XCTAssertTrue(screen.wait(upTo: 30) { tip == "第二句带换行" })
        XCTAssertTrue(screen.wait(upTo: 30) { tip == nil })
    }

    // MARK: 声音、剪贴板、键盘

    /// 声音断一下多半重开就好，先自己来，不打扰人。没用才说。
    func testSoundIsRestartedOnceBeforeSayingAnything() {
        enter(problems: [])
        model.problems = [.soundFailed]
        XCTAssertTrue(screen.wait(upTo: 10) { did.take().count == 2 }, "关一次再开一次，那台 Mac 才会重新采集")
        XCTAssertTrue(model.request.playsSound)
        XCTAssertNil(tip)
        // 重开时那边先撤掉，过一会儿又报。
        model.problems = []
        screen.settle()
        XCTAssertNil(tip)
        model.problems = [.soundFailed]
        screen.settle()
        assertSays("声音出错了")
        XCTAssertEqual(did.take(), [], "已经试过了，不能一直自己重开")
        screen.press("再试一次")
        XCTAssertEqual(did.take().count, 2)
        model.request.playsSound = false
        screen.settle()
        XCTAssertEqual(screen.texts, [], "人自己关了声音，坏没坏都不用说")
    }

    func testSoundThatStaysBrokenIsSaid() {
        change { $0.untilSoundIsBroken = .seconds(1) }
        enter(problems: [])
        model.problems = [.soundFailed]
        screen.settle()
        XCTAssertNil(tip)
        XCTAssertTrue(screen.wait(upTo: 30) { tip == "声音出错了，现在听不到" })
    }

    func testTheClipboardQuestionWaitsForAnAnswer() {
        change { $0.reading = { _ in .milliseconds(100) } }
        for shares in [true, false] {
            model.asksAboutClipboard = true
            (model.sendsClipboard, model.receivesClipboard) = (false, false)
            enter()
            screen.wait(upTo: 0.4)
            assertSays("两台 Mac 共用剪贴板吗？")
            assertButtons(["共用", "不用", "关掉这条提示"])
            screen.press(shares ? "共用" : "不用")
            XCTAssertEqual(did.take().last, .shareClipboard(sends: shares, receives: shares))
            XCTAssertNil(tip)
        }
        // 已经在菜单里打开了，就是答过了，再关掉也不问。
        (model.asksAboutClipboard, model.sendsClipboard) = (true, true)
        enter()
        model.sendsClipboard = false
        screen.settle()
        XCTAssertNil(tip)
    }

    /// 又连了一次，画面来了。
    private func reconnect() {
        (model.phase, model.hasPicture, model.asksAboutClipboard) = (.connecting, false, false)
        screen.settle()
        (model.phase, model.hasPicture, model.asksAboutClipboard) = (.connected, true, true)
        screen.settle()
    }

    /// 没人理就自己收起，不算答过，下次连上再问。问过三次还是不理，就不再打扰。
    func testAnIgnoredClipboardQuestionLeavesByItselfAndIsAskedThreeTimes() {
        let clock = useHandClock()
        for round in 1...3 {
            reconnect()
            XCTAssertEqual(tip, "两台 Mac 共用剪贴板吗？", "第 \(round) 次连上")
            clock.pass(19, on: screen)
            XCTAssertEqual(tip, "两台 Mac 共用剪贴板吗？", "还没到二十秒")
            clock.pass(1, on: screen)
            XCTAssertNil(tip)
            // 网络断一下又接上，不是又连了一次。
            enter(.reconnecting(since: .now))
            enter()
            clock.pass(5, on: screen)
            XCTAssertNil(tip)
        }
        reconnect()
        XCTAssertNil(tip, "问过三次了")
        XCTAssertTrue(model.asksAboutClipboard && !model.sendsClipboard && !model.receivesClipboard, "没答之前不共用，也不替他答")
        XCTAssertFalse(did.take().contains { if case .shareClipboard = $0 { true } else { false } })
        // 按那台 Mac 数。换一台，从头问起。
        let another = RemoteSessionModel(id: .sample(2), hostName: "客厅的 Mac"), tips = RemoteTips()
        (another.phase, another.hasPicture, another.asksAboutClipboard) = (.connected, true, true)
        tips.follow(another)
        XCTAssertEqual(tips.current?.id, .clipboardQuestion)
    }

    /// 点叉是「现在别问」，不是「不用」。
    func testClosingTheClipboardQuestionIsNotAnAnswer() {
        for round in 1...4 {
            reconnect()
            guard round <= 3 else { break }
            _ = did.take()
            screen.press("关掉这条提示")
            XCTAssertNil(tip, "第 \(round) 次")
            XCTAssertEqual(did.take(), [])
            XCTAssertTrue(model.asksAboutClipboard)
        }
        XCTAssertNil(tip, "关过三次了")
        // 问的时候画面断了、窗口关了，他多半没看见，不算问过。
        RemoteTips.rules.setTimes(RemoteTips.clipboardKey(model.id), 2)
        for _ in 0..<3 {
            reconnect()
            XCTAssertEqual(tip, "两台 Mac 共用剪贴板吗？")
        }
    }

    /// 答应之前要知道包括什么。旧版的被控端收不了文件，就不能说可以。
    func testTheClipboardQuestionSaysWhatIsShared() {
        model.asksAboutClipboard = true
        enter()
        assertSays("在一台上复制文字、图片，就能在另一台粘贴。")
        model.abilities = [.copiesFiles]
        screen.settle()
        assertSays("在一台上复制文字、图片或文件，就能在另一台粘贴。")
    }

    /// 按了 ⌘V 要等文件传完才粘贴，等的时候没有动静，人会以为没按上，再按一次。
    func testCopiedFilesSayHowFarTheyAre() {
        model.copiedFiles = .sending(count: 3, progress: 0.42, pastes: true)
        enter(problems: [.lockFailed])
        assertSays("正在传 3 个文件，好了自动粘贴", "42% · 按 Esc 取消")
        let shown = window.tips.current?.id
        model.copiedFiles = .sending(count: 3, progress: 0.9, pastes: false)
        screen.settle()
        assertSays("正在把 3 个文件传到那台 Mac", "90%")
        XCTAssertEqual(window.tips.current?.id, shown, "还是同一件事，不能又淡出淡入一遍")
        model.copiedFiles = nil
        screen.settle()
        XCTAssertEqual(tip, "那台 Mac 没锁上屏")
        model.copiedFiles = .fetching(count: 12, progress: 0)
        enter()
        assertSays("正在取那台 Mac 上复制的 12 个文件，好了就能粘贴")
        for (bytes, size) in [(Int64(2_100_000_000), "（2.1 GB）"), (nil, "")] {
            model.copiedFiles = .notFetched(FileCopy(id: UUID(), count: 12, bytes: bytes))
            enter()
            assertSays("那台 Mac 上复制了 12 个文件\(size)，没有自动取")
            screen.press("取到这台 Mac")
            XCTAssertEqual(did.take(), [.fetchCopiedFiles])
        }
        model.isMini = true
        screen.settle()
        XCTAssertEqual(screen.texts, [], "小窗只看不动")
    }

    /// 关掉的是上一份的。又复制了一份大的马上就走，还是要说：不说的话，粘贴不出来也不知道为什么。
    func testClosingTheOfferDoesNotSilenceTheNextCopy() {
        change { $0.untilSolved = .seconds(60) }
        model.copiedFiles = .notFetched(FileCopy(id: UUID(), count: 1, bytes: nil))
        enter()
        screen.press("关掉这条提示")
        XCTAssertNil(tip)
        model.copiedFiles = .notFetched(FileCopy(id: UUID(), count: 2, bytes: nil))
        screen.settle()
        assertSays("那台 Mac 上复制了 2 个文件，没有自动取")
    }

    /// 键盘是自动过去的，头几次要告诉人怎么收回来。看过三次就够了。
    func testHowToTakeTheKeyboardBackIsSaidThreeTimes() {
        change {
            $0 = .inMemory(keyboardHints: 0)
            $0.untilSolved = .zero
        }
        let clock = useHandClock()
        for round in 1...4 {
            model.isControlling = true
            enter()
            XCTAssertEqual(tip, round <= 3 ? "按 ⌃⌥⌘⎋ 把键盘收回来" : nil, "第 \(round) 次")
            clock.pass(6, on: screen)
            XCTAssertNil(tip)
            model.isControlling = false
            screen.settle()
        }
    }

    /// 没授权的人按 ⌘Tab 就出来了，用不着学。以后给了授权，再从头说起。
    func testHowToTakeTheKeyboardBackIsOnlyForThoseWhoNeedIt() {
        change { $0 = .inMemory(keyboardHints: 0) }
        let clock = useHandClock()
        for hint in [InputHint.shortcutsStayLocal, .onlyChosenAppsAllowed, .secureInputActive] {
            model.inputHint = hint
            enter()
            clock.pass(20, on: screen)
            XCTAssertNil(tip, "\(hint)")
        }
        XCTAssertEqual(RemoteTips.rules.times(RemoteTips.keyboardKey), 0, "一次都没说过")
        model.inputHint = nil
        screen.settle()
        XCTAssertEqual(tip, "按 ⌃⌥⌘⎋ 把键盘收回来")
    }

    private let shortcutsStayed = "⌘Tab 这类按键留在了这台 Mac 上"

    /// 切到别的应用。那时键盘不在那边，也就没有留不留下这回事。
    private func leave(holdingCommand: Bool) {
        (model.leftHoldingCommand, model.isControlling, model.inputHint) = (holdingCommand, false, nil)
        screen.settle()
    }

    private func comeBack(_ hint: InputHint? = .shortcutsStayLocal) {
        (model.isControlling, model.inputHint) = (true, hint)
        screen.settle()
    }

    /// 不给授权也能用，不一连上就劝。按了 ⌘Tab、发现它没过去，切回来才说；够他读完一遍就走，以后不再说。
    func testTheShortcutHintIsSaidOnceAfterItHappened() {
        let clock = useHandClock()
        model.inputHint = .shortcutsStayLocal
        enter()
        XCTAssertNil(tip, "还没碰上")
        leave(holdingCommand: false)
        comeBack()
        XCTAssertNil(tip, "点了别的窗口，不是 ⌘Tab")
        leave(holdingCommand: true)
        XCTAssertNil(tip, "人还没回来")
        comeBack()
        XCTAssertEqual(tip, shortcutsStayed)
        assertButtons(["让它发到那边…"])
        clock.pass(5, on: screen)
        XCTAssertEqual(tip, shortcutsStayed)
        // 没读完就又走了，回来接着说。
        leave(holdingCommand: true)
        comeBack()
        XCTAssertEqual(tip, shortcutsStayed)
        clock.pass(6, on: screen)
        XCTAssertNil(tip, "读完自己走")

        leave(holdingCommand: true)
        comeBack()
        clock.pass(5, on: screen)
        XCTAssertNil(tip, "说过了")
        let next = RemoteTips()
        next.follow(model)
        XCTAssertNil(next.current, "以后打开的窗口也不再说")
        // 给了授权又收回，才重新说。
        comeBack(nil)
        clock.pass(3, on: screen)
        comeBack()
        XCTAssertEqual(tip, shortcutsStayed)
    }

    /// 有授权的、安全输入占着的，都不是没给授权。
    func testTheShortcutHintIsOnlyAboutTheMissingPermission() {
        for hint in [nil, InputHint.secureInputActive] {
            model.inputHint = hint
            enter()
            leave(holdingCommand: true)
            comeBack(hint)
            XCTAssertFalse(screen.says(shortcutsStayed))
        }
    }

    /// 步骤要照着去系统设置里做。那时键盘不在那边，也得还看得见；给好了自己走。
    func testTheStepsStayWhileTheyAreFollowed() {
        for (hint, text) in [(InputHint.shortcutsStayLocal, "给 PeaceDesk「系统与 App 保护覆盖」授权"), (.onlyChosenAppsAllowed, "移除 PeaceDesk（−），再加一次")] {
            change {
                $0 = .inMemory()
                ($0.systemVersion, $0.untilSolved) = (.macOS(27, 3), .zero)
            }
            model.inputHint = hint
            enter()
            leave(holdingCommand: true)
            comeBack(hint)
            XCTAssertFalse(screen.says(text), "点了才说怎么做")
            screen.press("让它发到那边…")
            XCTAssertEqual(did.take(), [.openAccessibilitySettings])
            assertSays("⌘Tab 这类按键会留在这台 Mac 上", text, "左下角的「覆盖系统保护」")
            leave(holdingCommand: false)
            assertSays(text)
            // 没弄就回来了，或者只放行了几个应用：还留着，照现在的样子说。
            comeBack(.onlyChosenAppsAllowed)
            assertSays("移除 PeaceDesk（−），再加一次")
            assertButtons(["去打开", "关掉这条提示"])
            screen.press("去打开")
            XCTAssertEqual(did.take(), [.openAccessibilitySettings])
            comeBack(nil)
            XCTAssertNil(tip)
        }
    }

    /// 点开看过、关掉了，也算说过了。
    func testClosingTheStepsEndsIt() {
        model.inputHint = .shortcutsStayLocal
        enter()
        leave(holdingCommand: true)
        comeBack()
        screen.press("让它发到那边…")
        screen.press("关掉这条提示")
        XCTAssertNil(tip)
        leave(holdingCommand: true)
        comeBack()
        XCTAssertNil(tip)
    }

    func testSecureInputIsSaidOnceAndLeaves() {
        model.inputHint = .secureInputActive
        enter()
        assertSays("⌘Tab", "保护键盘输入")
        assertButtons([])
    }

    func testPowerProgressIsSaidWhenItMatters() {
        for (progress, text) in [(PowerProgress.started, nil), (.waitingForApps, "去画面里处理"), (.cancelled, "照常开着"), (.failed, "没能照做"), (.committed, nil)] {
            model.powerProgress = progress
            enter()
            if let text { assertSays(text) } else { XCTAssertNil(tip) }
        }
    }

    /// 说了「可以再试一次」。再试还是不行就得再说一遍，不然像是没点着。
    func testEveryPowerCommandGetsItsOwnAnswer() throws {
        change { $0.reading = { _ in .milliseconds(600) } }
        enter()
        for round in 1...3 {
            try XCTUnwrap(RemoteQuestion(about: .restart, model: model)).proceed()
            screen.settle()
            XCTAssertEqual(did.take(), [.power(.restart)])
            model.powerProgress = .failed
            screen.settle()
            XCTAssertEqual(tip, "那台 Mac 没能照做，可以再试一次", "第 \(round) 次")
            XCTAssertTrue(screen.wait(upTo: 30) { tip == nil })
        }
    }

    /// 屏幕关了以后，眼前这张是关之前的，动鼠标也没反应。不说清楚，人会以为没关成，点一下试试，又把它点亮了。
    func testTheScreenBeingOffIsSaidUntilItLightsUp() {
        model.screen = .locked
        model.isScreenOff = true
        enter()
        assertSays("屏幕关了，点一下或按任意键点亮")
        XCTAssertFalse(screen.says("直接输密码"), "第一个键只用来点亮")
        assertButtons([])
        model.isMini = true
        screen.settle()
        assertSays("那台 Mac 的屏幕关了")
        XCTAssertFalse(screen.says("点一下"), "小窗里点了没用")
        (model.isMini, model.isScreenOff) = (false, false)
        screen.settle()
        XCTAssertFalse(screen.says("屏幕关了"))
        assertSays("已锁屏，直接输密码")
    }

    /// 重启是普通的重启，不会自己登录。照原来那句「用「屏幕共享」登录」去点，人在外面就把自己关在门外了：它登录之前，私有网络也没连上。
    func testRestartingSaysItCannotBeUndoneFromAway() throws {
        let detail = try XCTUnwrap(RemoteQuestion(about: .restart, model: model)).detail
        for word in ["解锁", "登录", "私有网络"] { XCTAssertTrue(detail.contains(word), detail) }
        XCTAssertFalse(detail.contains("屏幕共享"), detail)
    }

    /// 屏幕一露出来就要说。前面那条一直留着没人处理的话，也不能等它。
    func testAnExposedScreenDoesNotWaitItsTurn() {
        let clock = useHandClock()
        enter(problems: [.lockFailed])
        XCTAssertEqual(tip, "那台 Mac 没锁上屏")
        clock.pass(6, on: screen)
        model.screenCover.failure = .interrupted
        screen.settle()
        XCTAssertEqual(tip, "那台 Mac 的屏幕没遮住")
        clock.pass(6, on: screen)
        XCTAssertEqual(tip, "那台 Mac 没锁上屏", "说过一遍，再排回自己的位置")
        screen.press("关掉这条提示")
        XCTAssertEqual(tip, "那台 Mac 的屏幕没遮住", "还留着，等人处理")
    }

    /// 小窗只看不动，要人操作的都不说。画面不是最新的还是要说，正盯着编译的人会看错。
    func testTheMiniWindowSaysOnlyWhatMatters() {
        model.isMini = true
        model.asksAboutClipboard = true
        model.showsStatistics = true
        enter(problems: [.accessibilityDenied, .lockFailed])
        XCTAssertEqual(screen.texts, [])
        model.problems = [.accessibilityDenied, .pictureRecovering]
        screen.settle()
        assertSays("画面正在恢复")
        assertButtons([])
        // 说着说着进出小窗，按钮跟着变。
        (model.isMini, model.showsStatistics, model.problems) = (false, false, [.pictureRecovering])
        screen.settle()
        assertButtons(["刷新画面"])
        model.isMini = true
        screen.settle()
        assertButtons([])
    }

    /// 换一次屏幕大小，那边的画面总要断一两秒。一闪而过的提示只会让人以为出了事。
    func testAShortGapInThePictureIsNotMentioned() {
        enter()
        change { $0.untilRecoveryIsSlow = .seconds(30) }
        for _ in 0..<3 {
            model.problems = [.pictureRecovering]
            screen.wait(upTo: 0.1)
            XCTAssertNil(tip, "还没到时候")
            model.problems = []
            screen.settle()
        }
        change { $0.untilRecoveryIsSlow = .milliseconds(150) }
        model.problems = [.pictureRecovering]
        screen.settle()
        XCTAssertTrue(screen.wait(upTo: 10) { tip == "画面正在恢复，现在看到的不是最新的" }, "真的断久了要说")
        model.problems = []
        XCTAssertTrue(screen.wait(upTo: 10) { tip == nil }, "好了就不留")
        change { $0.untilRecoveryIsSlow = .seconds(30) }
        model.problems = [.pictureRecovering]
        screen.wait(upTo: 0.1)
        XCTAssertNil(tip, "下一次重新等")
    }

    /// 小窗放不下说明和别的办法，出了什么事、要不要重连还是得说清楚，而且不能被切掉。
    func testTheMiniWindowShowsAShortCard() throws {
        (model.isMini, model.unreachableReason) = (true, .silent)
        screen = makeScreen(width: 320, height: 200)
        model.screen = .locked
        for (phase, problems) in [(.reconnecting(since: .now), []), (.ended(.unreachable), []), (.ended(.byHost(.takenOver(by: "随身的 MacBook Pro", address: "192.0.2.77", at: .now))), []),
                                  (.connected, [.captureFailed])] as [(ConnectionPhase, [HostProblem])] {
            enter(phase, problems: problems)
            let card = try XCTUnwrap(self.card), room = try XCTUnwrap(screen.window.contentView).bounds.insetBy(dx: 16, dy: 16)
            assertSays(card.title)
            XCTAssertFalse(try screen.says(XCTUnwrap(card.detail)))
            assertButtons(card.buttons.map(\.title))
            for part in screen.elements where ([card.title] + screen.buttonNames).contains(part.label + part.value) { XCTAssertTrue(room.contains(part.frame), "\(part)") }
        }
    }

    // MARK: 放在哪里

    /// 提示原来贴着顶边，正好盖住那台 Mac 的菜单栏。
    func testTipsLeaveTheMenuBarOfThatMacAlone() throws {
        func top(of text: String, in screen: Offscreen) throws -> CGFloat { try XCTUnwrap(screen.window.contentView).bounds.height - XCTUnwrap(screen.elements.first { $0.value.contains(text) || $0.label.contains(text) }).frame.maxY }
        model.asksAboutClipboard = true
        (model.displays, model.showing) = ([.sample(1, "内建显示器", isMain: true)], 1)
        enter()
        XCTAssertGreaterThanOrEqual(try top(of: "剪贴板", in: screen), 36)
        XCTAssertLessThan(try top(of: "剪贴板", in: screen), 100, "锁屏的密码框在中间偏下，不能被盖住")
        // 窗口比画面高，上面留着黑边：从画面的顶边算起。
        let tall = makeScreen(width: 900, height: 900), picture = 900.0 * 1964 / 3024
        let placeInTall = try top(of: "剪贴板", in: tall)
        XCTAssertGreaterThanOrEqual(placeInTall, (900 - picture) / 2 + 36)
        // 全屏时胶囊从同一个地方滑下来，不能叠在一起。
        window.showsCapsule = true
        for one in [screen, tall] { one.settle() }
        XCTAssertGreaterThanOrEqual(try top(of: "剪贴板", in: screen), 56)
        XCTAssertEqual(try top(of: "剪贴板", in: tall), placeInTall, accuracy: 0.5, "本来就在它下面，不用动")
        window.showsCapsule = false
        // 那台 Mac 报来的大小可能是任何东西。
        for (width, height) in [(0, 0), (-1, 5), (Int.max, Int.max), (1, Int.max)] {
            (model.displays[0].width, model.displays[0].height) = (width, height)
            screen.settle()
            assertSays("剪贴板")
        }
    }

    /// 窗口最小又开着文件面板时，英文的提示被按钮挤成窄窄一条，折了十行。放不下就把按钮换到字下面；放得下的，还在同一行。
    func testButtonsMoveBelowTheWordsWhenThereIsNoRoom() throws {
        func layOut(_ title: String, _ detail: String?, _ names: [String], width: CGFloat) throws -> (words: CGRect, buttons: [CGRect], height: CGFloat) {
            let tip = RemoteTip(id: .notice(title), symbol: "doc.on.clipboard", title: title, detail: detail, buttons: names.map { RemoteStatus.Button(title: $0) {} })
            let screen = Offscreen(StatusTip(tip: tip, areas: ClickableAreas()) {}, width: width)
            // 按钮叫 Share，标题也以 Share 开头，要整个对上。
            func frame(_ name: String) throws -> CGRect { try XCTUnwrap(screen.elements.first { [$0.label, $0.value].contains(name) }, "没有「\(name)」，只有 \(screen.texts)").frame }
            return (try frame(title), try names.map(frame), try XCTUnwrap(screen.window.contentView).bounds.height)
        }
        let question = "Share the clipboard between the two Macs?", detail = "Copy text, images, or files on one, and paste them on the other.", answers = ["No Thanks", "Share"]
        let narrow = try layOut(question, detail, answers, width: 316), wide = try layOut(question, detail, answers, width: 620)
        for button in narrow.buttons { XCTAssertLessThan(button.maxY, narrow.words.minY, "在字下面") }
        XCTAssertLessThan(narrow.height, 150)
        for button in wide.buttons { XCTAssertGreaterThan(button.minX, wide.words.maxX, "在同一行") }
        XCTAssertLessThan(wide.height, 80)
        let short = try layOut("已锁屏", nil, ["按指纹解锁"], width: 316)
        XCTAssertGreaterThan(short.buttons[0].minX, short.words.maxX, "字短，窄也放得下")
    }

    // MARK: 标题栏里名字下面的一行

    private var subtitle: String { RemoteStatusWording(model: model, window: window).subtitle }

    /// 平时空着，只写最要紧的一条。
    func testTheSubtitleSaysOneThingAtMost() {
        enter()
        XCTAssertEqual(subtitle, "")
        model.sendsClipboard = true
        XCTAssertEqual(subtitle, "剪贴板共用中")
        change { $0.untilNetworkChanged = .zero }
        model.statistics.roundTrip = 120.4
        XCTAssertTrue(screen.wait(upTo: 10) { subtitle == "网络有点慢 · 120 ms" })
        model.isControlling = false
        XCTAssertEqual(subtitle, "点一下画面继续")
        model.isMini = true
        XCTAssertEqual(subtitle, "")
        (model.isMini, model.hasPicture) = (false, false)
        XCTAssertEqual(subtitle, "", "还没有画面可点")
    }

    /// 慢的时候要知道走的哪条路：人在家却绕了私有网络，和本来就在外面，要做的事不一样。
    func testASlowNetworkSaysWhichWayItGoes() {
        change { $0.untilNetworkChanged = .zero }
        enter()
        model.statistics.roundTrip = 120.4
        XCTAssertTrue(screen.wait(upTo: 10) { subtitle == "网络有点慢 · 120 ms" }, "还不知道就不写")
        for (kind, name) in [(ConnectionRoute.Kind.privateNetwork, "私有网络"), (.localNetwork, "同一网络")] {
            model.route = ConnectionRoute(kind: kind, address: "192.0.2.10")
            (model.statistics.roundTrip, model.statistics.loss) = (120.4, 0)
            XCTAssertTrue(screen.wait(upTo: 10) { subtitle == "网络有点慢 · 120 ms · \(name)" }, subtitle)
            (model.statistics.roundTrip, model.statistics.loss) = (3, 0.052)
            XCTAssertTrue(screen.wait(upTo: 10) { subtitle == "网络有点慢 · 丢包 5% · \(name)" }, subtitle)
        }
        model.statistics.loss = 0
        XCTAssertTrue(screen.wait(upTo: 10) { subtitle.isEmpty }, "不慢就没人要看")
    }

    /// 忽快忽慢时不跟着闪。只是丢包多的时候，往返可能很短，写出来反而不像慢。
    func testSlownessIsNotSaidForAMoment() {
        change { $0.untilNetworkChanged = .seconds(60) }
        enter()
        for _ in 0..<2 {
            for roundTrip in [300.0, 5] {
                model.statistics.roundTrip = roundTrip
                screen.settle()
                XCTAssertEqual(subtitle, "", "只慢一下不算")
            }
        }
        RemoteTips.rules.untilNetworkChanged = .zero
        model.statistics.loss = 0.052
        XCTAssertTrue(screen.wait(upTo: 10) { subtitle == "网络有点慢 · 丢包 5%" })
        RemoteTips.rules.untilNetworkChanged = .seconds(60)
        for loss in [0, 0.052] {
            model.statistics.loss = loss
            screen.settle()
            XCTAssertFalse(subtitle.isEmpty, "只好一下也不算")
        }
        RemoteTips.rules.untilNetworkChanged = .zero
        (model.statistics.roundTrip, model.statistics.loss) = (.nan, .infinity)
        XCTAssertTrue(screen.wait(upTo: 10) { subtitle.isEmpty })
        model.statistics.roundTrip = 1e300
        XCTAssertTrue(screen.wait(upTo: 10) { subtitle == "网络有点慢 · 99999 ms" })
        model.phase = .reconnecting(since: .now)
        screen.settle()
        XCTAssertNil(window.network.slowness, "断开以后，量到的都是旧的")
    }

    /// 那台 Mac 换好了桌面，画面也来了。
    private func desktopArrives(_ width: Int, _ height: Int, picture: CGSize? = nil) {
        var screen = DisplayInfo.sample(9, "虚拟屏", isMain: true, isVirtual: true)
        (screen.width, screen.height) = (width, height)
        (model.displays, model.showing, model.pictureSize) = ([screen], 9, picture ?? CGSize(width: width, height: height))
    }

    /// 换一次大小，那边要重建一块屏，得一两秒，这当中旧画面一直顶着。不说的话，人会以为没换成，又去拖一次。
    func testChangingTheDesktopSizeIsSaidUntilTheNewPictureArrives() {
        let changing = "正在换桌面大小…"
        change { ($0.untilResizeIsSaid, $0.untilResizeIsGivenUp) = (.zero, .seconds(60)) }
        model.request.virtualDisplay = .window(800, 560)
        desktopArrives(1_600, 1_120)
        enter()
        model.sendsClipboard = true
        screen.wait(upTo: 0.2)
        XCTAssertEqual(subtitle, "剪贴板共用中", "刚连上，已经是这么大")

        model.request.virtualDisplay = .window(960, 560)
        XCTAssertTrue(screen.wait(upTo: 10) { subtitle == changing }, subtitle)
        // 屏先换好，那么大的画面要过一会儿才到。
        desktopArrives(1_920, 1_120, picture: CGSize(width: 1_600, height: 1_120))
        screen.wait(upTo: 0.2)
        XCTAssertEqual(subtitle, changing, "眼前的还是旧画面")
        model.pictureSize = CGSize(width: 1_920, height: 1_120)
        XCTAssertTrue(screen.wait(upTo: 10) { subtitle == "剪贴板共用中" }, subtitle)

        // 路窄的时候，送来的画面比那块屏小，形状一样就是到了。
        model.request.virtualDisplay = .window(2_560, 1_415)
        XCTAssertTrue(screen.wait(upTo: 10) { subtitle == changing }, subtitle)
        desktopArrives(5_120, 2_828, picture: CGSize(width: 2_560, height: 1_414))
        XCTAssertTrue(screen.wait(upTo: 10) { subtitle == "剪贴板共用中" }, subtitle)

        // 断着的时候改的，连回来再说。
        model.phase = .reconnecting(since: .now)
        model.request.virtualDisplay = .window(800, 560)
        screen.settle()
        XCTAssertEqual(subtitle, "")
        model.phase = .connected
        XCTAssertTrue(screen.wait(upTo: 10) { subtitle == changing }, subtitle)
        model.isMini = true
        XCTAssertEqual(subtitle, "")
    }

    /// 快的一下就换好了，不闪这一下。没换成的有提示，说不清的过一阵就不说了，不能一直挂着。
    func testChangingTheDesktopSizeIsNotSaidForNothing() {
        let changing = "正在换桌面大小…"
        change { ($0.untilResizeIsSaid, $0.untilResizeIsGivenUp) = (.seconds(60), .seconds(60)) }
        model.request.virtualDisplay = .window(800, 560)
        desktopArrives(1_600, 1_120)
        enter()
        model.request.virtualDisplay = .window(960, 560)
        screen.wait(upTo: 0.2)
        XCTAssertEqual(subtitle, "")
        desktopArrives(1_920, 1_120)
        screen.settle()

        RemoteTips.rules.untilResizeIsSaid = .zero
        model.request.virtualDisplay = .window(880, 560)
        XCTAssertTrue(screen.wait(upTo: 10) { subtitle == changing }, subtitle)
        model.problems = [.virtualDisplayFailed]
        XCTAssertTrue(screen.wait(upTo: 10) { subtitle == "" }, "没换成，提示里说了")
        // 上一次没成的还记着，这一次照样在换。
        RemoteTips.rules.untilResizeIsGivenUp = .milliseconds(50)
        var said: [Bool] = []
        let watching = ModelFollower { [window] in said.append(window.desktopSize.isChanging) }
        model.request.virtualDisplay = .window(720, 560)
        XCTAssertTrue(screen.wait(upTo: 10) { said == [false, true, false] }, "等不到就不说了：\(said)")
        withExtendedLifetime(watching) {}
        // 关了屏幕的时候那边不会换，要等点亮。
        (model.problems, model.isScreenOff) = ([], true)
        RemoteTips.rules.untilResizeIsGivenUp = .seconds(60)
        model.request.virtualDisplay = .window(640, 560)
        screen.wait(upTo: 0.2)
        XCTAssertEqual(subtitle, "")
        model.isScreenOff = false
        XCTAssertTrue(screen.wait(upTo: 10) { subtitle == changing }, subtitle)
        // 换回看它自己的屏幕，不是换大小。
        model.request.virtualDisplay = nil
        XCTAssertTrue(screen.wait(upTo: 10) { subtitle == "" }, subtitle)
    }

    // MARK: 统计

    private func says(_ statistics: SessionStatistics, chosenFrames: Int? = nil, isDetailed: Bool = false) -> [String] {
        Offscreen(StatisticsPanel(statistics: statistics, chosenFrames: chosenFrames, isDetailed: .constant(isDetailed), areas: ClickableAreas()), width: 236).texts
    }

    func testStatisticsShowFiveLinesFirst() {
        model.showsStatistics = true
        model.statistics.shownFrames = 59
        model.statistics.receivedBitsPerSecond = 38_240_000
        model.statistics.roundTrip = 3.2
        model.statistics.loss = 0.004
        model.statistics.latency = PictureLatency(encode: 5.1, network: 1.6, decode: 3.2, display: 8.7)
        model.statistics.soundBuffer = 24
        model.statistics.host = HostStatistics(width: 3024, height: 1964, capturedFrames: 60, encodedFrames: 58, targetFrames: 60, encodeMicroseconds: 5_100, bitsPerSecond: 38_000_000)
        enter()
        assertSays("18.6 ms", "不含按键送过去的时间", "59 帧/秒", "0.4%", "38.2 Mb/s", "清晰")
        for part in ["3024 × 1964", "3.2 ms", "5.1 ms", "走哪条路"] { XCTAssertFalse(screen.says(part), part) }
        screen.press("详细")
        assertSays("3024 × 1964", "3.2 ms", "5.1 ms", "1.6 ms", "8.7 ms", "24.0 ms", "60 帧/秒", "58 帧/秒")
        XCTAssertTrue(screen.texts.contains { $0.contains("走哪条路") && $0.contains("—") }, "\(screen.texts)")
        model.route = ConnectionRoute(kind: .privateNetwork, address: "100.64.0.12")
        screen.settle()
        XCTAssertTrue(screen.texts.contains { $0.contains("走哪条路") && $0.contains("私有网络") }, "\(screen.texts)")
        XCTAssertEqual(screen.texts.filter { $0.contains("5.1 ms") }.count, 1, "同一个数不说两遍")
        screen.press("收起")
        XCTAssertFalse(screen.says("3024 × 1964"))
    }

    func testStatisticsAdmitWhatIsUnknown() {
        XCTAssertTrue(says(SessionStatistics()).contains { $0.contains("—") }, "还没量到就写横线，不写 0")
    }

    /// 人没选过帧率时，给少了也是应用自己定的，不用说。
    func testStatisticsSayWhenThatMacCannotKeepUp() {
        var statistics = SessionStatistics()
        statistics.host.targetFrames = 60
        XCTAssertTrue(says(statistics, chosenFrames: 120).contains { $0.contains("选了 120 帧") && $0.contains("送 60 帧") })
        XCTAssertFalse(says(statistics).contains { $0.contains("选了") })
    }

    /// 数字来自那台 Mac，可能是任何东西。
    func testNonsenseNumbersDoNotCrash() {
        var statistics = SessionStatistics()
        statistics.roundTrip = .nan
        statistics.loss = .infinity
        statistics.receivedBitsPerSecond = .min
        statistics.latency = PictureLatency(encode: -.infinity, network: 1e300, decode: -5, display: .nan)
        statistics.host = HostStatistics(width: .max, height: .min, capturedFrames: .min, encodedFrames: .max, targetFrames: .min, encodeMicroseconds: .max)
        XCTAssertFalse(says(statistics, chosenFrames: 60, isDetailed: true).isEmpty)
    }

    // MARK: 用词

    /// DESIGN.md 的用词表：这些词只有写程序的人懂。
    static let jargon = ["对方", "被控 Mac", "码率", "撤销授权", "主控端", "被控端", "客户端", "会话", "接管", "握手", "编码", "关键帧", "虚拟屏", "隧道", "端口", "截获", "控制态", "UDP", "确定", "好的", "重新获取画面"]

    /// 每张卡片一句标题、最多两个按钮、最多一个用强调色的；每一句都照用词表写。
    func testEveryCardAndTipIsShortAndPlain() {
        var cards: [RemoteStatus] = [], tips: [RemoteTip] = []
        func look() {
            card.map { cards.append($0) }
            RemoteTips.rules.setTimes(RemoteTips.shortcutsKey, 0)
            let fresh = RemoteTips()
            fresh.follow(model)
            while let tip = fresh.current {
                tips.append(tip)
                // 点开以后还有一条。
                if tip.id == .shortcutsStayLocal { tip.buttons.first?.press() }
                if fresh.current?.id == tip.id { fresh.close(tip) }
            }
        }
        (window.showDevices, window.openLocalNetworkSettings, window.openWebPage) = ({}, {}, { _ in })
        for step in [ConnectionStep.finding, .confirmingOwner, .opening, .waitingForPicture] {
            (model.phase, model.step, model.hasPicture) = (.connecting, step, false)
            look()
        }
        let endings: [ConnectionEnd] = [.byHost(.takenOver(by: "随身的 MacBook Pro", address: "192.0.2.77", at: .now)), .byHost(.unpaired), .byHost(.stoppedAtHost), .byHost(.hostQuit),
                                        .byHost(.versionMismatch(host: 0)), .byHost(.versionMismatch(host: 9)), .unreachable, .asleep, .shutDown, .localNetworkDenied, .refused, .notAuthenticated, .realtimeBlocked, .hostLocalNetworkDenied]
        for reason in [nil, UnreachableReason.offline, .noPrivateNetwork, .privateAddressUnknown, .hostNotRunning, .portBlocked, .silent] {
            model.unreachableReason = reason
            for phase in endings.map(ConnectionPhase.ended) + [.reconnecting(since: .now)] {
                model.phase = phase
                look()
            }
        }
        model.unreachableReason = .hostNotRunning
        model.terminal = TerminalAccess(userName: "demo", hostKeys: [], isRemoteLoginOn: true, isKeyAuthorized: true)
        for call in [HostCall.calling, .failed("没能叫起来"), .started] { model.hostCall = call; look() }
        model.phase = .reconnecting(since: .now)
        (model.powerCommand, model.powerProgress) = (.restart, .committed)
        look()
        (model.powerCommand, model.powerProgress, model.hostCall) = (nil, nil, nil)
        (model.phase, model.hasPicture) = (.connected, true)
        change { $0.untilSoundIsTrusted = .seconds(60) }
        for problem in HostProblem.allCases {
            for shape in [nil, VirtualDisplayShape(width: 1512, height: 945, scale: 2), .window(1120, 704)] {
                (model.problems, model.request.virtualDisplay) = ([problem], shape)
                look()
            }
        }
        model.problems = []
        for failure in [ScreenCoverFailure.passwordNotImmediate, .passwordUnknown, .accessibilityDenied, .inputNotBlocked, .pictureNotExcluded, .takenBackRecently, .interrupted] {
            for isTryingAgain in [false, true] {
                (model.screenCover.failure, model.screenCover.isAwaited) = (failure, isTryingAgain)
                look()
            }
        }
        (model.abilities, model.unlock.userName) = ([.unlock], "demo")
        for hasPassword in [false, true] {
            for failure in [nil, ScreenCoverFailure.passwordNotImmediate] {
                (model.screen, model.unlock.hasPassword, model.screenCover) = (.locked, hasPassword, RemoteScreenCover())
                model.screenCover.failure = failure
                look()
            }
        }
        (model.abilities, model.screenCover) = ([], RemoteScreenCover())
        for screen in [ScreenState.locked, .loginWindow] { model.screen = screen; look() }
        (model.screen, model.problems) = (.locked, [.captureFailed])
        look()
        (model.screen, model.problems) = (.unlocked, [])
        model.isScreenOff = true
        look()
        model.isScreenOff = false
        for progress in [PowerProgress.waitingForApps, .cancelled, .failed] { model.powerProgress = progress; look() }
        model.leftHoldingCommand = true
        for version in [OperatingSystemVersion.macOS(26, 7), .macOS(27, 3)] {
            change { $0.systemVersion = version }
            for hint in [InputHint.shortcutsStayLocal, .onlyChosenAppsAllowed, .secureInputActive] { model.inputHint = hint; look() }
        }
        (model.problems, model.controlsOnlyChosenApps, model.hostSystem) = ([.accessibilityDenied], true, "Mac mini · macOS 27.3")
        look()
        (model.problems, model.controlsOnlyChosenApps, model.hostSystem) = ([], false, "Mac mini · macOS 26.4")
        for files in [CopiedFilesStatus.sending(count: 3, progress: 0.5, pastes: true), .sending(count: 3, progress: 0.5, pastes: false), .fetching(count: 3, progress: 0.5), .notFetched(FileCopy(id: UUID(), count: 3, bytes: 5))] {
            model.copiedFiles = files
            look()
        }
        model.asksAboutClipboard = true
        look()
        XCTAssertGreaterThan(cards.count, 40)
        XCTAssertGreaterThan(Set(tips.map(\.title)).count, 16)
        for tip in tips { XCTAssertNotNil(NSImage(systemSymbolName: tip.symbol, accessibilityDescription: nil), "没有图标 \(tip.symbol)") }
        for card in cards {
            XCTAssertLessThanOrEqual(card.buttons.count, 2, card.title)
            XCTAssertLessThanOrEqual(card.buttons.filter { $0.role == .recommended }.count, 1, card.title)
            XCTAssertLessThanOrEqual(card.title.count, 30, card.title)
        }
        var texts: Set<String> = []
        for card in cards {
            texts.formUnion([card.title, card.detail ?? "", card.late?.detail ?? ""])
            texts.formUnion((card.buttons + card.detours).map(\.title))
        }
        for tip in tips {
            texts.formUnion([tip.title, tip.detail ?? ""])
            texts.formUnion(tip.buttons.map(\.title))
        }
        for text in texts { for word in Self.jargon { XCTAssertFalse(text.contains(word), "「\(text)」里有「\(word)」") } }
    }

    /// 出错时这些话原样给人看。
    func testErrorsSpeakPlainly() {
        let errors: [LinkError] = [.closed, .timedOut, .refused("没有配对，或者那台 Mac 取消了配对"), .notListening, .wrongDevice, .portInUse(7_790), .localNetworkDenied]
        for text in errors.map(\.localizedDescription) { for word in Self.jargon + ["设备"] { XCTAssertFalse(text.contains(word), "「\(text)」里有「\(word)」") } }
        // 第一次配对就可能碰上。和首页说的是同一件事，还要说清去哪里、打开谁。
        for words in ["没给「本地网络」授权", "「系统设置 → 隐私与安全性 → 本地网络」", "打开 PeaceDesk"] { XCTAssertTrue(LinkError.localNetworkDenied.localizedDescription.contains(words), words) }
    }
}

extension RemoteTips.Rules {
    /// 说过几次只记在内存里，不往这台 Mac 上写；也不等淡出。键盘怎么收回来默认当作早就说过了，免得每个测试里都冒出来。
    @MainActor static func inMemory(keyboardHints: Int = 3) -> Self {
        final class Box { var times: [String: Int] = [:] }
        let box = Box()
        box.times[RemoteTips.keyboardKey] = keyboardHints
        var rules = Self()
        rules.fades = false
        rules.untilRecoveryIsSlow = .zero
        rules.times = { box.times[$0, default: 0] }
        rules.setTimes = { box.times[$0] = $1 }
        return rules
    }
}

/// 自己拨的钟：不拨就不走，拨过了谁的点，谁就醒来。
@MainActor final class HandClock {
    private var now = Duration.zero
    private var sleepers: [UUID: (until: Duration, wake: CheckedContinuation<Void, Never>)] = [:]
    /// 叫醒了、还没醒过来的。系统叫醒它们要绕到别的线程再回来，机器忙时主线程空转几十圈也等不到。
    private(set) var waking: Set<UUID> = []

    func wait(_ time: Duration) async {
        let id = UUID(), end = now + time
        await withTaskCancellationHandler {
            await withCheckedContinuation { wake in
                if Task.isCancelled || end <= now { wake.resume() } else { sleepers[id] = (end, wake) }
            }
        } onCancel: { Task { @MainActor in self.sleepers.removeValue(forKey: id)?.wake.resume() } }
        waking.remove(id)
    }

    func advance(by time: Duration) {
        now += time
        for (id, sleeper) in sleepers where sleeper.until <= now {
            sleepers[id] = nil
            waking.insert(id)
            sleeper.wake.resume()
        }
    }

    /// 一秒一秒地拨。每一秒里该醒的都醒了、该做的都做完，才拨下一秒。
    func pass(_ seconds: Int, on screen: Offscreen) {
        for _ in 0..<seconds {
            screen.settle()
            advance(by: .seconds(1))
            screen.wait(upTo: 30) { waking.isEmpty }
        }
        screen.settle()
    }
}

extension NSEvent {
    /// 只在本进程里转交给窗口，不经过系统。
    @MainActor static func pressing(_ characters: String, code: UInt16, flags: NSEvent.ModifierFlags = [], in window: NSWindow? = nil) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: window?.windowNumber ?? 0, context: nil,
                         characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)!
    }
}

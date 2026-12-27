import PeaceDeskCore
import SwiftUI
import XCTest
@testable import PeaceDeskHostKit

@MainActor final class HostUIPagesTests: XCTestCase {
    private let log = ActionLog()
    private let state = HostWindowState()

    private func page(_ page: HostPage = .home, _ change: (HostModel) -> Void = { _ in }) -> (OffscreenPage, HostModel) {
        let model = log.model(change)
        state.page = page
        return (OffscreenPage(HostWindowView(model: model, state: state), size: HostWindowView.initialSize), model)
    }

    // MARK: 结论

    func testHomeSaysWhetherThisMacCanBeReached() {
        let (page, model) = page()
        XCTAssertTrue(page.shows("可以连接"))
        XCTAssertTrue(page.shows("书房的 Mac mini"), "那边看到的就是这个名字")
        XCTAssertFalse(page.shows("要处理的问题"), "没有问题就整段不出现")
        model.isAccepting = false
        page.settle()
        XCTAssertTrue(page.shows("没人能连进来：已停止接受连接"))
    }

    /// 以前检查里有要处理的，这里照样是绿色的「可以连接」。
    func testHomeSaysTheConsequence() {
        XCTAssertTrue(page { $0.checks = Sample.checks(Sample.openLaptop) }.0.shows("现在能连，但合上盖子就断"))
        XCTAssertTrue(page { $0.checks = Sample.checks(launchAgent: .notLoaded) }.0.shows("现在能连，但重启以后就断"))
    }

    func testHomeSaysWhyNobodyCanGetIn() {
        let (page, model) = page { $0.listeningFailure = "Address already in use" }
        XCTAssertTrue(page.shows("没人能连进来，正在自动重试"))
        XCTAssertFalse(page.shows("Address already in use"), "系统的原话只在悬停时看得到")
        model.listeningFailure = nil
        model.addresses = []
        page.settle()
        XCTAssertTrue(page.shows("没有连上网络"))
    }

    func testHomeShowsWhoIsInControlAndCanEndIt() throws {
        let (page, _) = page { $0.controller = Sample.controller() }
        XCTAssertTrue(page.shows("「随身的 MacBook Pro」正在控制"))
        XCTAssertTrue(page.shows("已 12 分钟"))
        XCTAssertTrue(page.shows("要在那台 Mac 上重新点「连接」"), "断开以后不会自己连回来")
        try page.press("断开")
        XCTAssertEqual(log.actions, [.disconnectController])
    }

    /// 平时没有理由去点「停止」，顶上就不放这个按钮。
    func testHomeOffersOnlyWhatIsNeededNow() throws {
        let (page, model) = page()
        for button in ["断开", "停止接受连接", "恢复接受连接"] { XCTAssertFalse(page.buttons.contains(button), button) }
        model.isAccepting = false
        page.settle()
        try page.press("恢复接受连接")
        XCTAssertEqual(log.actions, [.resumeAccepting])
    }

    // MARK: 要处理的问题

    /// 那句话左边的圆点或者图标是什么颜色，取最鲜艳的那一点。
    private func mark(beside title: String, on page: OffscreenPage) throws -> NSColor {
        let image = page.image(), text = try page.frame(of: title), scale = CGFloat(image.pixelsWide) / image.size.width
        // 图从上往下数，窗口从下往上数。
        let y = Int((image.size.height - text.midY) * scale), colors = (Int((text.minX - 26) * scale)..<Int(text.minX * scale)).compactMap { image.colorAt(x: $0, y: y)?.usingColorSpace(.sRGB) }
        return try XCTUnwrap(colors.max { $0.saturationComponent < $1.saturationComponent })
    }

    /// 能去处理的都有按钮；没有按钮的，说明里写清怎么做。
    func testEveryProblemIsListedWithWhatToDo() throws {
        for problem in HostProblem.allCases {
            log.actions = []
            let (page, model) = page { $0.problems = [problem] }, check = problem.check(in: model)
            XCTAssertTrue(page.shows("要处理的问题"))
            XCTAssertTrue(page.shows(check.title), check.title)
            XCTAssertTrue(page.shows(check.detail), check.detail)
            for button in check.buttons { try page.press(button.title) }
            XCTAssertEqual(log.actions, check.buttons.map(\.action))
        }
        // 授权在这一份退出之前不生效。只有「去打开」的话，开关明明开着，这里还是老样子，看着像怎么开都没用。
        let model = log.model()
        XCTAssertEqual(HostProblem.screenRecordingDenied.check(in: model).buttons.map(\.action), [.requestPermission(.screenRecording), .reopen])
        XCTAssertTrue(HostProblem.screenRecordingDenied.check(in: model).detail.contains("重新打开 PeaceDeskHost 才生效"))
        XCTAssertEqual(HostProblem.lockFailed.check(in: model).buttons.map(\.action), [.lockScreen])
        XCTAssertEqual(HostProblem.captureFailed.check(in: model).buttons.map(\.action), [.reopen])
    }

    func testIssuesFoundByCheckingLeadToTheirSettings() throws {
        let (page, _) = page { $0.checks = Sample.checks(launchAgent: .notLoaded) { $0.isFileVaultOn = nil } }
        XCTAssertTrue(page.shows("登录时不会自动打开"))
        XCTAssertFalse(page.shows("文件保险箱"), "没查出来的不下结论")
        XCTAssertFalse(page.shows("储存空间"), "通过的不列")
        XCTAssertFalse(page.shows("停电、重启以后"), "应用查不出来的在另一页")
        try page.press("去打开")
        XCTAssertEqual(log.actions, [.openSettings(.loginItems)])
    }

    /// 以前「屏幕共享没有开」和看不到画面一样，都是橙色三角。什么都急，真急的就不显眼了。
    func testWhatCanWaitIsOnlyCountedOnTheFirstPage() throws {
        let (page, model) = page { $0.checks = Sample.checks { ($0.isScreenSharingListening, $0.idleSleepMinutesOnAC, $0.remoteLogin) = (false, 10, .acceptsPassword) } }
        let titles = ["「屏幕共享」没有开", "停在登录窗口时会睡着", "「远程登录」还能用密码进来"]
        XCTAssertFalse(page.shows("要处理的问题"))
        for title in titles { XCTAssertFalse(page.shows(title), title) }
        try page.press("出门前还有 3 件事值得做")
        XCTAssertEqual(state.page, .departure)
        for title in titles { XCTAssertTrue(page.shows(title), title) }
        try page.press("返回")
        model.checks = Sample.checks()
        page.settle()
        XCTAssertFalse(page.shows("值得做"), "没有就不出现")
    }

    func testOnlyWhatBreaksTheConnectionIsOrange() throws {
        let checks = Sample.checks(launchAgent: .notLoaded) { $0.isScreenSharingListening = false }
        let urgent = try mark(beside: "登录时不会自动打开", on: page { $0.checks = checks }.0), calm = try mark(beside: "「屏幕共享」没有开", on: page(.departure) { $0.checks = checks }.0)
        XCTAssertGreaterThan(urgent.saturationComponent, 0.5, "\(urgent)")
        XCTAssertLessThan(calm.saturationComponent, 0.2, "\(calm)")
    }

    /// 急的留在首页，不急的才挪走，一件都不能两头不见。
    func testEveryFindingIsOnExactlyOnePage() {
        let checks = Sample.checks(launchAgent: .notLoaded) { ($0.isScreenSharingListening, $0.freeDiskBytes) = (false, 500_000_000) } + [.blankWhenLocked()]
        let model = log.model { $0.checks = checks }, found = checks.filter { $0.status == .needsAttention }
        XCTAssertEqual(found.count, 4)
        XCTAssertEqual(model.issues.map(\.title), ["登录时不会自动打开", "硬盘快满了", "锁屏后，从外面看不到画面"])
        XCTAssertEqual(model.worthDoing.map(\.title), ["「屏幕共享」没有开"])
        XCTAssertEqual(Set((model.issues + model.worthDoing).map(\.title)), Set(found.map(\.title)))
    }

    /// 锁不锁由人选，应用不替他定。
    func testBlankLockScreenOffersBothWays() throws {
        let (page, _) = page { $0.checks = [.blankWhenLocked()] + Sample.checks() }
        try page.press("继续锁屏")
        try page.press("断开后不锁屏")
        XCTAssertEqual(log.actions, [.keepLocking, .setLocksWhenDisconnected(false)])
    }

    /// 系统弹窗在等人点的时候，再点一次没有用。
    func testTakingAPictureShowsItIsBusy() {
        for (place, button, isUrgent) in [(HostPage.home, "再试一次", true), (.departure, "现在就试", false)] {
            let check = HostCheck(title: "取一次画面", status: .needsAttention, detail: "说明", buttons: [HostButton(button, .takePicture)], isUrgent: isUrgent)
            let (page, model) = page(place) { $0.checks = [check] }
            XCTAssertTrue(page.buttons.contains(button), button)
            model.pictureTrial = .trying
            page.settle()
            XCTAssertTrue(page.shows("取一次画面"))
            XCTAssertFalse(page.buttons.contains(button), button)
        }
    }

    // MARK: 没试过锁屏

    /// 以前一个字不提，人第一次断开就可能把自己关在外面。这不是毛病，圆点照样是绿的。
    func testALockThatWasNeverTriedIsSaidWithoutAlarm() throws {
        let (page, model) = page { $0.isBlankWhenLocked = nil }
        XCTAssertTrue(page.shows("还没试过锁屏后能不能从外面看到"))
        XCTAssertTrue(page.shows("断开就会锁屏。现在试一遍，约两分钟，要有人在旁边。"))
        XCTAssertFalse(page.shows("要处理的问题"))
        var color = try mark(beside: "可以连接", on: page)
        XCTAssertGreaterThan(color.greenComponent, color.redComponent + 0.2, "绿的：\(color)")

        model.checks = [.blankWhenLocked()] + Sample.checks()
        page.settle()
        color = try mark(beside: "可以连接", on: page)
        XCTAssertGreaterThan(color.redComponent, color.greenComponent + 0.2, "真的看不到，才是橙的：\(color)")
    }

    func testTryingTheLockAsksFirstAndThenShowsTheProgress() throws {
        var asked: [Confirmation] = [], answer = false
        state.confirm = {
            asked.append($0)
            return answer
        }
        let (page, _) = page { $0.isBlankWhenLocked = nil }
        try page.press("锁屏试一遍…")
        page.settle { asked.count == 1 }
        XCTAssertEqual(asked, [.rehearsing])
        XCTAssertEqual(log.actions, [], "没同意就什么都不做")
        XCTAssertEqual(state.page, .home)
        answer = true
        try page.press("锁屏试一遍…")
        page.settle { !log.actions.isEmpty }
        XCTAssertEqual(log.actions, [.runProbe])
        XCTAssertEqual(state.page, .departure, "做到哪一步、怎么停、结果，都在那一页")
    }

    func testTheUntriedLockIsSaidOnlyWhenItMatters() {
        func isSaid(_ change: (HostModel) -> Void = { _ in }) -> Bool {
            page {
                $0.isBlankWhenLocked = nil
                change($0)
            }.0.shows("还没试过锁屏后")
        }
        XCTAssertTrue(isSaid())
        XCTAssertFalse(isSaid { $0.isBlankWhenLocked = false }, "看得到")
        XCTAssertFalse(isSaid { $0.isBlankWhenLocked = true }, "看不到，另有一条")
        XCTAssertFalse(isSaid { $0.locksWhenDisconnected = false }, "断开不锁屏，就没有这回事")
        XCTAssertFalse(isSaid { $0.problems = [.screenRecordingDenied] }, "还没有录屏授权，锁不锁都看不到")
        XCTAssertFalse(isSaid { $0.probe = .running(step: "锁屏", finished: []) }, "正在试")
    }

    /// 有人在控制时开始不了，按钮点了也没有反应。可他一断开就会锁屏，这时更要说。
    func testTheUntriedLockIsStillSaidWhileSomeoneIsInControl() {
        let (page, _) = page { ($0.isBlankWhenLocked, $0.controller) = (nil, Sample.controller()) }
        XCTAssertTrue(page.shows("断开就会锁屏。断开以后试一遍，约两分钟，要有人在旁边。"))
        XCTAssertFalse(page.buttons.contains("锁屏试一遍…"))
    }

    // MARK: 能连它的 Mac

    func testDevicesListWhenTheyLastConnected() {
        let (page, _) = page { $0.devices = [Sample.laptop, Sample.air] }
        for text in ["随身的 MacBook Pro", "上次连接 \(Sample.laptop.lastConnectedAt!.spoken)", "客厅的 MacBook Air", "还没有连过"] { XCTAssertTrue(page.shows(text), text) }
    }

    func testDeviceInControlIsMarked() {
        let (page, model) = page { $0.controller = Sample.controller() }
        XCTAssertTrue(page.texts.contains("正在控制"))
        // 两台同名时分不清是哪台，宁可不说。
        model.devices.append(PairedDevice(id: Sample.id(9), name: Sample.laptop.name, pairedAt: Sample.now))
        page.settle()
        XCTAssertFalse(page.texts.contains("正在控制"))
    }

    func testRemovingADeviceAsksFirstAndExplainsWhatItEnds() throws {
        var asked: [Confirmation] = [], answer = false
        state.confirm = {
            asked.append($0)
            return answer
        }
        // 菜单要弹到屏幕上才点得到，这里只看里面的那一项。
        let menu = OffscreenPage(DeviceMenu(device: Sample.laptop, model: log.model(), state: state))
        try menu.press("取消配对…")
        menu.settle { asked.count == 1 }
        XCTAssertEqual(log.actions, [], "没同意就什么都不做")
        let question = try XCTUnwrap(asked.first)
        XCTAssertTrue(question.title.contains("随身的 MacBook Pro"))
        for text in ["断开", "钥匙", "终端", "重新配对"] { XCTAssertTrue(question.message.contains(text), text) }
        answer = true
        try menu.press("取消配对…")
        menu.settle { !log.actions.isEmpty }
        XCTAssertEqual(log.actions, [.removeDevice(Sample.laptop.id)])
    }

    func testHomeOffersPairing() throws {
        for devices in [[], [Sample.laptop]] {
            log.actions = []
            let (page, _) = page { $0.devices = devices }
            try page.press("配对新的 Mac…")
            XCTAssertEqual(log.actions, [.openPairing])
            XCTAssertEqual(state.page, .pairing)
        }
    }

    /// 系统语言可能是英文，界面只有中文。
    func testDatesAreAlwaysInChinese() {
        XCTAssertTrue(Date.now.spoken.hasPrefix("今天 "))
        XCTAssertTrue(Date.now.addingTimeInterval(-86_400).spoken.hasPrefix("昨天 "))
        XCTAssertTrue(Date.now.addingTimeInterval(-400 * 86_400).spoken.contains(/^\d{4}年\d+月\d+日 \d\d:\d\d$/))
    }

    // MARK: 开关

    func testSwitchesAskForTheOpposite() throws {
        let (page, model) = page()
        for index in 0..<3 { try page.toggle(index) }
        XCTAssertEqual(log.actions, [.stopAccepting, .setStartsAtLogin(false), .setLocksWhenDisconnected(false)])
        for text in ["没人能连进来，只能在", "重启以后，要有人", "桌面会一直敞着"] { XCTAssertFalse(page.shows(text), "开着时不多说：\(text)") }
        log.actions = []
        (model.isAccepting, model.startsAtLogin, model.locksWhenDisconnected) = (false, false, false)
        page.settle()
        for text in ["没人能连进来，只能在", "重启以后，要有人", "桌面会一直敞着"] { XCTAssertTrue(page.shows(text), "关着时说后果：\(text)") }
        for index in 0..<3 { try page.toggle(index) }
        XCTAssertEqual(log.actions, [.resumeAccepting, .setStartsAtLogin(true), .setLocksWhenDisconnected(true)])
    }

    /// 点了「停止」又在确认里选了「取消」，开关要回到开着的样子，不能看着像是停了。
    func testARefusedSwitchGoesBack() throws {
        let (page, _) = page()
        try page.toggle(0)
        page.settle { (try? page.isOn(0)) == true }
        XCTAssertTrue(try page.isOn(0))
        XCTAssertEqual(try page.first(NSSwitch.self).state, .on, "画出来的也要是开着的")
    }

    func testLockSwitchSaysWhenThePictureIsLost() {
        let (page, model) = page { $0.isBlankWhenLocked = true }
        XCTAssertTrue(page.shows("这台 Mac 锁屏后从外面看不到画面"))
        model.locksWhenDisconnected = false
        page.settle()
        XCTAssertFalse(page.shows("这台 Mac 锁屏后从外面看不到画面"))
    }

    // MARK: 配对

    func testWaitingTellsWhatToDoOnTheOtherMac() throws {
        let (page, model) = page(.pairing) { $0.pairing = .waiting(until: .now.addingTimeInterval(101.5)) }
        XCTAssertTrue(page.shows("在另一台 Mac 的 PeaceDesk 里，点「书房的 Mac mini」旁边的「配对」"))
        XCTAssertTrue(page.texts.contains("两台 Mac 要在同一个网络里。"))
        XCTAssertTrue(page.shows("还等 1:42") || page.shows("还等 1:41"))
        XCTAssertFalse(page.shows("192.0.2.10"), "平时用不着抄地址")
        try page.press("列表里没有？")
        for text in ["点「用地址配对…」", "192.0.2.10", "同一个网络", "100.64.0.10", "私有网络"] { XCTAssertTrue(page.shows(text), text) }
        try page.press("拷贝 100.64.0.10")
        XCTAssertEqual(log.actions, [.copy("100.64.0.10")])
        XCTAssertTrue(page.buttons.contains("已拷贝"))
        model.addresses = []
        page.settle()
        XCTAssertTrue(page.shows("没有连上网络"))
    }

    func testWaitingCanBeCancelled() throws {
        let (page, _) = page(.pairing) { $0.pairing = .waiting(until: .now.addingTimeInterval(60)) }
        page.type(.escape)
        XCTAssertEqual(log.actions, [.closePairing])
        XCTAssertEqual(state.page, .home)
    }

    func testAddressKindIsToldFromTheAddress() {
        for text in ["100.64.0.10", "100.127.255.1", "fd7a:115c:a1e0::1"] { XCTAssertTrue(HostAddress(text: text).isPrivateNetwork, text) }
        for text in ["192.0.2.10", "10.0.0.8", "100.63.1.1", "100.128.0.1", "fd00::1", "studio.local", "", "100."] { XCTAssertFalse(HostAddress(text: text).isPrivateNetwork, text) }
    }

    /// 停着的时候不广播，那边的列表里找不到它。要当场说清楚，并且能当场恢复。
    func testPairingWhileStoppedOffersToResume() throws {
        let (page, model) = page(.pairing) { ($0.pairing, $0.isAccepting) = (.waiting(until: .now.addingTimeInterval(60)), false) }
        XCTAssertTrue(page.shows("那边的列表里看不到这台 Mac"))
        try page.press("恢复接受连接")
        XCTAssertEqual(log.actions, [.resumeAccepting])
        model.isAccepting = true
        page.settle()
        XCTAssertFalse(page.shows("已停止接受连接"))
    }

    /// 停着的时候也配得成。那台配完自己就会连过来，却连不上，不能还说现在就能连。
    func testPairedWhileStoppedDoesNotPromiseAConnection() throws {
        let (page, model) = page(.pairing) { ($0.pairing, $0.isAccepting) = (.paired(deviceName: "随身的 MacBook Pro"), false) }
        XCTAssertFalse(page.shows("现在就能连"))
        XCTAssertTrue(page.shows("已停止接受连接，那台 Mac 还连不上。"))
        try page.press("恢复接受连接")
        XCTAssertEqual(log.actions, [.resumeAccepting])
        model.isAccepting = true
        page.settle()
        XCTAssertFalse(page.shows("已停止接受连接"))
        XCTAssertTrue(page.shows("在家现在就能连。"))
    }

    func testCountdownStopsAtZero() {
        XCTAssertTrue(page(.pairing) { $0.pairing = .waiting(until: .now.addingTimeInterval(-5)) }.0.shows("还等 0:00"))
    }

    func testComparingShowsTheNumberAndBothAnswers() throws {
        let (page, model) = page(.pairing) { $0.pairing = .comparing(code: "481926", deviceName: "随身的 MacBook Pro") }
        XCTAssertTrue(page.shows("4 8 1 9 2 6"), "逐位念出来")
        XCTAssertTrue(page.shows("「随身的 MacBook Pro」想和这台 Mac 配对"))
        try page.settle { try page.isEnabled("一致") }
        try page.press("一致")
        page.type(.return)
        try page.press("不一致")
        page.type(.escape)
        XCTAssertEqual(log.actions, [.answerPairing(matches: true), .answerPairing(matches: true), .answerPairing(matches: false), .answerPairing(matches: false)])
        // 数字换了就得重新看，从它出现的那一刻起就不能沿用上一个数字的「看过了」。
        model.pairing = .comparing(code: "307518", deviceName: "随身的 MacBook Pro")
        page.settle { page.shows("3 0 7 5 1 8") }
        XCTAssertFalse(try page.isEnabled("一致"))
    }

    /// 数字突然冒出来时人可能正在打字，顺手一个回车不能把陌生的 Mac 放进来。
    func testReturnPressedJustAsTheNumberAppearsIsIgnored() throws {
        let (page, model) = page(.pairing) { $0.pairing = .waiting(until: .now.addingTimeInterval(60)) }
        model.pairing = .comparing(code: "481926", deviceName: "随身的 MacBook Pro")
        page.settle()
        page.type(.return)
        XCTAssertFalse(try page.isEnabled("一致"))
        XCTAssertTrue(try page.isEnabled("不一致"), "拒绝随时都可以")
        XCTAssertEqual(log.actions, [])
    }

    /// 点过「一致」后还要去看另一台的屏幕，数字得留着。
    func testNumberStaysVisibleWhileWaitingForTheOtherSide() throws {
        let (page, model) = page(.pairing) { $0.pairing = .comparing(code: "481926", deviceName: "随身的 MacBook Pro") }
        model.pairing = .waitingForOther(deviceName: "随身的 MacBook Pro")
        page.settle()
        XCTAssertTrue(page.shows("在「随身的 MacBook Pro」上也点「一致」"))
        XCTAssertTrue(page.shows("4 8 1 9 2 6"))
        try page.press("取消")
        XCTAssertEqual(log.actions, [.closePairing])
    }

    func testPairedAndFailedSayWhatHappenedAndWhatIsNext() throws {
        let (paired, _) = page(.pairing) { $0.pairing = .paired(deviceName: "随身的 MacBook Pro") }
        XCTAssertTrue(paired.shows("已和「随身的 MacBook Pro」配对"))
        XCTAssertTrue(paired.shows("在家现在就能连。出门前，先在这台上看一眼。"))
        try paired.press("完成")
        XCTAssertEqual(state.page, .home, "接着看到它已经在名单里")
        let (again, _) = page(.pairing) { $0.pairing = .paired(deviceName: "随身的 MacBook Pro") }
        again.type(.return)
        XCTAssertEqual(state.page, .departure)
        XCTAssertTrue(again.shows("出门前实测"))
        XCTAssertEqual(log.actions, [.closePairing, .closePairing], "不管去哪一页，都不停在配好的那一刻")

        log.actions = []
        let (failed, _) = page(.pairing) { $0.pairing = .failed(reason: "数字不一致，没有配对。") }
        XCTAssertTrue(failed.shows("没有配对成功"))
        XCTAssertTrue(failed.shows("数字不一致，没有配对。"))
        failed.type(.return)
        failed.type(.escape)
        XCTAssertEqual(log.actions, [.openPairing, .closePairing])
    }

    /// 两分钟里没人来，多半是人还没走到那一台前面。什么都没坏，不能说成配对失败。
    func testNobodyComingIsNotAFailure() throws {
        let (page, _) = page(.pairing) { $0.pairing = .nobodyCame }
        XCTAssertTrue(page.shows("还没等到那台 Mac"))
        XCTAssertTrue(page.shows("在那边点这台旁边的「配对」。"))
        XCTAssertFalse(page.shows("没有配对成功"))
        try page.press("再等两分钟")
        page.type(.return)
        XCTAssertEqual(log.actions, [.openPairing, .openPairing])
        XCTAssertEqual(state.page, .pairing)
        try page.press("关闭")
        XCTAssertEqual(log.actions.last, .closePairing)
        XCTAssertEqual(state.page, .home)
    }

    // MARK: 连接记录

    func testHomeLeadsToTheConnectionHistory() throws {
        let (page, model) = page()
        try page.press("连接记录…")
        XCTAssertEqual(state.page, .connectionHistory)
        page.settle { !log.actions.isEmpty }
        XCTAssertEqual(log.actions, [.refreshConnectionHistory])
        XCTAssertFalse(page.shows("还没有人连过"), "还没读出来，不能先下结论")
        model.connectionHistory = ConnectionHistory([])
        page.settle()
        XCTAssertTrue(page.shows("还没有人连过"))
        XCTAssertFalse(page.buttons.contains("清空记录…"), "没有可清空的")
        // 有人连上来，再读一遍。
        model.controller = Sample.controller()
        page.settle { log.actions.count > 1 }
        XCTAssertEqual(log.actions, [.refreshConnectionHistory, .refreshConnectionHistory])
        try page.press("返回")
        XCTAssertEqual(state.page, .home)
    }

    /// 一台都没配对过，也可能有人来试过。
    func testTheConnectionHistoryIsThereBeforeAnyPairing() throws {
        let (page, _) = page { $0.devices = [] }
        try page.press("连接记录…")
        XCTAssertEqual(state.page, .connectionHistory)
    }

    func testTheHistorySaysWhoCameAndWhySomeWereTurnedAway() {
        let (page, model) = page(.connectionHistory) { ($0.connectionHistory, $0.controller) = (Sample.history(), Sample.controller()) }
        for text in ["今天", "昨天", "14:05", "随身的 MacBook Pro", "100.64.0.24", "正在控制", "3 小时 19 分钟", "不认识的 Mac", "没让它连", "没配对过，或者取消过配对", "多半是「客厅的 MacBook Air」", "取消过配对 · 试了 2 次"] {
            XCTAssertTrue(page.shows(text), "没有「\(text)」：\(page.texts)")
        }
        XCTAssertNil(page.texts.joined().range(of: Sample.unwantedWords, options: .regularExpression), "\(page.texts)")
        // 应用重新打开过，写下来的那一次早就不在了。
        model.controller = nil
        page.settle()
        XCTAssertFalse(page.shows("正在控制"))
        model.connectionHistory = ConnectionHistory(["2026-12-27T10:00:00Z 清空记录"])
        page.settle()
        XCTAssertTrue(page.shows("清空以后，还没有人连过"))
    }

    func testEveryReasonForNotLettingAMacInIsSaid() {
        func line(_ action: String) -> String { "2026-12-27T10:00:00Z \(action) 设备「甲」 来源「100.64.0.2」" }
        for (lines, texts) in [([line("版本对不上")], ["两边的版本对不上", "没让它连"]), ([line("在这边断开过，没让它自己连回来")], ["在这台 Mac 上断开过", "没让它连"]),
                               ([line("另一台正在控制，没让它自己连回来")], ["另一台正在控制", "没让它连"]), ([line("会话没能开始")], ["没连成"]),
                               (["2026-12-27T10:00:00Z 未通过认证的连接 来源「203.0.113.9」 次数 1"], ["不认识的 Mac", "没走私有网络，或者没配对过"])] {
            let (page, _) = page(.connectionHistory) { $0.connectionHistory = ConnectionHistory(lines) }
            for text in texts { XCTAssertTrue(page.shows(text), "没有「\(text)」：\(page.texts)") }
            XCTAssertNil(page.texts.joined().range(of: Sample.unwantedWords, options: .regularExpression), "\(page.texts)")
        }
    }

    /// 最长就是这么长：连上过的和没让连的，各有这么多条。
    func testAFullHistoryIsShown() {
        let lines = (0..<ConnectionHistory.limit).flatMap { number in
            let time = "2026-12-\(String(format: "%02d", number / 10 + 1))T1\(number % 10):00:00Z"
            return ["\(time) 开始控制 设备「来过的第 \(number) 台」 来源「100.64.0.2」", "\(time) 版本对不上 设备「没连上的第 \(number) 台」 来源「100.64.0.3」"]
        }
        let (page, _) = page(.connectionHistory) { $0.connectionHistory = ConnectionHistory(lines) }
        for name in ["来过的第 199 台", "没连上的第 199 台"] { XCTAssertTrue(page.shows(name), "\(page.texts.prefix(20))") }
    }

    func testClearingTheHistoryAsksFirst() throws {
        var asked: [Confirmation] = [], answer = false
        state.confirm = {
            asked.append($0)
            return answer
        }
        let (page, _) = page(.connectionHistory) { $0.connectionHistory = Sample.history() }
        page.settle { !log.actions.isEmpty }
        log.actions = []
        try page.press("清空记录…")
        page.settle { asked.count == 1 }
        XCTAssertEqual(asked, [.clearingConnectionHistory])
        XCTAssertTrue(asked[0].isDeletion)
        XCTAssertEqual(log.actions, [], "没同意就什么都不做")
        answer = true
        try page.press("清空记录…")
        page.settle { !log.actions.isEmpty }
        XCTAssertEqual(log.actions, [.clearConnectionHistory])
    }

    // MARK: 帮助

    func testHelpLeadsToOurPagesAndTheReport() throws {
        let menu = OffscreenPage(HelpMenu(model: log.model(), state: state))
        try menu.press("使用说明")
        try menu.press("常见问题")
        XCTAssertEqual(log.actions, [.openWebPage(.guide), .openWebPage(.commonQuestions)])
        try menu.press("反馈问题…")
        XCTAssertTrue(state.isReportingProblem)
        XCTAssertEqual(log.actions.count, 2, "先给人看，还什么都没拷")
        XCTAssertTrue(page().0.texts.contains("帮助"))
    }

    /// 以前「帮助」是个灰色方块，字也大一号，和旁边的链接不像一类东西。
    func testHelpLooksLikeTheLinkBesideIt() throws {
        let (page, _) = page(), link = try page.frame(of: "出门前看一眼…"), help = try page.frame(of: "帮助")
        XCTAssertEqual(help.height, link.height, accuracy: 1)
        XCTAssertEqual(help.midY, link.midY, accuracy: 1)
    }

    func testTheProblemReportIsCopiedOnlyAfterItWasRead() throws {
        state.problemReportText = { "要拷的正文" }
        state.isReportingProblem = true
        let sheet = OffscreenPage(ProblemReportSheet(model: log.model(), state: state))
        XCTAssertTrue(sheet.shows("要拷的正文"))
        XCTAssertTrue(sheet.shows("由你自己粘贴、自己发出"))
        try sheet.press("取消")
        XCTAssertFalse(state.isReportingProblem)
        XCTAssertEqual(log.actions, [])
        try sheet.press("拷贝并打开")
        XCTAssertEqual(log.actions, [.copy("要拷的正文"), .openWebPage(.newIssue)])
    }

    // MARK: 出门前看一眼

    func testHomeLeadsToTheListForLeaving() throws {
        let (page, _) = page()
        XCTAssertTrue(page.shows("版本 0.9.0"))
        try page.press("出门前看一眼…")
        XCTAssertEqual(state.page, .departure)
        XCTAssertTrue(page.shows("出门前实测"))
        try page.press("返回")
        XCTAssertEqual(state.page, .home)
    }

    func testListForLeavingHoldsWhatThisMacCannotCheck() {
        let (page, _) = page(.departure) { $0.checks = Sample.checks(Sample.openLaptop, launchAgent: .notLoaded) }
        for text in ["让盖子开着", "停电、重启以后要登录一次", "Tailscale 一类的应用别过期"] { XCTAssertTrue(page.shows(text), text) }
        XCTAssertFalse(page.shows("登录时不会自动打开"), "急的在第一页")
        XCTAssertFalse(page.shows("储存空间"))
        XCTAssertFalse(page.shows("值得先做的"), "没有就整段不出现")
    }

    /// 能马上动手的放最上面，应用自己查不出来的放最后。
    func testTheListForLeavingStartsWithWhatIsWorthDoing() throws {
        let (page, _) = page(.departure) { $0.checks = Sample.checks { $0.isScreenSharingListening = false } }
        let texts = page.texts, order = ["值得先做的", "「屏幕共享」没有开", "出门前实测", "锁屏试一遍", "这台 Mac 自己查不出来的", "停电、重启以后要登录一次", "导出检查结果…"].map { text in texts.firstIndex { $0.contains(text) } }
        XCTAssertFalse(order.contains(nil), "\(texts)")
        XCTAssertEqual(order.compactMap(\.self), order.compactMap(\.self).sorted(), "\(texts)")
        try page.press("去打开")
        XCTAssertEqual(log.actions, [.openSettings(.sharing)])
    }

    /// 值得先做的多时，会把实测顶到窗口外面。一开始就要看得见做到哪一步、怎么停。
    func testTheProgressIsInSightHoweverLongTheListIs() throws {
        let many = Sample.checks { ($0.isScreenSharingListening, $0.idleSleepMinutesOnAC, $0.remoteLogin, $0.isAutoLoginOn, $0.isFileVaultOn) = (false, 10, .acceptsPassword, true, false) }
        for start in [HostPage.departure, .home] {
            let (page, model) = page(start) { $0.checks = many }
            if start == .departure { XCTAssertFalse(page.window.contentLayoutRect.contains(try page.frame(of: "锁屏试一遍")), "本来就看得见的话，下面什么也没测到") }
            state.page = .departure
            model.probe = .running(step: "锁屏", finished: [])
            page.settle()
            for text in ["出门前实测", "正在试：锁屏", "停止"] {
                let frame = try page.frame(of: text)
                XCTAssertTrue(page.window.contentLayoutRect.contains(frame), "从 \(start) 开始，「\(text)」在 \(frame)")
            }
        }
    }

    func testNotBeingOnThePrivateNetworkLeadsToTheGuide() throws {
        let (page, _) = page(.departure) { $0.checks = Sample.checks(privateNetworkAddresses: []) }
        XCTAssertTrue(page.shows("在外面还连不进来"))
        XCTAssertTrue(page.shows("两台 Mac 都要开着 Tailscale 一类的应用。"))
        try page.press("怎么设置…")
        XCTAssertEqual(log.actions, [.openWebPage(.awayFromHome)])
    }

    func testRehearsalAsksBeforeItLocksTheScreen() throws {
        var asked: [Confirmation] = [], answer = false
        state.confirm = {
            asked.append($0)
            return answer
        }
        let (page, _) = page(.departure)
        XCTAssertTrue(page.shows("会锁屏约两分钟，看锁屏后还能不能控制"))
        try page.press("开始…")
        page.settle { asked.count == 1 }
        XCTAssertEqual(asked, [.rehearsing])
        XCTAssertEqual(log.actions, [])
        answer = true
        try page.press("开始…")
        page.settle { !log.actions.isEmpty }
        XCTAssertEqual(log.actions, [.runProbe])
    }

    /// 实测会锁屏、会模拟按键，有人正在远程操作时不能开始。
    func testRehearsalCannotStartWhileSomeoneIsInControl() throws {
        let (page, _) = page(.departure) { $0.controller = Sample.controller() }
        XCTAssertFalse(try page.isEnabled("开始…"))
        XCTAssertTrue(page.shows("「随身的 MacBook Pro」正在控制这台 Mac，断开以后才能开始"))
    }

    func testRunningRehearsalCanBeStopped() throws {
        let (page, model) = page(.departure) { $0.probe = .running(step: "锁屏以后还能不能用", finished: []) }
        XCTAssertTrue(page.shows("正在试：锁屏以后还能不能用"))
        XCTAssertTrue(page.shows("点「允许」"), "光说别碰鼠标，系统弹窗来问时就没人去点了")
        try page.press("停止")
        XCTAssertEqual(log.actions, [.cancelProbe])
        XCTAssertTrue(page.shows("正在停止"), "手上这一步收拾好才会停，有时要几秒。没有反应，人会以为没点上")
        XCTAssertFalse(try page.isEnabled("停止"))
        model.probe = .finished([])
        page.settle()
        model.probe = .running(step: "录屏", finished: [])
        page.settle()
        XCTAssertTrue(try page.isEnabled("停止"), "下一次还要能停")
    }

    private let results = [HostCheck(title: "录屏", status: .good, detail: "有画面。"), HostCheck(title: "键盘", status: .needsAttention, detail: "没有反应。", fix: "看看别的软件。"),
                           HostCheck(title: "熄屏后点亮", status: .unknown, detail: "没有试成。")]

    func testFinishedRehearsalPutsProblemsFirst() throws {
        let (page, _) = page(.departure) { $0.probe = .finished(self.results) }
        XCTAssertTrue(page.shows("有 1 件事要处理"))
        XCTAssertTrue(page.shows("没有反应。看看别的软件。"))
        XCTAssertTrue(page.shows("没有试成。"), "没试出来的不能收起来")
        XCTAssertTrue(page.shows("其余 1 项"))
        XCTAssertFalse(page.shows("有画面。"), "没问题的收起来")
        XCTAssertTrue(self.page(.departure) { $0.probe = .finished([self.results[0]]) }.0.shows("测过了，没有发现问题"))
    }

    /// 以前半路停下，或者锁屏后能不能打字根本没试出来，标题照样是「没有发现问题」。人就放心出门了。
    func testAnUnfinishedRehearsalIsNotCalledFine() {
        let unclear = page(.departure) { $0.probe = .finished([self.results[0], HostCheck(title: "锁屏后输入", status: .unknown, detail: "锁屏的壁纸一直在动。")]) }.0
        XCTAssertFalse(unclear.shows("没有发现问题"))
        XCTAssertTrue(unclear.shows("有 1 件没有试出来"))
        XCTAssertTrue(unclear.shows("锁屏的壁纸一直在动。"), "不展开就看得到")

        let stopped = HostCheck(title: HostProbe.unfinishedTitle, status: .unknown, detail: "停在「切换输入法」，这一步和后面的都没有结果。")
        for results in [[self.results[0], stopped], [stopped]] {
            let page = page(.departure) { $0.probe = .finished(results) }.0
            XCTAssertFalse(page.shows("没有发现问题"))
            XCTAssertEqual(page.texts.filter { $0 == "没有做完" }.count, 1, "说一遍就够")
            XCTAssertTrue(page.shows("停在「切换输入法」"))
        }
    }

    /// 实测会锁屏，做完以后随手点一下「再测一次」不能马上又锁上。
    func testRepeatingTheRehearsalStartsFromTheExplanation() throws {
        let (page, model) = page(.departure) { $0.probe = .finished(self.results) }
        try page.press("再测一次")
        XCTAssertEqual(log.actions, [])
        XCTAssertTrue(page.shows("会锁屏约两分钟"))
        model.probe = .running(step: "录屏", finished: [])
        page.settle()
        model.probe = .finished(results)
        page.settle()
        XCTAssertTrue(page.shows("有 1 件事要处理"), "做完要看到新的结果")
    }

    /// 「导出检查结果…」只打开预览，看过全文再点一次才真的导出。
    func testExportingShowsTheFullTextFirst() throws {
        // 预览是贴在窗口上的一张纸，真的打开会显示到屏幕上，所以两页都单独放，不放进窗口里。
        let model = log.model()
        try OffscreenPage(DeparturePage(model: model, state: state)).press("导出检查结果…")
        XCTAssertTrue(state.isPreviewingReport)
        XCTAssertEqual(log.actions, [])
        state.reportText = { "将要导出的正文" }
        let preview = OffscreenPage(ReportPreview(model: model, state: state))
        XCTAssertTrue(preview.shows("将要导出的正文"))
        XCTAssertTrue(preview.shows("已经隐去"))
        preview.type(.escape)
        XCTAssertFalse(state.isPreviewingReport)
        XCTAssertEqual(log.actions, [])
        preview.type(.return)
        XCTAssertEqual(log.actions, [.exportReport])
    }

    /// 系统的机型图四周空得不一样宽，不裁掉的话，名字离图忽远忽近。
    func testMachinePictureLosesItsBlankMargins() throws {
        func picture(_ drawn: NSRect) -> NSImage {
            NSImage(size: NSSize(width: 128, height: 128), flipped: true) { _ in
                NSColor.black.setFill()
                drawn.fill()
                return true
            }
        }
        let trimmed = try XCTUnwrap(MachinePicture.trimmed(picture(NSRect(x: 32, y: 8, width: 64, height: 40))))
        XCTAssertEqual(CGFloat(trimmed.width) / CGFloat(trimmed.height), 64 / 40, accuracy: 0.05)
        let corner = NSBitmapImageRep(cgImage: trimmed).colorAt(x: 4, y: 4)
        XCTAssertEqual(try XCTUnwrap(corner).alphaComponent, 1, accuracy: 0.01, "裁的是空白，不是画")
        XCTAssertNil(MachinePicture.trimmed(picture(.zero)))
    }
}

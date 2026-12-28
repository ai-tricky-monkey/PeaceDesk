import AppKit
import PeaceDeskCore
import SwiftUI
import XCTest
@testable import PeaceDeskHostKit

@MainActor final class HostUISetupTests: XCTestCase {
    private let log = ActionLog()
    private let state = HostWindowState()

    private func window(_ model: HostModel) -> OffscreenPage { OffscreenPage(HostWindowView(model: model, state: state), size: HostWindowView.initialSize) }

    // MARK: 先放进「应用程序」

    func testNothingButMovingIsOfferedOutsideApplications() throws {
        let page = window(log.freshModel { $0.installation = .notInApplications })
        XCTAssertTrue(page.shows("先把 PeaceDeskHost 放进「应用程序」"))
        XCTAssertEqual(page.buttons.filter { !["关闭按钮", "缩放按钮", "最小化按钮"].contains($0) }, ["移到「应用程序」并重新打开"])
        try page.press("移到「应用程序」并重新打开")
        XCTAssertEqual(log.actions, [.moveToApplications])
    }

    /// 从远处更新也走这里：点之前要知道会断一下，但会自己回来。
    func testReplacingAnOlderVersionSaysWhatWillHappen() {
        let model = log.freshModel { ($0.installation, $0.move.installedVersion) = (.notInApplications, "0.8") }, page = window(model)
        XCTAssertTrue(page.shows("「应用程序」里现在是 0.8 版，会换成 0.9.1 版"))
        XCTAssertFalse(page.shows("会断开"))
        model.move.interruptsControl = true
        page.settle()
        XCTAssertTrue(page.shows("会断开十几秒，然后自己连回来"))
        model.move.installedVersion = "0.9.1"
        page.settle()
        XCTAssertTrue(page.shows("已经有一份 0.9.1 版"))
    }

    func testMovingCannotBeStartedTwice() {
        let page = window(log.freshModel { ($0.installation, $0.move.progress) = (.notInApplications, .moving) })
        XCTAssertTrue(page.shows("正在移过去"))
        XCTAssertFalse(page.buttons.contains { $0.contains("移到") || $0.contains("再试") })
    }

    func testFailingToMoveFallsBackToDoingItByHand() throws {
        let page = window(log.freshModel { ($0.installation, $0.move.progress) = (.notInApplications, .failed(reason: "硬盘满了。")) })
        XCTAssertTrue(page.shows("硬盘满了。"))
        for text in ["打开「应用程序」文件夹", "把 PeaceDeskHost 拖进去", "从「应用程序」里打开它"] { XCTAssertTrue(page.shows(text), text) }
        try page.press("打开「应用程序」文件夹")
        try page.press("再试一次")
        XCTAssertEqual(log.actions, [.showApplicationsFolder, .moveToApplications])
        XCTAssertFalse(page.shows("退出 PeaceDeskHost"), "没有旧的在跑")
    }

    /// 没移成时旧的又被叫了回来。它还在跑，访达换不掉；可人要是正从远处操作，一退就把自己关在外面了。
    func testReplacingByHandStartsWithQuittingTheOldOne() {
        let page = window(log.freshModel { ($0.installation, $0.move.installedVersion, $0.move.progress) = (.notInApplications, "0.8", .failed(reason: "系统不让。")) })
        XCTAssertTrue(page.shows("选「退出 PeaceDeskHost」"))
        XCTAssertTrue(page.shows("你要是正在远处操作，别这么做"))
        XCTAssertTrue(page.shows("4."))
    }

    // MARK: 一次一步

    /// 别的都做完了，只差配对。
    private func modelReadyToPair(_ change: (HostModel) -> Void = { _ in }) -> HostModel {
        log.freshModel {
            ($0.problems, $0.pictureTrial, $0.isLocalNetworkAllowed, $0.folderAccess) = ([], .succeeded, true, .asked)
            change($0)
        }
    }

    func testStepsComeOneAtATimeAndEndWithPairing() throws {
        let model = log.freshModel { $0.installation = .notStartedAtLogin }, page = window(model)
        let steps: [(title: String, button: String, action: HostAction, finish: () -> Void)] = [
            ("录屏与系统录音", "去打开", .requestPermission(.screenRecording), { (model.problems, model.pictureTrial) = ([.accessibilityDenied], .succeeded) }),
            ("让你能从外面用键盘和鼠标", "去打开", .requestPermission(.accessibility), { model.problems = [] }),
            ("系统问「本地网络」时", "现在就试", .askForLocalNetwork, { model.isLocalNetworkAllowed = true }),
            ("允许打开桌面、文稿和下载", "一次问完", .askForFolders, { model.folderAccess = .asked }),
            ("登录时自动打开", "打开", .setStartsAtLogin(true), { model.installation = .ready }),
        ]
        for (index, step) in steps.enumerated() {
            XCTAssertTrue(page.shows(step.title), step.title)
            XCTAssertTrue(page.shows("还差 \(6 - index) 步"), "第 \(index + 1) 步")
            for other in steps where other.title != step.title { XCTAssertFalse(page.shows(other.title), "一次只说一件：\(other.title)") }
            try page.press(step.button)
            XCTAssertEqual(log.actions.last, step.action)
            step.finish()
            page.settle()
        }
        XCTAssertTrue(page.shows("到另一台 Mac 上打开 PeaceDesk"))
        XCTAssertTrue(page.shows("最后一步"))
        XCTAssertEqual(log.actions.last, .setStartsAtLogin(true), "两分钟是留给人走到那一台前面的，没点就不能开始数")
        XCTAssertEqual(state.page, .home)
        try page.press("那边打开了，开始配对")
        XCTAssertEqual(log.actions.last, .openPairing)
        XCTAssertEqual(state.page, .pairing)
    }

    /// 那一台上可能还什么都没装。网址要能照着敲、能拷、能直接送过去。
    func testLastStepTellsWhereToGetTheOtherApp() throws {
        let page = window(modelReadyToPair())
        XCTAssertTrue(page.shows("就是你拿来控制这台的那一台"))
        XCTAssertTrue(page.texts.contains(WebPage.guide.addressToType), "\(page.texts)")
        try page.press("拷贝")
        try page.press("隔空投送…")
        XCTAssertEqual(log.actions, [.copy(WebPage.guide.url.absoluteString), .sendAddressByAirDrop(.guide)])
    }

    /// 一步做完自己换到下一步时，人的眼睛还停在标题上。
    func testHeadingStaysInPlaceFromStepToStep() throws {
        for version in Sample.systems {
            let model = log.freshModel { ($0.installation, $0.systemVersion) = (.notStartedAtLogin, version) }
            let page = OffscreenPage(HostWindowView(model: model, state: HostWindowState()), size: HostWindowView.initialSize), top = try page.frame(of: "打开「录屏与系统录音」").maxY
            func check(_ title: String, _ button: String? = nil, line: UInt = #line) throws {
                page.settle()
                XCTAssertEqual(try page.frame(of: title).maxY, top, accuracy: 0.5, title, line: line)
                // 没有滚动条提示下面还有东西，按钮掉到窗口外面，人就不知道该点哪里。
                if let button { XCTAssertGreaterThanOrEqual(try page.frame(of: button).minY, 0, title, line: line) }
            }
            func askForHelp() throws {
                try page.press("去打开")
                try page.press("没看到？")
            }
            try askForHelp()
            try check("打开「录屏与系统录音」", "去打开")
            (model.problems, model.pictureTrial) = ([.accessibilityDenied], .trying)
            try check("系统再问一次时，点「允许」")
            model.pictureTrial = .failed
            try check("还没有取到画面", "再试一次")
            model.pictureTrial = .succeeded
            try check("让你能从外面用键盘和鼠标", "先不开，只看画面")
            try askForHelp()
            try check("让你能从外面用键盘和鼠标", "去打开")
            model.controlsOnlyChosenApps = version.asksWhichAppsToControl
            try check(version.asksWhichAppsToControl ? "现在只能控制你选的那几个 App" : "让你能从外面用键盘和鼠标", "去打开")
            model.problems = []
            try check("系统问「本地网络」时，点「允许」", "现在就试")
            model.isLocalNetworkAllowed = false
            try check("打开「本地网络」", "去打开")
            model.isLocalNetworkAllowed = true
            try check("允许打开桌面、文稿和下载", "一次问完")
            model.folderAccess = .asking
            try check("系统会各问一次，都点「允许」")
            model.folderAccess = .asked
            try check("登录时自动打开", "打开")
            model.installation = .ready
            try check("到另一台 Mac 上打开 PeaceDesk", "那边打开了，开始配对")
        }
    }

    /// 窗口拉矮了，这一步放不下，要往下滚才看得全。滚过以后，下一步也要从头看起。
    func testNextStepIsReadFromTheTop() throws {
        let model = log.freshModel { ($0.problems, $0.pictureTrial, $0.systemVersion) = ([.accessibilityDenied], .succeeded, Sample.macOS(27, 3)) }
        let page = OffscreenPage(HostWindowView(model: model, state: state), size: CGSize(width: HostWindowView.initialSize.width, height: HostWindowView.minimumHeight))
        let heading = "让你能从外面用键盘和鼠标", top = try page.frame(of: heading).maxY, content = try XCTUnwrap(page.first(NSScrollView.self).documentView)
        content.scrollToVisible(CGRect(x: 0, y: content.bounds.maxY - 1, width: 1, height: 1))
        page.settle()
        XCTAssertGreaterThan(try page.frame(of: heading).maxY, top + 20, "先真的滚下去了")
        try page.press("先不开，只看画面")
        XCTAssertEqual(try page.frame(of: "系统问「本地网络」时，点「允许」").maxY, top, accuracy: 0.5)
    }

    /// 系统说给了授权还不算。第一次真的取画面时它还要再问一次，那时人已经坐到另一台前面了。
    func testRecordingIsDoneOnlyAfterAPictureWasTaken() throws {
        let model = log.freshModel { $0.problems = [.accessibilityDenied] }, page = window(model)
        XCTAssertFalse(SetupStep.screenRecording.isDone(in: model))
        model.pictureTrial = .trying
        page.settle()
        XCTAssertTrue(page.shows("系统再问一次时，点「允许」"))
        model.pictureTrial = .failed
        page.settle()
        XCTAssertTrue(page.shows("还没有取到画面"))
        try page.press("再试一次")
        XCTAssertEqual(log.actions, [.takePicture])
        model.pictureTrial = .succeeded
        XCTAssertTrue(SetupStep.screenRecording.isDone(in: model))
        model.problems = [.screenRecordingDenied]
        XCTAssertFalse(SetupStep.screenRecording.isDone(in: model), "又被收回了")
    }

    /// 还没点过，说不上看没看到。
    func testHowToIsOfferedOnlyAfterTrying() throws {
        let page = window(log.freshModel())
        XCTAssertFalse(page.buttons.contains("没看到？"))
        try page.press("去打开")
        XCTAssertFalse(page.shows("退出并重新打开"), "先收着")
        try page.press("没看到？")
        XCTAssertTrue(page.shows("退出并重新打开"))
    }

    /// 以后还会不会问，说不准，也用不着现在吓人。
    func testNothingIsForetold() {
        let states: [(HostModel) -> Void] = [{ _ in }, { $0.problems = [] }, { ($0.problems, $0.pictureTrial, $0.isLocalNetworkAllowed) = ([], .failed, false) }, { $0.controlsOnlyChosenApps = true }]
        for version in Sample.systems {
            for step in SetupStep.allCases {
                for state in states {
                    let model = log.freshModel(state)
                    model.systemVersion = version
                    let card = step.card(in: model, isTried: true)
                    for text in [card.title, card.detail, card.hint ?? "", card.button?.title ?? "", card.skipTitle, card.skipNote ?? ""] + card.steps {
                        XCTAssertNil(Sample.ourOwnWords(text).range(of: "以后还|还会|每隔|" + Sample.unwantedWords, options: .regularExpression), text)
                    }
                }
            }
        }
    }

    func testLocalNetworkCountsOnlyWhenItWasSeenWorking() throws {
        let model = log.freshModel { ($0.problems, $0.pictureTrial) = ([], .succeeded) }, page = window(model)
        XCTAssertFalse(SetupStep.localNetwork.isDone(in: model), "没有结论，不等于没有问题")
        XCTAssertFalse(page.buttons.contains("跳过"), "还没试过")
        try page.press("现在就试")
        XCTAssertTrue(page.buttons.contains("跳过"), "有的网络里就是问不出来，不能把人卡在这里")
        model.isLocalNetworkAllowed = false
        page.settle()
        try page.press("去打开")
        XCTAssertEqual(log.actions, [.askForLocalNetwork, .requestPermission(.localNetwork)])
    }

    /// 没连上网络时问不出来，也不能停死在这一步。
    func testSetupGoesOnWithoutANetwork() throws {
        let page = window(log.freshModel { ($0.problems, $0.pictureTrial, $0.addresses) = ([], .succeeded, []) })
        XCTAssertTrue(page.shows("先连上网络"))
        try page.press("跳过")
        XCTAssertTrue(page.shows("允许打开桌面、文稿和下载"))
    }

    func testFoldersCanBeSkipped() throws {
        let model = log.freshModel { ($0.problems, $0.pictureTrial, $0.isLocalNetworkAllowed, $0.installation) = ([], .succeeded, true, .notStartedAtLogin) }, page = window(model)
        try page.press("跳过")
        XCTAssertTrue(page.shows("登录时自动打开"))
        XCTAssertEqual(log.actions, [])
    }

    /// 取消过、没等到人，都回到最后一步等人再点，不能一关掉又自己打开。
    func testPairingStartsOnlyWhenAsked() throws {
        let model = modelReadyToPair(), page = window(model)
        for (pairing, button) in [(HostPairing.waiting(until: .now.addingTimeInterval(60)), "取消"), (.nobodyCame, "关闭")] {
            log.actions = []
            try page.press("那边打开了，开始配对")
            model.pairing = pairing
            page.settle()
            try page.press(button)
            model.pairing = .closed
            page.settle()
            XCTAssertTrue(page.shows("到另一台 Mac 上打开 PeaceDesk"))
            XCTAssertTrue(page.shows("最后一步"))
            XCTAssertEqual(log.actions, [.openPairing, .closePairing])
        }
        try page.press("那边打开了，开始配对")
        model.pairing = .paired(deviceName: "随身的 MacBook Pro")
        model.isFirstSetup = false
        page.settle()
        try page.press("完成")
        XCTAssertTrue(page.shows("能连它的 Mac"), "配对成功才算完，接着就是平时的那一页")
    }

    /// 配对过的机器缺了授权，直接说问题，不再从头引导。
    func testGuideIsOnlyForTheFirstTime() {
        let page = window(log.model { $0.problems = [.screenRecordingDenied] })
        XCTAssertTrue(page.shows("要处理的问题"))
        XCTAssertFalse(page.shows("还差"))
    }

    /// 控制键鼠的授权在 27.0 和 27.3 各改过一次名，说错了人在系统设置里就找不到。
    func testAccessibilityIsCalledWhatThisSystemCallsIt() {
        func name(_ major: Int, _ minor: Int) -> String { HostPermission.accessibility.settingName(on: Sample.macOS(major, minor)) }
        XCTAssertEqual(name(26, 7), "辅助功能")
        XCTAssertEqual(name(27, 0), "设备控制和数据访问")
        XCTAssertEqual(name(27, 2), "设备控制和数据访问")
        XCTAssertEqual(name(27, 3), "系统与 App 保护覆盖")
        XCTAssertEqual(name(28, 0), "系统与 App 保护覆盖")
        for version in Sample.systems {
            let name = HostPermission.accessibility.settingName(on: version), model = log.freshModel { ($0.problems, $0.pictureTrial, $0.systemVersion) = ([.accessibilityDenied], .succeeded, version) }
            XCTAssertTrue(window(model).shows("系统把这项授权叫「\(name)」，权限很大"), "照着这个名字去系统设置里找")
            model.isFirstSetup = false
            XCTAssertTrue(window(model).shows("还没给「\(name)」授权"))
        }
    }

    /// 27.3 起加应用时，系统要问能控制哪些 App。选错了只能控制几个，系统照样说已经允许。老系统没有这一步，不多说。
    func testNewSystemsSayWhichButtonToPress() throws {
        let model = log.freshModel { ($0.problems, $0.pictureTrial) = ([.accessibilityDenied], .succeeded) }
        for version in Sample.systems.dropLast() {
            model.systemVersion = version
            let card = SetupStep.accessibility.card(in: model)
            XCTAssertEqual(card.steps, [])
            XCTAssertTrue(try XCTUnwrap(card.hint).contains("里打开 PeaceDeskHost"))
            XCTAssertFalse(HostProblem.accessibilityDenied.check(in: model).detail.contains("覆盖系统保护"))
        }
        model.systemVersion = Sample.macOS(27, 3)
        let page = window(model)
        for text in ["1.", "点列表下面的「＋」", "左下角的「覆盖系统保护」", "别点右边的「选取 App」", "逐项点「好」", "允许系统与 App 保护覆盖", "输管理员密码，点「修改设置」"] { XCTAssertTrue(page.shows(text), text) }
        XCTAssertFalse(page.shows("应用程序"), "多半用不着的收起来")
        try page.press("去打开")
        XCTAssertEqual(log.actions, [.requestPermission(.accessibility)])
        try page.press("没看到？")
        for text in ["到「应用程序」文件夹里找", "写的也可能是「绕过系统保护」"] { XCTAssertTrue(page.shows(text), text) }
        model.isFirstSetup = false
        XCTAssertTrue(window(model).shows("点左下角的「覆盖系统保护」，别点「选取 App」"), "首页说的和第一次设置一样")
    }

    /// 这项授权权限很大，有人不放心。先不给也要能用起来，只是得知道少了什么，事后也还看得到。
    func testControlCanBeLeftForLater() throws {
        for version in Sample.systems {
            let model = modelReadyToPair { ($0.problems, $0.systemVersion) = ([.accessibilityDenied], version) }, page = OffscreenPage(HostWindowView(model: model, state: HostWindowState()), size: HostWindowView.initialSize)
            log.actions = []
            XCTAssertTrue(page.shows("还差 2 步"))
            XCTAssertTrue(page.shows("没开之前动不了键盘和鼠标。断开后会锁屏，锁了从外面也解不开。"))
            try page.press("先不开，只看画面")
            try page.press("那边打开了，开始配对")
            XCTAssertEqual(log.actions, [.openPairing])
            (model.pairing, model.isFirstSetup) = (.paired(deviceName: "随身的 MacBook Pro"), false)
            page.settle()
            try page.press("完成")
            XCTAssertTrue(page.shows("能看到画面，但动不了键盘和鼠标"))
            XCTAssertTrue(page.shows("还没给「\(HostPermission.accessibility.settingName(on: version))」授权"))
            XCTAssertTrue(page.buttons.contains("去打开"))
        }
    }

    /// 选成了「选取 App」：不能说没给授权，他明明刚给过；要说怎么改过来。
    func testControllingOnlyChosenAppsIsToldApart() throws {
        let model = log.freshModel { ($0.problems, $0.pictureTrial, $0.systemVersion) = ([.accessibilityDenied], .succeeded, Sample.macOS(27, 3)) }, page = window(model)
        model.controlsOnlyChosenApps = true
        page.settle()
        for text in ["现在只能控制你选的那几个 App", "点下面的「−」", "这回点左下角的「覆盖系统保护」", "输管理员密码，点「修改设置」"] { XCTAssertTrue(page.shows(text), text) }
        try page.press("去打开")
        XCTAssertEqual(log.actions, [.requestPermission(.accessibility)])
        XCTAssertFalse(page.shows("没看到？"), "刚在那个列表里加过")
        XCTAssertFalse(SetupStep.accessibility.isDone(in: model), "没改好，不能当成做完了")
        XCTAssertFalse(page.shows("没开之前"), "明明开了一半")
        XCTAssertTrue(page.shows("没改之前只能控制那几个 App"))
        XCTAssertTrue(page.buttons.contains("先不改"), "怎么都改不过来的人，不能卡死在这里")

        model.isFirstSetup = false
        page.settle()
        for text in ["能看到画面，但只能控制你选的那几个 App", "移除 PeaceDeskHost（−），再加一次，这回点左下角的「覆盖系统保护」", "已经点的是它，就重新打开"] { XCTAssertTrue(page.shows(text), text) }
        XCTAssertFalse(page.shows("还没给"))
        try page.press("重新打开")
        XCTAssertEqual(log.actions.last, .reopen)
    }

    // MARK: 窗口

    func testNumberToCompareIsBroughtToTheFront() {
        let model = log.model { $0.pairing = .waiting(until: .now.addingTimeInterval(60)) }, page = window(model)
        XCTAssertEqual(state.page, .home)
        model.pairing = .comparing(code: "481926", deviceName: "随身的 MacBook Pro")
        page.settle()
        XCTAssertEqual(state.page, .pairing, "只等两分钟，别让人自己去找")
    }

    /// 说明文字按极窄的宽度算最小高度会有上千点，整个窗口的内容会被顶出边界。
    func testEveryPageFitsTheSmallestWindow() throws {
        let model = log.model(), controller = HostWindowController(model: model), page = OffscreenPage(fill: controller.fill), width = HostWindowView.initialSize.width
        XCTAssertEqual(page.window.contentLayoutRect.width, width)
        page.window.setContentSize(CGSize(width: 900, height: 100))
        page.settle()
        let smallest = page.window.contentView!.frame.size
        XCTAssertEqual(smallest.width, width, "一页到底，再宽也没有东西可放")
        XCTAssertGreaterThanOrEqual(page.window.contentLayoutRect.height, HostWindowView.minimumHeight, "窗口不能缩到什么都看不见")
        func check(_ name: String) throws {
            page.settle()
            XCTAssertEqual(page.window.contentMinSize, smallest, name)
            XCTAssertEqual(page.window.contentView!.frame.size, smallest, "换一页不能把窗口撑大：\(name)")
            let scroll = try page.first(NSScrollView.self), frame = scroll.convert(scroll.bounds, to: nil)
            XCTAssertLessThanOrEqual(frame.maxX, smallest.width, name)
            XCTAssertLessThanOrEqual(frame.height, smallest.height, name)
            XCTAssertGreaterThanOrEqual(frame.minY, 0, name)
            XCTAssertLessThanOrEqual(scroll.documentView!.frame.width, smallest.width, "不能左右拖：\(name)")
        }
        try check("平时")
        model.problems = HostProblem.allCases
        try check("全是问题")
        controller.state.page = .departure
        try check("出门前看一眼")
        controller.state.page = .pairing
        let pairings: [HostPairing] = [.waiting(until: .now), .comparing(code: "481926", deviceName: Sample.long.name), .paired(deviceName: Sample.long.name), .nobodyCame,
                                       .failed(reason: String(repeating: "很长的原因。", count: 40))]
        for pairing in pairings {
            model.pairing = pairing
            try check("\(pairing)")
        }
        controller.state.page = .home
        model.isFirstSetup = true
        try check("第一次设置")
        (model.problems, model.pictureTrial, model.systemVersion) = ([.accessibilityDenied], .succeeded, Sample.macOS(27, 3))
        try check("最长的一步")
        (model.problems, model.isLocalNetworkAllowed, model.folderAccess) = ([], true, .asked)
        try check("最后一步")
        model.installation = .notInApplications
        model.move.progress = .failed(reason: String(repeating: "很长的原因。", count: 40))
        try check("没有移成")
    }

    /// 窗口小、内容多时要从头看起，不能一打开就停在中间。
    func testLongPageStartsAtTheTop() throws {
        state.page = .pairing
        let model = log.model { $0.pairing = .failed(reason: String(repeating: "很长的原因。", count: 80)) }
        let scroll = try OffscreenPage(HostWindowView(model: model, state: state), size: CGSize(width: HostWindowView.initialSize.width, height: HostWindowView.minimumHeight)).first(NSScrollView.self)
        XCTAssertGreaterThan(scroll.documentView!.frame.height, scroll.frame.height)
        XCTAssertEqual(scroll.documentVisibleRect.minY, -scroll.contentInsets.top)
    }

    /// 没人看着时不留着配对入口。关掉窗口不等于退出。
    func testClosingTheWindowEndsPairingAndNothingElse() {
        for (pairing, actions) in [(HostPairing.closed, []), (.waiting(until: .now.addingTimeInterval(60)), [HostAction.closePairing])] {
            log.actions = []
            let controller = HostWindowController(model: log.model { $0.pairing = pairing })
            let window = OffscreenPage(fill: controller.fill).window
            XCTAssertTrue(window.delegate === controller)
            window.close()
            XCTAssertEqual(log.actions, actions)
        }
    }

    /// 刚在系统设置里改完回来，看到的不能还是旧的。
    func testComingBackToTheWindowChecksAgain() {
        let controller = HostWindowController(model: log.model())
        controller.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification))
        XCTAssertEqual(log.actions, [.refreshChecks])
        controller.state.page = .connectionHistory
        controller.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification))
        XCTAssertEqual(log.actions, [.refreshChecks, .refreshChecks, .refreshConnectionHistory], "刚在另一台 Mac 上试过，要看得到那一次")
    }

    // MARK: 回不了头的事

    /// 人在外面时，顺手一个回车不能把自己关在门外。
    func testDoingNothingIsTheDefaultAnswer() {
        for question in [Confirmation.closingTheDoor(action: "停止接受连接"), .closingTheDoor(action: "退出"), .removing(Sample.laptop), .clearingConnectionHistory, .rehearsing] {
            let alert = question.alert
            XCTAssertEqual(alert.buttons.map(\.title), [question.refusal, question.action])
            XCTAssertEqual(alert.buttons[0].keyEquivalent, "\r")
            XCTAssertEqual(alert.buttons[1].keyEquivalent, "", "要做只能去点")
            XCTAssertEqual(alert.buttons[1].hasDestructiveAction, question.isDeletion)
        }
        XCTAssertEqual(Confirmation.closingTheDoor(action: "退出").title, "停下之后，从外面就再也连不进来了")
        XCTAssertTrue(Confirmation.closingTheDoor(action: "退出").message.contains("你要是正在远处操作，别点"))
    }

    /// 按钮叫「取消」还是「保留」，回车和 Esc 都得是它。
    func testReturnAndEscapeBothMeanNo() {
        @MainActor final class Presses: NSObject {
            var titles: [String] = []
            @objc func press(_ button: NSButton) { titles.append(button.title) }
        }
        for question in [Confirmation.closingTheDoor(action: "退出"), .removing(Sample.laptop)] {
            for key in [KeyEquivalent.return, .escape] {
                let alert = question.alert, presses = Presses()
                alert.layout()
                for button in alert.buttons { (button.target, button.action) = (presses, #selector(Presses.press)) }
                OffscreenPage(existing: alert.window).type(key)
                XCTAssertEqual(presses.titles, [question.refusal], "\(key == .return ? "回车" : "Esc")")
            }
        }
    }

    /// 菜单栏应用没有自己的菜单，窗口里的 ⌘W 和 ⌘C 就没有着落。⌘Q 故意不给：人在外面时顺手按下就再也连不上了。
    func testWindowShortcutsWork() {
        let keys = HostWindowController.shortcuts.items.flatMap { $0.submenu?.items ?? [] }.map(\.keyEquivalent)
        XCTAssertEqual(keys, ["c", "a", "w"])
    }
}

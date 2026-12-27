import AppKit
import PeaceDeskCore
import PeaceDeskLink
import LocalAuthentication
import XCTest
@testable import PeaceDeskControlKit

/// 只管该不该解锁、解完怎么记。那台 Mac 由测试照剧本回话，钥匙和指纹都是替身。
@MainActor final class RemoteUnlockTests: XCTestCase {
    private let owner = StandInOwner()
    private let session = RemoteSessionModel(id: .sample(1), hostName: "书房的 Mac mini")
    private var passwords: SavedPasswords!
    private var remote: RemoteUnlock?
    private var sent: [ControllerMessage] = []
    private var folder = URL(fileURLWithPath: "/")
    /// 等人的都放得很长：这台 Mac 忙的时候，几十毫秒的事也会拖到几百毫秒。要看超时的测试自己改短。
    private var patience = RemoteUnlock.Patience(untilNoAnswer: .seconds(10), untilArrived: .seconds(10), untilTyped: .milliseconds(40), untilShown: .seconds(10))
    private var model: UnlockModel { session.unlock }
    private var record: SavedPasswords.Record { passwords.record(of: session.id) }

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "peacedesk-unlock-\(UUID().uuidString)")
        passwords = SavedPasswords(folder: folder, system: owner.system)
        session.abilities = [.unlock]
        session.terminal = TerminalAccess(userName: "someone", hostKeys: [], isRemoteLoginOn: true, isKeyAuthorized: false)
    }

    override func tearDown() async throws {
        remote?.close()
        try? FileManager.default.removeItem(at: folder)
    }

    /// 人点了「连接」，窗口刚打开。
    private func open() {
        remote = RemoteUnlock(session: session, passwords: passwords, window: nil, patience: patience) { [unowned self] in sent.append($0) }
    }

    private func savePassword(_ text: String = "open sesame", isProven: Bool = true, of userName: String = "someone") async throws {
        let sealed = try await passwords.seal(XCTUnwrap(HostPassword(text)), of: userName, on: session.id)
        try passwords.save(.init(userName: userName, password: sealed, isProven: isProven, wasAsked: true), of: session.id)
    }

    /// 连上了，正锁着。为连接按的指纹早就过去了。
    private func connectToLockedMac() async {
        open()
        (session.phase, session.screen) = (.connected, .locked)
        await settle()
        XCTAssertEqual(sent, [], "人没点就不能发")
    }

    /// 那台 Mac 说结果。解开了的话，屏幕也跟着变。
    private func answer(_ result: UnlockResult, file: StaticString = #filePath, line: UInt = #line) async {
        await expect("密码发出去了", file: file, line: line) { !sent.isEmpty }
        if result == .unlocked { session.screen = .unlocked }
        session.unlockResult = result
    }

    /// 人自己在画面里输了密码。
    private func unlockByHand() async {
        (session.isControlling, session.screen) = (true, .locked)
        await pause(60)
        session.screen = .unlocked
        await settle()
    }

    private func lock() async {
        session.screen = .locked
        await settle()
    }

    /// 模型的变化要在主线程上转一圈才送到。不等时间，等的话可能被系统拖长。
    private func settle() async { for _ in 0..<20 { await Task.yield() } }

    private func message(_ text: String) -> ControllerMessage { .unlock(password: Data(text.utf8)) }

    // MARK: 点按钮解锁

    func testPressingTheButtonAsksOnceAndUnlocks() async throws {
        try await savePassword()
        await connectToLockedMac()
        XCTAssertTrue(model.hasPassword)
        model.perform(.unlock)
        model.perform(.unlock)
        await expect("发出去了") { !sent.isEmpty }
        XCTAssertEqual(model.stage, .unlocking)
        await answer(.unlocked)
        await expect("解开了") { model.stage == .idle }
        XCTAssertEqual(sent, [message("open sesame")], "连点两下也只发一遍")
        XCTAssertEqual(owner.timesAsked, 1)
        XCTAssertNil(model.question, "不是人自己输的")
        XCTAssertEqual(record.unlocksByHand, 0)

        // 会话中又锁上了，照样能用，还是要按指纹。
        await lock()
        XCTAssertTrue(model.hasPassword)
        sent = []
        model.perform(.unlock)
        await answer(.unlocked)
        await expect("又解开了") { model.stage == .idle }
        XCTAssertEqual(owner.timesAsked, 2)
    }

    func testNotPressingTheFingerprintSendsNothingAndSaysNothing() async throws {
        try await savePassword()
        await connectToLockedMac()
        for refusal: LAError.Code in [.userCancel, .systemCancel, .userFallback, .authenticationFailed] {
            owner.refusal = refusal
            let before = owner.timesAsked
            model.perform(.unlock)
            await expect("问过了") { owner.timesAsked == before + 1 }
            await settle()
            XCTAssertEqual(model.stage, .idle)
            XCTAssertTrue(model.hasPassword)
        }
        XCTAssertEqual(sent, [])
        // 不按一次，下次还能按。
        owner.refusal = nil
        model.perform(.unlock)
        await expect("这次发出去了") { !sent.isEmpty }
    }

    /// 刚存下的还不知道对不对，解开一次才算数。
    func testTheFirstSuccessProvesThePassword() async throws {
        try await savePassword(isProven: false)
        await connectToLockedMac()
        model.perform(.unlock)
        await answer(.unlocked)
        await expect("记下来了") { record.isProven }
        XCTAssertNotNil(record.password)
    }

    // MARK: 没解开

    /// 不对的先停用，请人自己输，解开以后再问。一次锁屏里不会再自动打第二遍。
    func testAWrongPasswordIsSetAsideAndAskedAboutAfterwards() async throws {
        for isProven in [true, false] {
            let before = owner.timesAsked
            try await savePassword("old password", isProven: isProven)
            await connectToLockedMac()
            model.perform(.unlock)
            await answer(.rejected)
            await expect("知道不对了") { model.stage == .failed(isProven ? .rejected : .neverWorked) }
            XCTAssertTrue(model.wasRejected && record.wasRejected)
            model.perform(.unlock)
            await settle()
            XCTAssertEqual(sent.count, 1)
            XCTAssertNil(model.question, "还没解开，先别问")

            await unlockByHand()
            XCTAssertEqual(model.stage, .idle)
            XCTAssertEqual(model.question, .update)
            // 没答就关了窗口：还停着，为连接按的指纹也不能拿它去解锁。
            remote?.close()
            (model.question, session.phase) = (nil, .connecting)
            open()
            confirm()
            (session.phase, session.screen) = (.connected, .locked)
            await settle()
            model.perform(.unlock)
            await settle()
            XCTAssertEqual(sent.count, 1)
            XCTAssertEqual(owner.timesAsked, before + 1)
            // 下次自己输了密码再问。
            await unlockByHand()
            XCTAssertEqual(model.question, .update)
            // 不用更新，就是它还对：人先在密码框里打过几个字的话，对的也会变成不对。
            model.perform(.declineQuestion)
            XCTAssertNil(model.question)
            for _ in 0..<4 { await unlockByHand() }
            XCTAssertNil(model.question)
            await lock()
            model.perform(.unlock)
            await expect("接着用它") { sent == [message("old password"), message("old password")] }
            XCTAssertEqual(record.isProven, isProven)
            remote?.close()
            (sent, session.phase, session.isControlling) = ([], .connecting, false)
        }
    }

    /// 更新以后，停用的那份就没了。
    func testUpdatingReplacesTheRejectedPassword() async throws {
        try await savePassword("old password")
        await connectToLockedMac()
        model.perform(.unlock)
        await answer(.rejected)
        await expect("停用了") { model.wasRejected }
        await unlockByHand()
        model.perform(.startRemembering)
        XCTAssertNil(model.question)
        try enter("open sesame")
        await expect("存好了") { model.entry == nil }
        XCTAssertFalse(model.wasRejected)
        await lock()
        sent = []
        model.perform(.unlock)
        await expect("用的是新的") { sent == [message("open sesame")] }
    }

    func testNothingTypedCanBeTriedAgain() async throws {
        try await savePassword()
        await connectToLockedMac()
        model.perform(.unlock)
        await answer(.notReady)
        await expect("没打") { model.stage == .failed(.notReady) }
        XCTAssertTrue(model.hasPassword)
        sent = []
        model.perform(.unlock)
        await answer(.interrupted)
        await expect("打到一半") { model.stage == .failed(.interrupted) }
        XCTAssertNotNil(record.password, "密码本身没有错")
        // 这次锁屏不会再替他打了。断了又接上再点，也只说一遍为什么，不让他白按指纹。
        for phase in [ConnectionPhase.reconnecting(since: .now), .connected] {
            session.phase = phase
            await settle()
            XCTAssertEqual(model.stage, .idle)
        }
        let before = owner.timesAsked
        model.perform(.unlock)
        XCTAssertEqual(model.stage, .failed(.interrupted))
        await settle()
        XCTAssertEqual(owner.timesAsked, before)
        XCTAssertEqual(sent.count, 1)
        // 有人在那边解开了，下次锁屏从头来。
        session.screen = .unlocked
        await expect("不说了") { model.stage == .idle }
        await lock()
        model.perform(.unlock)
        await expect("又能用了") { sent.count == 2 }

        // 打着字，有人在那台 Mac 前面解开了：先知道解开了，再知道没打完。下次锁屏照样能用。
        session.screen = .unlocked
        await settle()
        session.unlockResult = .interrupted
        await expect("说完了") { model.stage == .failed(.interrupted) }
        await lock()
        model.perform(.unlock)
        await expect("不受上次影响") { sent.count == 3 }
    }

    func testNoAnswerIsSaidAndAnUnlockedMacIsNot() async throws {
        patience.untilNoAnswer = .milliseconds(300)
        try await savePassword()
        await connectToLockedMac()
        model.perform(.unlock)
        await expect("等不到") { model.stage == .failed(.noAnswer) }
        XCTAssertNotNil(record.password)
        sent = []
        model.perform(.unlock)
        await answer(.notLocked)
        await expect("本来就开着") { model.stage == .idle }
    }

    func testAPasswordThatDoesNotOpenIsKeptAndSaid() async throws {
        try await savePassword()
        var broken = record
        broken.password?.box[20] ^= 1
        try passwords.save(broken, of: session.id)
        await connectToLockedMac()
        model.perform(.unlock)
        await expect("打不开") { model.stage == .failed(.unreadable) }
        XCTAssertNotNil(record.password)
        XCTAssertEqual(sent, [])
    }

    // MARK: 中途变了

    func testTheFingerprintDialogGoesAwayWhenItIsNoLongerNeeded() async throws {
        try await savePassword()
        for change: (RemoteSessionModel) -> Void in [{ $0.screen = .unlocked }, { $0.phase = .reconnecting(since: .now) }] {
            await connectToLockedMac()
            owner.isAway = true
            let before = owner.timesAsked
            model.perform(.unlock)
            await expect("框弹出来了") { owner.timesAsked == before + 1 }
            change(session)
            await settle()
            // 框已经收起来了，这时再有人按也不算。
            owner.isAway = false
            (session.phase, session.screen) = (.connected, .locked)
            await pause(50)
            XCTAssertEqual(sent, [])
            XCTAssertEqual(owner.timesOpened, 0)
            XCTAssertEqual(model.stage, .idle)
            remote?.close()
        }
    }

    func testNothingIsSentToAMacThatCanNoLongerTakeIt() async throws {
        try await savePassword()
        await connectToLockedMac()
        owner.isAway = true
        model.perform(.unlock)
        await expect("框弹出来了") { owner.timesAsked == 1 }
        session.problems = [.accessibilityDenied]
        owner.isAway = false
        await expect("按过了") { owner.timesOpened == 1 }
        await pause(50)
        XCTAssertEqual(sent, [], "它现在打不了字")
        XCTAssertEqual(model.stage, .idle)
    }

    func testLosingTheConnectionWhileUnlockingStartsOver() async throws {
        try await savePassword()
        await connectToLockedMac()
        model.perform(.unlock)
        await expect("发出去了") { !sent.isEmpty }
        session.phase = .reconnecting(since: .now)
        await expect("不等了") { model.stage == .idle }
        // 迟到的结果没有人听了。
        session.unlockResult = .rejected
        await pause(100)
        XCTAssertNotNil(record.password)
        session.phase = .connected
        await settle()
        XCTAssertEqual(model.stage, .idle)
        XCTAssertEqual(sent.count, 1, "自己重连上来的，绝不自动解锁")
    }

    // MARK: 一次指纹，连接带解锁

    /// 刚为连接按过一次指纹。
    private func confirm(secondsAgo: Double = 0) { passwords.ownerConfirmed(OwnerConfirmation(context: LAContext(), at: .now - .seconds(secondsAgo))) }

    func testOneFingerprintConnectsAndUnlocks() async throws {
        try await savePassword()
        open()
        confirm()
        session.phase = .connected
        await settle()
        // 锁没锁着，连上以后才说。
        session.screen = .locked
        await answer(.unlocked)
        XCTAssertEqual(sent, [message("open sesame")])
        XCTAssertEqual(owner.timesAsked, 0, "没有再弹一次")
        await expect("解开了") { model.stage == .idle }
        // 只有这一次。
        await lock()
        XCTAssertEqual(sent.count, 1)
    }

    /// 重新连接也是人点的，同样算数。断线期间人点的「立即重连」也是。
    func testConnectingAgainByHandCountsToo() async throws {
        try await savePassword()
        for phase in [ConnectionPhase.connecting, .reconnecting(since: .now)] {
            open()
            session.phase = .ended(.disconnected)
            await settle()
            session.phase = phase
            remote?.personDid(.reconnect)
            confirm()
            await settle()
            (session.phase, session.screen) = (.connected, .locked)
            await expect("解锁") { sent.count == 1 }
            remote?.close()
            (sent, session.phase) = ([], .connecting)
        }
        XCTAssertEqual(owner.timesAsked, 0)
    }

    func testOnlyThisVeryConnectionMayUnlockByItself() async throws {
        try await savePassword()
        let longAgo = Duration.milliseconds(20)
        func arrive(_ what: String, within limit: Duration = .seconds(10), _ prepare: () async -> Void) async {
            patience.untilArrived = limit
            (session.phase, session.screen, session.problems, session.abilities) = (.connecting, .unlocked, [], [.unlock])
            open()
            await prepare()
            (session.phase, session.screen) = (.connected, .locked)
            await pause(100)
            XCTAssertEqual(sent, [], what)
            XCTAssertEqual(model.stage, .idle, what)
            remote?.close()
            sent = []
        }
        await arrive("没为连接按过指纹") {}
        await arrive("以前按的") { confirm(secondsAgo: 5) }
        await arrive("自己连回来的") {
            confirm()
            session.phase = .connected
            await settle()
            session.phase = .reconnecting(since: .now)
            await settle()
        }
        await arrive("没连上，后来是自己连的") {
            confirm()
            session.phase = .ended(.unreachable)
            await settle()
        }
        await arrive("连上好一会儿才锁的", within: longAgo) {
            confirm()
            session.phase = .connected
            await settle()
            await pause(40)
        }
        await arrive("他自己刚锁上") {
            confirm()
            session.phase = .connected
            await settle()
            remote?.personDid(.lockScreen)
        }
        await arrive("连着的时候换会话", within: longAgo) {
            session.phase = .connected
            await settle()
            await pause(40)
            remote?.personDid(.reconnect)
            confirm()
        }
        await arrive("它现在打不了字") {
            confirm()
            session.problems = [.accessibilityDenied]
        }
        await arrive("它不会替人解锁") {
            confirm()
            session.abilities = []
        }
        await arrive("存的是另一个账号的") {
            confirm()
            session.terminal?.userName = "somebody"
        }
        XCTAssertEqual(owner.timesAsked, 0, "哪一种都不能弹指纹")
    }

    /// 每次连上都遮住它的屏幕的，先遮好再解锁，不然桌面会闪出来一下。没遮成就不替人解，按钮还在。
    func testTheScreenIsCoveredBeforeItIsUnlocked() async throws {
        try await savePassword()
        session.screenCover.isAutomatic = true
        for covers in [true, false] {
            // 遮上比「刚连上」久得多。
            (patience.untilArrived, patience.untilCovered) = (.milliseconds(300), covers ? .seconds(10) : .milliseconds(400))
            open()
            confirm()
            (session.phase, session.screen) = (.connected, .locked)
            await pause(500)
            XCTAssertEqual(sent, [], "还没遮好")
            XCTAssertTrue(model.hasPassword)
            session.screenCover.isOn = true
            if covers {
                await answer(.unlocked)
                await expect("解开了") { model.stage == .idle }
            } else {
                await pause(100)
                XCTAssertEqual(sent, [], "等太久了，由他自己点")
            }
            remote?.close()
            (sent, session.phase, session.screen, session.screenCover.isOn) = ([], .connecting, .unlocked, false)
        }
        XCTAssertEqual(owner.timesAsked, 0)
    }

    /// 系统不认连接时的那次指纹：不再弹框，把按钮留给人。
    func testAnUnusableEarlierFingerprintOnlyLeavesTheButton() async throws {
        try await savePassword()
        open()
        owner.isForgotten = true
        confirm()
        (session.phase, session.screen) = (.connected, .locked)
        await pause(100)
        XCTAssertEqual(sent, [])
        XCTAssertEqual(owner.timesAsked, 0)
        XCTAssertEqual(model.stage, .idle)
        XCTAssertTrue(model.hasPassword)
        model.perform(.unlock)
        await expect("自己点就能用") { sent.count == 1 }
        XCTAssertEqual(owner.timesAsked, 1)
    }

    // MARK: 要不要记住

    func testTheThirdUnlockByHandAsksOnceAndNeverAgain() async throws {
        open()
        session.phase = .connected
        for _ in 0..<2 {
            await unlockByHand()
            XCTAssertNil(model.question)
        }
        // 关了应用再来也接着数。
        remote?.close()
        open()
        await unlockByHand()
        XCTAssertEqual(model.question, .remember)
        // 还没轮到说它就关了窗口，等于没问过。
        remote?.close()
        open()
        model.question = nil
        await unlockByHand()
        XCTAssertEqual(model.question, .remember)
        model.perform(.questionWasRead)
        XCTAssertEqual(model.question, .remember, "接着等他答")
        remote?.close()
        open()
        model.question = nil
        for _ in 0..<4 { await unlockByHand() }
        XCTAssertNil(model.question, "没答也不再问")
    }

    /// 他自己点了，不用等读完也算问过。
    func testAnsweringEarlyAlsoCounts() async throws {
        for action in [UnlockAction.declineQuestion, .startRemembering] {
            try passwords.save(.init(), of: session.id)
            session.phase = .connected
            open()
            for _ in 0..<3 { await unlockByHand() }
            XCTAssertEqual(model.question, .remember)
            model.perform(action)
            XCTAssertNil(model.question)
            model.perform(.stopRemembering)
            await unlockByHand()
            XCTAssertNil(model.question, "\(action)")
            remote?.close()
        }
    }

    /// 要不要更新的那一问，读没读完都一样：密码还停用着，下次还得问。
    func testReadingTheUpdateQuestionChangesNothing() async throws {
        try await savePassword("old password")
        await connectToLockedMac()
        model.perform(.unlock)
        await answer(.rejected)
        await expect("停用了") { model.wasRejected }
        await unlockByHand()
        let before = record
        model.perform(.questionWasRead)
        XCTAssertEqual(model.question, .update)
        XCTAssertEqual(record.wasRejected, before.wasRejected)
        XCTAssertEqual(record.wasAsked, before.wasAsked)
    }

    func testOnlyUnlocksByThePersonAreCounted() async throws {
        open()
        session.phase = .connected
        await settle()
        func unlocked(_ prepare: () async -> Void) async {
            await prepare()
            session.screen = .unlocked
            await settle()
        }
        // 键盘不在那边，是有人在它前面解开的。
        await unlocked {
            session.isControlling = false
            await lock()
            await pause(60)
        }
        session.isControlling = true
        // 断线期间开的。
        await unlocked {
            await lock()
            await pause(60)
            session.phase = .reconnecting(since: .now)
            await settle()
            session.phase = .connected
        }
        session.screen = .loginWindow
        await pause(60)
        session.screen = .unlocked
        await settle()
        XCTAssertEqual(record.unlocksByHand, 0)
        await unlockByHand()
        XCTAssertEqual(record.unlocksByHand, 1)
        session.abilities = []
        await unlockByHand()
        XCTAssertEqual(record.unlocksByHand, 1, "那台 Mac 不会替人解锁，存了也没用")

        session.abilities = [.unlock]
        remote?.close()
        patience.untilTyped = .seconds(10)
        open()
        await unlockByHand()
        XCTAssertEqual(record.unlocksByHand, 1, "刚锁上就开了，来不及是人输的密码")
    }

    // MARK: 小窗

    private func enter(_ text: String) throws { model.perform(.remember(try XCTUnwrap(HostPassword(text)))) }

    /// 锁着就当场解锁一次，对了才存。
    func testSavingWhileLockedTriesItFirst() async throws {
        await connectToLockedMac()
        model.perform(.startRemembering)
        XCTAssertEqual(model.entry, .typing())
        XCTAssertNil(record.password)
        try enter("open sesame")
        XCTAssertEqual(model.entry, .checking)
        try enter("open sesame")
        await answer(.unlocked)
        await expect("存好了") { model.entry == nil }
        XCTAssertEqual(sent, [message("open sesame")])
        XCTAssertTrue(model.hasPassword)
        XCTAssertTrue(record.isProven)
        XCTAssertEqual(record.userName, "someone")
        XCTAssertEqual(owner.timesAsked, 0, "存的时候不弹指纹")
        XCTAssertEqual(record.unlocksByHand, 0, "不是人在画面里输的")

        await lock()
        sent = []
        model.perform(.unlock)
        await expect("下次就能用") { sent == [message("open sesame")] }
    }

    func testAWrongPasswordIsNotSaved() async throws {
        await connectToLockedMac()
        model.perform(.startRemembering)
        try enter("wrong")
        await answer(.rejected)
        await expect("说不对") { if case .stopped = model.entry { true } else { false } }
        XCTAssertNil(record.password)
        // 那台 Mac 一次锁屏只替人打一遍，再输也没有用。
        try enter("open sesame")
        await settle()
        XCTAssertEqual(sent.count, 1)
        // 解开以后就能接着记。
        await unlockByHand()
        XCTAssertEqual(model.entry, .typing())
        try enter("open sesame")
        await expect("存好了") { model.entry == nil }
        XCTAssertEqual(sent.count, 1, "没锁着就不用试")
        XCTAssertNotNil(record.password)
        XCTAssertFalse(record.isProven, "下次解开了才算数")
    }

    func testOtherOutcomesLetThePersonTryAgain() async throws {
        patience.untilNoAnswer = .milliseconds(400)
        await connectToLockedMac()
        model.perform(.startRemembering)
        try enter("open sesame")
        await answer(.notReady)
        func canTryAgain() -> Bool { if case .typing(_?) = model.entry { true } else { false } }
        await expect("没打") { canTryAgain() }
        sent = []
        try enter("open sesame")
        await expect("没回音") { canTryAgain() }
        XCTAssertNil(record.password)
        sent = []
        try enter("open sesame")
        await answer(.notLocked)
        await expect("本来就开着，先存下") { model.entry == nil }
        XCTAssertNotNil(record.password)
        XCTAssertFalse(record.isProven)
    }

    /// 存着的那份刚被那台 Mac 拒绝过，这次锁屏里再输什么它都不会试了。
    func testTheSheetSaysWhenThisLockIsUsedUp() async throws {
        try await savePassword("old password")
        await connectToLockedMac()
        model.perform(.unlock)
        await answer(.rejected)
        await expect("不对") { model.stage == .failed(.rejected) }
        func isUsedUp() -> Bool { if case .stopped = model.entry { true } else { false } }
        model.perform(.startRemembering)
        XCTAssertTrue(isUsedUp())
        // 关掉再打开，断了又接上，都还是这次锁屏。
        model.perform(.stopRemembering)
        XCTAssertNil(model.entry)
        model.perform(.startRemembering)
        XCTAssertTrue(isUsedUp())
        for phase in [ConnectionPhase.reconnecting(since: .now), .connected] {
            session.phase = phase
            await settle()
            XCTAssertTrue(isUsedUp())
        }
        await unlockByHand()
        XCTAssertEqual(model.entry, .typing())
        await lock()
        XCTAssertEqual(model.entry, .typing(), "又一次锁屏，重新算")
    }

    func testCancellingOrLosingTheMacSavesNothing() async throws {
        await connectToLockedMac()
        model.perform(.startRemembering)
        try enter("open sesame")
        await expect("发出去了") { !sent.isEmpty }
        model.perform(.stopRemembering)
        XCTAssertNil(model.entry)
        await answer(.unlocked)
        await settle()
        XCTAssertNil(record.password)

        await lock()
        model.perform(.startRemembering)
        try enter("open sesame")
        session.phase = .reconnecting(since: .now)
        await expect("小窗留着，等它接上") { model.entry == .typing() }
        try enter("open sesame")
        XCTAssertEqual(model.entry, .typing(), "断着的时候不能存")
        session.phase = .ended(.byHost(.stoppedAtHost))
        await expect("会话没了，小窗也收起来") { model.entry == nil }
        XCTAssertNil(record.password)
    }

    /// 小窗开在远程窗口上。取消、存好、窗口要关了，都得收起来，不能留在屏幕上。
    func testTheSheetOpensOnTheWindowAndAlwaysGoesAway() async throws {
        final class Stage: NSViewController {
            var shown: [NSViewController] = []
            override func loadView() { view = NSView() }
            override func presentAsSheet(_ viewController: NSViewController) { shown.append(viewController) }
            override func dismiss(_ viewController: NSViewController) { shown.removeAll { $0 === viewController } }
        }
        Offscreen.prepare()
        let stage = Stage(), window = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentViewController = stage
        let remote = RemoteUnlock(session: session, passwords: passwords, window: window, patience: patience) { _ in }
        self.remote = remote
        session.phase = .connected
        await settle()
        let endings: [() throws -> Void] = [{ self.model.perform(.stopRemembering) }, { try self.enter("open sesame") }, { remote.close() }]
        for (index, end) in endings.enumerated() {
            model.perform(.startRemembering)
            model.perform(.startRemembering)
            XCTAssertEqual(stage.shown.count, 1, "点两下也只开一个")
            try end()
            await expect("第 \(index) 种") { stage.shown.isEmpty && model.entry == nil }
        }
    }

    func testSavingFailuresAreSaid() async throws {
        open()
        session.phase = .connected
        await settle()
        // 目录的位置上是一个文件，怎么写都写不进去。
        try Data().write(to: folder)
        model.perform(.startRemembering)
        try enter("open sesame")
        await expect("说了") { if case .typing(let problem?) = model.entry { problem.hasPrefix("没能存下来") } else { false } }
        XCTAssertFalse(model.hasPassword)
        model.perform(.forget)
        XCTAssertTrue(session.notice?.hasPrefix("没能删掉存着的密码") == true)
    }

    // MARK: 忘掉

    func testForgettingRemovesThePasswordAndDoesNotNagAgain() async throws {
        try await savePassword()
        await connectToLockedMac()
        model.perform(.forget)
        XCTAssertFalse(model.hasPassword)
        XCTAssertNil(record.password)
        for _ in 0..<4 { await unlockByHand() }
        XCTAssertNil(model.question)
        model.perform(.startRemembering)
        XCTAssertEqual(model.entry, .typing(), "自己想存随时能存")
    }

    func testForgettingWhileUnlockingStaysForgotten() async throws {
        try await savePassword()
        await connectToLockedMac()
        model.perform(.unlock)
        await expect("发出去了") { !sent.isEmpty }
        model.perform(.forget)
        session.unlockResult = .rejected
        await pause(100)
        XCTAssertEqual(model.stage, .idle)
        XCTAssertFalse(record.wasRejected, "忘掉的，不用再问要不要更新")
    }

    /// 那台 Mac 取消了配对，密码跟着删。窗口关掉以后，正在存的也不能再写回来。
    func testUnpairingRemovesEverything() async throws {
        try await savePassword()
        await connectToLockedMac()
        session.phase = .ended(.refused)
        await settle()
        XCTAssertNotNil(record.password, "谁都能装作不认识，这一句不算数")
        session.phase = .ended(.byHost(.unpaired))
        await expect("删了") { record == .init() }
        XCTAssertFalse(model.hasPassword)

        (session.phase, session.screen) = (.connected, .unlocked)
        for turns in 0..<10 {
            open()
            await settle()
            model.perform(.startRemembering)
            try enter("open sesame")
            await pause(turns)
            remote?.close()
            try passwords.forget(session.id)
            await pause(20)
            XCTAssertEqual(record, .init(), "第 \(turns) 次")
        }
    }

    func testAPasswordOfAnotherAccountIsNotOffered() async throws {
        try await savePassword(of: "somebody")
        await connectToLockedMac()
        XCTAssertFalse(model.hasPassword)
        model.perform(.unlock)
        await settle()
        XCTAssertEqual(owner.timesAsked, 0)
        // 对方报来的账号名不合规矩，就当还不知道。
        session.terminal?.userName = "a; rm -rf ~"
        await settle()
        XCTAssertNil(model.userName)
        model.perform(.startRemembering)
        XCTAssertNil(model.entry)
    }
}

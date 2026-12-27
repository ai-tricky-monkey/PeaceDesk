@testable import PeaceDeskControlKit
import PeaceDeskCore
@testable import PeaceDeskShare
import XCTest

/// ⌘V 扣不扣、什么时候补，都不碰剪贴板和键盘。
@MainActor final class PasteHoldTests: XCTestCase {
    private var copy: (change: Int, status: LocalCopy.Status) = (1, .pending)
    private var sent: [InputEvent] = [], failures: [PasteHold.Failure] = [], hurries = 0, cancellations = 0
    /// 时限到了要做的事，由测试来触发。
    private var timeUp: (() -> Void)?
    private var timer: Task<Void, Never>?
    private lazy var hold = PasteHold(newestCopy: { self.copy }, hurry: { self.hurries += 1 }, cancelFiles: { self.cancellations += 1 }, send: { self.sent.append($0) },
                                      report: { self.failures.append($0) }, after: { delay, body in
                                          XCTAssertEqual(delay, .seconds(3))
                                          self.timeUp = body
                                          let timer = Task {}
                                          self.timer = timer
                                          return timer
                                      })
    private static let files = LocalCopy.Status.files(LocalFiles(urls: [URL(filePath: "/tmp/a")], bytes: 5))

    private static let leftCommand: UInt16 = 0x37, leftShift: UInt16 = 0x38
    private static let command = ModifierFlags(rawValue: ModifierFlags.command.rawValue | 0x8), shift = ModifierFlags(rawValue: ModifierFlags.shift.rawValue | 0x2)

    /// 照真的键盘来：修饰键先发出去，再问 V。
    @discardableResult
    private func pressPaste(_ modifiers: ModifierFlags = command, isRepeat: Bool = false) -> Bool {
        for (code, flag) in [(Self.leftCommand, Self.command), (Self.leftShift, Self.shift)] where modifiers.isSuperset(of: flag) { hold.noteSent(key(code, true)) }
        return hold.holdsBack(KeySignal(kind: .press(isRepeat: isRepeat), code: 9, flags: modifiers, time: 0), modifiers)
    }

    private func key(_ code: UInt16, _ isDown: Bool, _ flags: ModifierFlags = []) -> InputEvent { .key(code: code, isDown: isDown, isRepeat: false, flags: flags) }

    private func arrive() {
        copy.status = .settled
        hold.refresh()
    }

    func testNothingIsHeldWhenThereIsNothingNew() {
        copy.status = .settled
        XCTAssertFalse(pressPaste())
        XCTAssertEqual(hurries, 0)
        XCTAssertNil(timeUp)
    }

    func testOnlyPasteIsHeld() {
        for (code, modifiers) in [(8, Self.command), (9, []), (9, Self.shift), (9, Self.command.union(.control))] as [(UInt16, ModifierFlags)] {
            XCTAssertFalse(hold.holdsBack(KeySignal(kind: .press(isRepeat: false), code: code, flags: modifiers, time: 0), modifiers), "\(code) \(modifiers)")
        }
        XCTAssertFalse(hold.holdsBack(KeySignal(kind: .release, code: 9, flags: Self.command, time: 0), Self.command))
        XCTAssertFalse(pressPaste(isRepeat: true), "按着不放的重复，没记过按下的本来就不发")
        XCTAssertTrue(pressPaste())
    }

    /// 等到了就补发一次：⌘ 还按着，只补 V。
    func testPasteHappensOnceTheCopyArrives() {
        XCTAssertTrue(pressPaste())
        XCTAssertEqual(hurries, 1)
        XCTAssertTrue(pressPaste(), "等得着急又按了一下")
        hold.refresh()
        XCTAssertEqual(sent, [], "还没送到")
        arrive()
        XCTAssertEqual(sent, [key(9, true, Self.command), key(9, false, Self.command)])
        arrive()
        timeUp?()
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(failures, [])
        XCTAssertFalse(pressPaste(), "再按就是普通的 ⌘V")
    }

    /// 等的时候多半已经松了手。那台 Mac 上 ⌘ 已经抬起，要替他按一下，再松开。
    func testModifiersReleasedMeanwhileArePressedAgain() {
        XCTAssertTrue(pressPaste(Self.command.union(Self.shift)))
        hold.noteSent(key(Self.leftCommand, false))
        arrive()
        let both = Self.command.union(Self.shift)
        XCTAssertEqual(sent, [key(Self.leftCommand, true, both), key(9, true, both), key(9, false, both), key(Self.leftCommand, false)])

        sent = []
        copy = (2, .pending)
        XCTAssertTrue(pressPaste(both))
        hold.noteSent(.releaseAll)
        arrive()
        XCTAssertEqual(sent.map { if case .key(let code, let isDown, _, _) = $0 { isDown ? Int(code) : -Int(code) } else { 0 } }, [0x38, 0x37, 9, -9, -0x37, -0x38])
    }

    /// 人已经在做别的：这时再粘贴，会粘到不该粘的地方。
    func testDoingAnythingElseCallsItOff() {
        let place = PointerPosition(sequence: 1, x: 0, y: 0)
        for event in [key(0x24, true), .button(0, isDown: true, clickCount: 1, at: place, flags: []), .capsLockKey(isDown: true)] {
            XCTAssertTrue(pressPaste())
            hold.noteSent(event)
            arrive()
            XCTAssertEqual(failures, [.late], "\(event)")
            (copy, failures) = ((copy.change + 1, .pending), [])
        }
        XCTAssertTrue(pressPaste())
        hold.noteSent(key(0x35, true))
        arrive()
        XCTAssertEqual(failures, [], "按 Esc 是自己不要了，不用说")
        XCTAssertEqual(sent, [])

        copy = (9, .pending)
        XCTAssertTrue(pressPaste())
        for event in [key(Self.leftCommand, false), key(9, false), key(0x24, false), .button(0, isDown: false, clickCount: 1, at: place, flags: []),
                      .scroll(ScrollDelta(x: 0, y: 1, isPrecise: true), at: place, flags: []), .pointerRested(at: place)] { hold.noteSent(event) }
        arrive()
        XCTAssertEqual(sent.count, 4, "松手、滚动不算做别的")
    }

    /// 过了时限就当没按过，之后到了也不能自己粘出来。
    func testItGivesUpInTime() {
        XCTAssertTrue(pressPaste())
        timeUp?()
        XCTAssertEqual(failures, [.late])
        arrive()
        XCTAssertEqual(sent, [])
        XCTAssertFalse(pressPaste())
    }

    /// 剪贴板那条线连不上时，这边复制的一直送不到。等过一次就够了，不能从此连人在那台 Mac 上复制的也粘贴不了。
    func testACopyThatNeverArrivesDoesNotBlockWhatWasCopiedThere() {
        let copyThere = key(8, true, Self.command)
        hold.noteSent(copyThere)
        XCTAssertTrue(pressPaste(), "多半马上就到，先等一次")
        timeUp?()
        XCTAssertEqual(failures, [.late])
        XCTAssertFalse(pressPaste())
        hold.noteSent(copyThere)
        XCTAssertFalse(pressPaste(), "在那边又复制了一次")

        copy = (2, .pending)
        XCTAssertTrue(pressPaste(), "又在这台 Mac 上复制了新的")
        timeUp?()
        XCTAssertTrue(pressPaste(), "没在那边复制过，放行的话粘出来的是旧的")
    }

    func testLeavingTheRemoteMacCallsItOffQuietly() {
        XCTAssertTrue(pressPaste())
        hold.giveUp(nil)
        arrive()
        XCTAssertEqual(sent, [])
        XCTAssertEqual(failures, [])
    }

    /// 送不过去的，头一次按不能照发，粘出来的是旧内容。说过原因以后就放行：那台 Mac 上可能又复制了别的。
    func testACopyThatCannotBeSentIsExplainedOnce() {
        copy.status = .blocked(.tooLarge)
        XCTAssertTrue(pressPaste())
        XCTAssertEqual(failures, [.blocked(.tooLarge)])
        XCTAssertFalse(pressPaste())
        // 等着等着才知道送不过去，也一样。
        copy = (2, .pending)
        XCTAssertTrue(pressPaste())
        copy.status = .blocked(nil)
        hold.refresh()
        XCTAssertEqual(failures, [.blocked(.tooLarge), .blocked(nil)])
        XCTAssertFalse(pressPaste())
        XCTAssertEqual(sent, [])
        copy = (3, .blocked(.concealed))
        XCTAssertTrue(pressPaste(), "又复制了一份，重新说")
    }

    // MARK: 等文件

    /// 文件等到传完为止，传到哪了看得见。
    func testFilesHaveNoTimeLimit() {
        copy.status = Self.files
        XCTAssertTrue(pressPaste())
        XCTAssertEqual(hurries, 1)
        XCTAssertNil(timeUp)
        XCTAssertTrue(hold.isHeld)
        arrive()
        XCTAssertEqual(sent, [key(9, true, Self.command), key(9, false, Self.command)])
        XCTAssertFalse(hold.isHeld)
    }

    /// 按下的时候还没看过是什么，看了才知道是文件。
    func testFindingOutItIsFilesStopsTheClock() {
        XCTAssertTrue(pressPaste())
        XCTAssertEqual(timer?.isCancelled, false)
        copy.status = Self.files
        hold.refresh()
        XCTAssertEqual(timer?.isCancelled, true)
        XCTAssertEqual(hurries, 2, "知道是文件了才能开始传")
        arrive()
        XCTAssertEqual(sent.count, 2)
    }

    /// 说了按 Esc 取消，那一下就不能再送到那台 Mac 上去关掉别的东西。
    func testEscapeCancelsTheFilesAndGoesNoFurther() {
        let escape = KeySignal(kind: .press(isRepeat: false), code: 0x35, flags: [], time: 0)
        copy.status = Self.files
        XCTAssertFalse(hold.holdsBack(escape, []), "没有在等")
        XCTAssertTrue(pressPaste())
        let forceQuit: ModifierFlags = [.command, .option]
        XCTAssertFalse(hold.holdsBack(KeySignal(kind: .press(isRepeat: false), code: 0x35, flags: forceQuit, time: 0), forceQuit), "那台 Mac 的「强制退出」")
        XCTAssertEqual(cancellations, 0)
        XCTAssertTrue(hold.holdsBack(escape, []))
        XCTAssertEqual(cancellations, 1)
        XCTAssertFalse(hold.holdsBack(escape, []))
        arrive()
        XCTAssertEqual(sent, [])
        XCTAssertEqual(failures, [])

        copy = (2, .pending)
        XCTAssertTrue(pressPaste())
        XCTAssertFalse(hold.holdsBack(escape, []), "等文字只有一会儿，没说过按 Esc")
        XCTAssertEqual(cancellations, 1)
    }

    /// 等文件的时候去做了别的：文件照传，不自动粘贴，传好了另外会说。
    func testDoingAnythingElseWhileFilesAreOnTheirWayIsFine() {
        copy.status = Self.files
        XCTAssertTrue(pressPaste())
        hold.noteSent(key(0x24, true))
        XCTAssertFalse(hold.isHeld)
        XCTAssertEqual(cancellations, 0)
        arrive()
        XCTAssertEqual(sent, [])
        XCTAssertEqual(failures, [])
    }

    /// 人后来在那台 Mac 上按过 ⌘C，要粘贴的就是那边的，不能扣住它去等这边的文件。
    func testCopyingThereMeansPastingThat() {
        let copyThere = key(8, true, Self.command)
        copy.status = Self.files
        hold.noteSent(copyThere)
        XCTAssertFalse(pressPaste())
        copy = (2, .blocked(.tooLarge))
        hold.noteSent(key(7, true, Self.command))
        XCTAssertFalse(pressPaste())
        XCTAssertEqual(failures, [])

        // 还没看过是什么：多半是文字，几十毫秒就有结果，等一等没有坏处。
        copy = (3, .pending)
        hold.noteSent(copyThere)
        XCTAssertTrue(pressPaste())
        copy.status = Self.files
        hold.refresh()
        XCTAssertEqual(sent.count, 2, "是文件就不等了")

        copy = (4, Self.files)
        XCTAssertTrue(pressPaste(), "又在这台 Mac 上复制了新的")
    }

    func testEveryFailureSaysSomething() {
        let reasons: [ClipboardEvent.SkipReason?] = [.tooLarge, .concealed, .files, .accessDenied, .timedOut, nil]
        XCTAssertEqual(Set(reasons.map { PasteHold.Failure.blocked($0).notice }).count, reasons.count)
        XCTAssertEqual(PasteHold.Failure.late.notice, "剪贴板还没送到，再按一次 ⌘V")
        XCTAssertFalse(PasteHold.Failure.blocked(.concealed).notice.contains("密码"), "旁边可能有人")
    }
}

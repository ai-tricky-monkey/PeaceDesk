import CoreGraphics
import PeaceDeskCore
import Synchronization
import XCTest
@testable import PeaceDeskHostKit

/// 父进程一侧的全部流程，在假的 Mac 上跑：屏幕、小进程和系统的脾气都是假的。
final class VirtualDisplayKeeperTests: XCTestCase {
    private let mac = FakeMac()

    override func tearDown() {
        XCTAssertEqual(mac.problems, [])
    }

    // MARK: 建屏

    func testShowBringsUpAMainDisplay() async throws {
        let keeper = makeKeeper()
        XCTAssertTrue(keeper.isSupported)
        let id = try await keeper.show(retina)
        XCTAssertEqual(keeper.shown, .init(id: id, request: retina, dynamicRange: .standard))
        XCTAssertEqual(mac.main, id)
        XCTAssertEqual(mac.log.prefix(2), ["唤醒", "启动 101"], "显示器睡着时建不出屏，要先唤醒")
        XCTAssertEqual(mac.origin(of: FakeMac.monitor), .init(id: FakeMac.monitor, x: -1920, y: 0), "实体屏整体平移，相对位置不变")
    }

    func testUnsupportedSystemStartsNothing() async {
        let keeper = makeKeeper(dynamicRanges: nil)
        XCTAssertFalse(keeper.isSupported)
        await assertFails(keeper, retina, .unsupported)
        await keeper.remove()
        XCTAssertEqual(mac.log, [])
    }

    func testDisplayThatNeverComesOnlineIsGivenUp() async {
        mac.script { $0.creation = { _ in .neverOnline } }
        let keeper = makeKeeper(online: .milliseconds(60))
        await assertFails(keeper, retina, .timedOut)
        assertUntouched(keeper)
    }

    func testSilentHelperIsGivenUp() async {
        mac.script { $0.creation = { _ in .silent } }
        let keeper = makeKeeper(online: .milliseconds(60))
        await assertFails(keeper, retina, .timedOut)
        assertUntouched(keeper)
    }

    func testHelperFailureIsPassedOn() async {
        mac.script { $0.creation = { _ in .fails("系统拒绝了这个模式") } }
        let keeper = makeKeeper()
        await assertFails(keeper, retina, .helperFailed("系统拒绝了这个模式"))
        assertUntouched(keeper)
    }

    func testHelperCrashingDuringCreationIsAnError() async {
        mac.script { $0.creation = { _ in .crashes } }
        let keeper = makeKeeper()
        do {
            _ = try await keeper.show(retina)
            XCTFail("应该报错")
        } catch {
            guard case VirtualDisplayError.helperFailed = error else { return XCTFail("\(error)") }
        }
        assertUntouched(keeper)
        XCTAssertEqual(mac.losses, 0, "这块屏从没交出去过，不算丢失")
    }

    /// 刚核对完就死了，还没登记成正在用的，不会有别人来收拾它。
    func testHelperDyingAtTheLastMomentIsAnError() async {
        mac.script { [mac] in $0.reading = { spec, reads in
            if reads == 1 { mac.crashHelper(of: 101) }
            return .matching(spec.request)
        } }
        let keeper = makeKeeper()
        await assertFails(keeper, retina, .helperFailed("小进程意外退出"))
        assertUntouched(keeper)
        XCTAssertEqual(mac.losses, 0)
    }

    func testMissingExecutableIsAnError() async {
        mac.script { $0.cannotLaunch = true }
        let keeper = makeKeeper()
        await assertFails(keeper, retina, .helperFailed("找不到文件"))
        assertUntouched(keeper)
    }

    // MARK: 核对模式

    /// 系统按身份恢复了旧模式（比如 1 倍），换个身份就好。
    func testWrongModeIsRebuiltOnceUnderAnotherIdentity() async throws {
        mac.script { $0.reading = { spec, _ in spec.isSalted ? .matching(spec.request) : .plain(spec.request) } }
        let keeper = makeKeeper()
        let id = try await keeper.show(retina)
        XCTAssertEqual(mac.specs.map(\.isSalted), [false, true])
        XCTAssertEqual(Set(mac.specs.map(\.identity)).count, 2)
        XCTAssertEqual(mac.main, id)
        XCTAssertEqual(mac.livingHelpers, [id])
    }

    /// 每个高清模式旁边都有一个同样大小的 1 倍模式，系统可能停在那上面。直接换过来就行，不用重建。
    func testWrongModeIsSwitchedInPlaceWhenPossible() async throws {
        mac.script {
            $0.reading = { spec, _ in .plain(spec.request) }
            $0.canSelectMode = true
        }
        let keeper = makeKeeper()
        _ = try await keeper.show(retina)
        XCTAssertEqual(mac.specs.map(\.isSalted), [false])
    }

    /// 在镜像里换模式会连累被镜像的实体屏。
    func testMirroredDisplayIsRebuiltWithoutTouchingItsMode() async throws {
        mac.script { $0.reading = { spec, _ in
            var reading = VirtualDisplayReading.matching(spec.request)
            reading.isMirrored = !spec.isSalted
            return reading
        } }
        _ = try await makeKeeper().show(retina)
        XCTAssertEqual(mac.specs.map(\.isSalted), [false, true])
        XCTAssertEqual(mac.modeSelections, 0)
    }

    func testStillWrongAfterTheRebuildIsGivenUp() async throws {
        mac.script { $0.reading = { spec, _ in .plain(spec.request) } }
        let keeper = makeKeeper()
        await assertFails(keeper, retina, .wrongMode(.plain(retina)))
        XCTAssertEqual(mac.specs.count, 2)
        assertUntouched(keeper)
    }

    func testModeMayTakeAMomentToSettle() async throws {
        mac.script { $0.reading = { spec, reads in reads < 5 ? .plain(spec.request) : .matching(spec.request) } }
        _ = try await makeKeeper(settle: .seconds(5)).show(retina)
        XCTAssertEqual(mac.specs.count, 1)
    }

    func testModeRestoredLateIsNoticedToo() async throws {
        mac.script { $0.reading = { spec, reads in reads < 1 || spec.isSalted ? .matching(spec.request) : .plain(spec.request) } }
        _ = try await makeKeeper().show(retina)
        XCTAssertEqual(mac.specs.map(\.isSalted), [false, true])
    }

    func testReadingIsComparedWithTheRequest() throws {
        let right = VirtualDisplayReading.matching(retina)
        XCTAssertTrue(right.matches(retina))
        func changed(_ change: (inout VirtualDisplayReading) -> Void) -> VirtualDisplayReading { var reading = right; change(&reading); return reading }
        XCTAssertTrue(changed { $0.refreshRate = 0 }.matches(retina), "系统有时报 0，表示不知道")
        XCTAssertTrue(changed { $0.refreshRate = 59.94 }.matches(retina))
        XCTAssertFalse(changed { $0.refreshRate = 30 }.matches(retina))
        XCTAssertFalse(changed { $0.width = 1920 }.matches(retina))
        XCTAssertFalse(changed { $0.pixelHeight = 1116 }.matches(retina))
        XCTAssertFalse(changed { $0.isMirrored = true }.matches(retina))
        XCTAssertFalse(right.matches(try VirtualDisplayRequest(width: 1728, height: 1116, scale: 2, refreshRate: .hz120, isHDR: false)))
    }

    // MARK: 120 帧

    /// 系统给不了 120 帧时，60 帧的也比没有强。退过一次就记住，再要一次同样的不用重建。
    func testSettlesForSixtyHertzOnceAndKeepsIt() async throws {
        mac.script { $0.reading = { spec, _ in .sixtyHertz(spec.request) } }
        let keeper = makeKeeper(), id = try await keeper.show(fast)
        XCTAssertEqual(mac.specs.map(\.request.refreshRate), [.hz120, .hz120, .hz60])
        XCTAssertEqual(Set(mac.specs.map(\.request.pixelWidth)), [3_456])
        XCTAssertEqual(mac.main, id)
        XCTAssertEqual(mac.livingHelpers, [id])
        let same = try await keeper.show(fast)
        XCTAssertEqual(same, id)
        XCTAssertEqual(mac.specs.count, 3)
    }

    /// 正退到 60 帧，人走了。那块屏还得按时撤掉：留着的话，菜单栏和窗口都在一块看不见的屏上。
    func testLeavingWhileSettlingForSixtyHertzStillRemovesTheDisplay() async throws {
        mac.script { $0.reading = { spec, _ in .sixtyHertz(spec.request) } }
        let keeper = makeKeeper(settle: .milliseconds(150)), displays = HostVirtualDisplays(keeper: keeper)
        let showing = displays.show(VirtualDisplayWish(shape: .init(width: 1_728, height: 1_116, scale: 2), framesPerSecond: 120, wantsHDR: false))
        try await eventually { !self.mac.specs.isEmpty }
        keeper.removeSoon(after: .milliseconds(100))
        _ = try await showing.value
        try await eventually { keeper.shown == nil }
        await keeper.remove()
        assertUntouched(keeper)
    }

    func testDoesNotSettleForTheWrongSizeOrAMirror() async throws {
        let small = VirtualDisplayReading(width: 1_920, height: 1_080, pixelWidth: 3_840, pixelHeight: 2_160, refreshRate: 60, isMirrored: false)
        var mirrored = VirtualDisplayReading.sixtyHertz(fast)
        mirrored.isMirrored = true
        for wrong in [small, mirrored] {
            let mac = FakeMac(), keeper = makeKeeper(on: mac)
            mac.script { $0.reading = { _, _ in wrong } }
            await assertFails(keeper, fast, .wrongMode(wrong))
            XCTAssertEqual(mac.specs.map(\.request.refreshRate), [.hz120, .hz120])
        }
    }

    // MARK: HDR

    func testHDRTriesTheReferenceDisplayFirst() async throws {
        let keeper = makeKeeper()
        _ = try await keeper.show(hdr)
        XCTAssertEqual(mac.specs.map(\.dynamicRange), [.referenceHDR])
        XCTAssertEqual(keeper.shown?.dynamicRange, .referenceHDR)
    }

    /// 参考屏这个开关没起作用时，HDR 视频照样会被压暗，要照实报告。
    func testReferenceWithoutEffectIsReportedAsToneMapped() async throws {
        mac.script { $0.headroom = { _ in 5 } }
        let keeper = makeKeeper()
        _ = try await keeper.show(hdr)
        XCTAssertEqual(mac.specs.count, 1, "已经是 5 倍档了，不用重建")
        XCTAssertEqual(keeper.shown?.dynamicRange, .toneMappedHDR)
    }

    func testHDRFallsBackTierByTier() async throws {
        mac.script { $0.headroom = { $0.dynamicRange == .toneMappedHDR ? 5 : 1 } }
        let keeper = makeKeeper()
        _ = try await keeper.show(hdr)
        XCTAssertEqual(mac.specs.map(\.dynamicRange), [.referenceHDR, .toneMappedHDR])
        XCTAssertEqual(keeper.shown?.dynamicRange, .toneMappedHDR)
        XCTAssertEqual(mac.livingHelpers.count, 1)
    }

    func testDisplayWithoutHighlightsIsHonestlyNotHDR() async throws {
        mac.script { $0.headroom = { _ in 1 } }
        let keeper = makeKeeper()
        let id = try await keeper.show(hdr)
        XCTAssertEqual(mac.specs.map(\.dynamicRange), [.referenceHDR, .toneMappedHDR, .standard])
        XCTAssertEqual(keeper.shown, .init(id: id, request: hdr, dynamicRange: .standard))
        XCTAssertEqual(mac.livingHelpers, [id])
    }

    /// AppKit 晚一点才列出新屏，这段时间不算“没有高光”。
    func testHeadroomIsJudgedOnlyOnceTheScreenIsListed() async throws {
        let asked = Atomic(0)
        mac.script { $0.headroom = { _ in asked.add(1, ordering: .relaxed).oldValue < 30 ? nil : 10 } }
        let keeper = makeKeeper(settle: .milliseconds(5))
        _ = try await keeper.show(hdr)
        XCTAssertEqual(keeper.shown?.dynamicRange, .referenceHDR)
        XCTAssertEqual(mac.specs.count, 1)
    }

    func testScreenThatIsNeverListedIsNotHDR() async throws {
        mac.script { $0.headroom = { _ in nil } }
        let keeper = makeKeeper(online: .milliseconds(500))
        _ = try await keeper.show(hdr)
        XCTAssertEqual(keeper.shown?.dynamicRange, .standard)
    }

    func testFailedHDRCreationStillGivesADisplay() async throws {
        mac.script { $0.creation = { $0.dynamicRange == .standard ? .works : .fails("系统拒绝了这个模式") } }
        let keeper = makeKeeper()
        _ = try await keeper.show(hdr)
        XCTAssertEqual(keeper.shown?.dynamicRange, .standard)
    }

    func testOldSystemSkipsTheTiersItLacks() async throws {
        let keeper = makeKeeper(dynamicRanges: [.toneMappedHDR, .standard])
        _ = try await keeper.show(hdr)
        XCTAssertEqual(mac.specs.map(\.dynamicRange), [.toneMappedHDR])
    }

    func testSDRRequestNeverAsksForHDR() async throws {
        mac.script { $0.headroom = { _ in XCTFail("SDR 不用量"); return 1 } }
        _ = try await makeKeeper().show(retina)
        XCTAssertEqual(mac.specs.map(\.dynamicRange), [.standard])
    }

    // MARK: 交替

    func testSwitchingBringsUpTheNewDisplayBeforeRemovingTheOld() async throws {
        let keeper = makeKeeper()
        let old = try await keeper.show(retina), new = try await keeper.show(wide)
        XCTAssertNotEqual(old, new)
        XCTAssertFalse(mac.isReverting, "旧小进程一死，系统会撤销它改过的排列，要等它撤完")
        XCTAssertEqual(mac.main, new, "撤完主屏就换走了，要重新设一遍")
        XCTAssertEqual(mac.livingHelpers, [new])
        XCTAssertEqual(mac.screenIDs, [FakeMac.monitor, new])
        let log = mac.log
        XCTAssertLessThan(try XCTUnwrap(log.firstIndex(of: "主屏 \(new)")), try XCTUnwrap(log.firstIndex(of: "杀 \(old)")))
        XCTAssertEqual(mac.losses, 0)
    }

    /// 系统撤屏是异步的，要等它真的消失：它还占着身份，紧接着建同样的屏会被拒绝。
    func testOldDisplayIsReallyGoneAfterwards() async throws {
        mac.script { $0.lingering = .milliseconds(60) }
        let keeper = makeKeeper()
        _ = try await keeper.show(retina)
        let id = try await keeper.show(wide)
        XCTAssertEqual(mac.screenIDs, [FakeMac.monitor, id])
        await keeper.remove()
        assertUntouched(keeper)
    }

    func testMacWithoutAMonitorNeverRunsOutOfScreens() async throws {
        mac.unplug(FakeMac.monitor)
        let keeper = makeKeeper()
        _ = try await keeper.show(retina)
        mac.forgetFewestScreens()
        _ = try await keeper.show(wide)
        // 第一次建出来的模式不对，要重建
        mac.script { $0.reading = { spec, _ in spec.isSalted ? .matching(spec.request) : .plain(spec.request) } }
        _ = try await keeper.show(retina)
        // 建不出来，旧的留着
        mac.script { $0.reading = { spec, _ in .plain(spec.request) } }
        await assertFails(keeper, wide, .wrongMode(.plain(wide)))
        XCTAssertEqual(keeper.shown?.request, retina)
        XCTAssertEqual(mac.main, keeper.shown?.id)
        XCTAssertGreaterThanOrEqual(mac.fewestScreens, 1)
    }

    func testFailedSwitchKeepsTheOldDisplay() async throws {
        let keeper = makeKeeper(online: .milliseconds(500))
        let old = try await keeper.show(retina)
        mac.script { $0.creation = { _ in .neverOnline } }
        await assertFails(keeper, wide, .timedOut)
        XCTAssertEqual(keeper.shown?.id, old)
        XCTAssertEqual(mac.main, old)
        XCTAssertEqual(mac.livingHelpers, [old])
    }

    func testSameRequestReusesTheDisplay() async throws {
        let keeper = makeKeeper()
        let first = try await keeper.show(retina), second = try await keeper.show(retina)
        XCTAssertEqual(first, second)
        XCTAssertEqual(mac.specs.count, 1)
    }

    /// 掉线期间有人动过主屏，重连时要重新设好，不能只看屏还在不在。
    func testReusedDisplayIsMadeMainAgain() async throws {
        let keeper = makeKeeper()
        let id = try await keeper.show(retina)
        mac.makeMain(FakeMac.monitor)
        XCTAssertEqual(mac.main, FakeMac.monitor)
        _ = try await keeper.show(retina)
        XCTAssertEqual(mac.main, id)
        XCTAssertEqual(mac.specs.count, 1)
    }

    /// 掉线期间有人改过它的分辨率，或者插拔别的屏时系统恢复了旧模式，重连时要改回来。
    func testReusedDisplayIsSwitchedBackToItsMode() async throws {
        let keeper = makeKeeper()
        let id = try await keeper.show(retina)
        mac.script {
            $0.reading = { spec, _ in .plain(spec.request) }
            $0.canSelectMode = true
        }
        let same = try await keeper.show(retina)
        XCTAssertEqual(same, id)
        XCTAssertGreaterThan(mac.modeSelections, 0)
        XCTAssertEqual(mac.specs.count, 1)
    }

    func testReusedDisplayStuckInAWrongModeIsRebuilt() async throws {
        let keeper = makeKeeper()
        let old = try await keeper.show(retina)
        mac.script { $0.reading = { spec, _ in spec.isSalted ? .matching(spec.request) : .plain(spec.request) } }
        let new = try await keeper.show(retina)
        XCTAssertNotEqual(old, new)
        XCTAssertEqual(keeper.shown?.id, new)
        XCTAssertEqual(mac.main, new)
        XCTAssertEqual(mac.livingHelpers, [new])
    }

    /// 显示器一睡，屏可能掉线，看着像没了，点亮后过一会儿才回来。误判了就会撤掉好好的屏，没接显示器的 Mac 就一块屏都不剩。
    func testSleepingDisplayIsNotMistakenForAVanishedOne() async throws {
        let keeper = makeKeeper(settle: .seconds(5))
        let id = try await keeper.show(retina)
        mac.unplug(id)
        mac.script { [mac] in $0.wake = { DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(20)) { mac.plugIn(id, at: (1920, 0)) } } }
        let same = try await keeper.show(retina)
        XCTAssertEqual(same, id)
        XCTAssertEqual(mac.main, id)
        XCTAssertEqual(mac.specs.count, 1)
    }

    /// 同一身份同时只能有一块屏。HDR 建不成退回 SDR 时，要的正好就是现在这块，再建一块会被系统拒绝。
    func testFallingBackToTheDisplayAlreadyInUseReusesIt() async throws {
        mac.script { $0.headroom = { _ in 1 } }
        let keeper = makeKeeper()
        let plain = try await keeper.show(retina), withHDR = try await keeper.show(hdr)
        XCTAssertEqual(plain, withHDR)
        XCTAssertEqual(keeper.shown, .init(id: plain, request: hdr, dynamicRange: .standard))
        XCTAssertEqual(mac.main, plain)
        XCTAssertEqual(mac.livingHelpers, [plain])
        mac.makeMain(FakeMac.monitor)
        let plainAgain = try await keeper.show(retina)
        XCTAssertEqual(plainAgain, plain)
        XCTAssertEqual(mac.main, plain)
        XCTAssertEqual(keeper.shown?.request, retina)
        XCTAssertEqual(mac.specs.map(\.dynamicRange), [.standard, .referenceHDR, .toneMappedHDR])
    }

    func testVanishedDisplayIsRebuilt() async throws {
        let keeper = makeKeeper()
        let first = try await keeper.show(retina)
        mac.unplug(first)
        let second = try await keeper.show(retina)
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(mac.main, second)
        XCTAssertEqual(mac.livingHelpers, [second])
    }

    // MARK: 主屏

    /// 屏刚出现或消失时，系统会拒绝改排列，过一会儿就好。
    func testArrangingIsRetried() async throws {
        mac.script { $0.arrangementRefusals = 3 }
        let id = try await makeKeeper().show(retina)
        XCTAssertEqual(mac.main, id)
    }

    /// 屏刚上线，系统可能晚一步才套用它记得的排列，把主屏又还给显示器。
    func testMainTakenBackRightAfterCreationIsClaimedAgain() async throws {
        mac.script { $0.takesMainBack = 2 }
        let id = try await makeKeeper().show(retina)
        XCTAssertEqual(mac.main, id)
    }

    func testDisplayThatCannotBecomeMainIsGivenUp() async {
        mac.script { $0.arrangementRefusals = .max }
        let keeper = makeKeeper(online: .milliseconds(500))
        await assertFails(keeper, retina, .notMain)
        assertUntouched(keeper)
    }

    /// 给镜像中的屏设位置会把它拆出镜像。
    func testMirroredMonitorsAreLeftAlone() async throws {
        mac.plugIn(2, at: (0, 0), mirroring: true)
        let id = try await makeKeeper().show(retina)
        XCTAssertEqual(mac.main, id)
        XCTAssertEqual(mac.arrangedIDs, [FakeMac.monitor, id])
    }

    // MARK: 撤屏

    func testRemoveGivesTheOriginalMainBack() async throws {
        mac.plugIn(2, at: (1920, 300))
        let keeper = makeKeeper(settle: .seconds(5))
        _ = try await keeper.show(retina)
        _ = try await keeper.show(wide)
        await keeper.remove()
        assertUntouched(keeper)
        XCTAssertEqual(mac.origin(of: 2), .init(id: 2, x: 1920, y: 300))
        XCTAssertEqual(mac.repairs, 0, "系统自己恢复了，就不用再动")
        XCTAssertEqual(mac.losses, 0)
    }

    func testMainIsRepairedWhenTheSystemForgetsIt() async throws {
        mac.plugIn(2, at: (1920, 300))
        mac.script { $0.forgetsArrangement = true }
        let keeper = makeKeeper()
        _ = try await keeper.show(retina)
        await keeper.remove()
        assertUntouched(keeper)
        XCTAssertEqual(mac.origin(of: 2), .init(id: 2, x: 1920, y: 300))
        XCTAssertGreaterThan(mac.repairs, 0)
    }

    /// 显示器睡着时可能掉线，别的屏临时当了主屏。要等点亮以后再记，不然撤屏时会把主屏“修”错。
    func testOriginalMainIsNotedAfterWaking() async throws {
        mac.plugIn(2, at: (1920, 0))
        mac.unplug(FakeMac.monitor)
        XCTAssertEqual(mac.main, 2)
        mac.script { [mac] in $0.wake = { mac.restoreSession() } }
        let keeper = makeKeeper(settle: .seconds(5))
        _ = try await keeper.show(retina)
        await keeper.remove()
        assertUntouched(keeper)
        XCTAssertEqual(mac.repairs, 0)
    }

    /// 刚点亮时主显示器可能还没连上，记下的主屏就是错的。它回来以后要听系统的，不能照着错的去“修”。
    func testMonitorThatReconnectsLateStaysMain() async throws {
        mac.plugIn(2, at: (1920, 0))
        mac.unplug(FakeMac.monitor)
        let keeper = makeKeeper()
        _ = try await keeper.show(retina)
        mac.plugIn(FakeMac.monitor, at: (-1920, 0))
        await keeper.remove()
        XCTAssertEqual(mac.main, FakeMac.monitor)
        XCTAssertEqual(mac.repairs, 0)
    }

    /// 每次从头建都重新记，不然会照上一回的样子把主屏“修”错。
    func testOriginalMainIsNotedAfreshEachTime() async throws {
        mac.plugIn(2, at: (1920, 0))
        let keeper = makeKeeper(settle: .seconds(5))
        _ = try await keeper.show(retina)
        await keeper.remove()
        mac.makeMain(2)
        _ = try await keeper.show(retina)
        await keeper.remove()
        XCTAssertEqual(mac.main, 2)
        XCTAssertEqual(mac.repairs, 0)
    }

    func testUnpluggedMonitorIsNotWaitedFor() async throws {
        mac.plugIn(2, at: (1920, 0))
        let keeper = makeKeeper()
        _ = try await keeper.show(retina)
        mac.unplug(FakeMac.monitor)
        await keeper.remove()
        XCTAssertEqual(mac.main, 2)
        XCTAssertEqual(mac.repairs, 0)
    }

    func testRemovingNothingTouchesNothing() async {
        let keeper = makeKeeper()
        await keeper.remove()
        XCTAssertEqual(mac.log, [])
    }

    func testReleasingTheKeeperRemovesTheDisplay() async throws {
        var keeper: VirtualDisplayKeeper? = makeKeeper()
        _ = try await keeper?.show(retina)
        XCTAssertEqual(mac.livingHelpers.count, 1)
        keeper = nil
        try await eventually { self.mac.livingHelpers.isEmpty }
    }

    // MARK: 意外退出

    func testLosingTheDisplayIsReportedAfterMainIsRestored() async throws {
        let keeper = makeKeeper()
        let id = try await keeper.show(retina)
        mac.crashHelper(of: id)
        try await eventually { self.mac.losses == 1 }
        assertUntouched(keeper)
        let again = try await keeper.show(retina)
        XCTAssertEqual(mac.main, again)
        XCTAssertEqual(mac.losses, 1)
    }

    /// 旧屏在换新屏的途中丢了：新屏照样交出去，就不用再报丢失。
    func testLosingTheOldDisplayWhileSwitchingIsNotALoss() async throws {
        let keeper = makeKeeper()
        let old = try await keeper.show(retina)
        mac.script { [mac, wide] in $0.reading = { spec, reads in
            if spec.request == wide, reads == 0 { mac.crashHelper(of: old) }
            return .matching(spec.request)
        } }
        let new = try await keeper.show(wide)
        // 再要一次同样的，等前面排着队的都办完
        let same = try await keeper.show(wide)
        XCTAssertEqual(same, new)
        XCTAssertEqual(mac.main, new)
        XCTAssertEqual(mac.losses, 0)
    }

    // MARK: 宽限

    func testDisplaySurvivesTheGracePeriodThenGoes() async throws {
        let keeper = makeKeeper()
        _ = try await keeper.show(retina)
        keeper.removeSoon(after: .milliseconds(200))
        XCTAssertNotNil(keeper.shown)
        try await eventually { keeper.shown == nil }
        await keeper.remove()
        assertUntouched(keeper)
        XCTAssertEqual(mac.losses, 0)
    }

    /// 坐在那台 Mac 前的人要用了，已经说好留一分钟的也不留了。
    func testTheDesktopIsGivenBackAtOnce() async throws {
        let keeper = makeKeeper(), displays = HostVirtualDisplays(keeper: keeper)
        _ = try await keeper.show(retina)
        displays.removeSoon()
        displays.removeAtOnce()
        try await eventually { keeper.shown == nil }
        await keeper.remove()
        assertUntouched(keeper)
    }

    func testReconnectingInTimeKeepsTheDisplay() async throws {
        let keeper = makeKeeper()
        let id = try await keeper.show(retina)
        keeper.removeSoon(after: .milliseconds(200))
        let same = try await keeper.show(retina)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(same, id)
        XCTAssertEqual(keeper.shown?.id, id)
        XCTAssertEqual(mac.livingHelpers, [id])
    }

    func testLatestGracePeriodWins() async throws {
        let keeper = makeKeeper()
        _ = try await keeper.show(retina)
        keeper.removeSoon(after: .milliseconds(200))
        keeper.removeSoon(after: .seconds(60))
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNotNil(keeper.shown)
    }

    /// 没接显示器的 Mac 上，撤掉它就一块屏都没有了。
    func testLastScreenOutlivesTheGracePeriod() async throws {
        mac.unplug(FakeMac.monitor)
        let keeper = makeKeeper()
        let id = try await keeper.show(retina)
        keeper.removeSoon(after: .milliseconds(5))
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(keeper.shown?.id, id)
        mac.plugIn(2, at: (1728, 0))
        try await eventually { keeper.shown == nil }
        await keeper.remove()
        XCTAssertEqual(mac.main, 2)
    }

    // MARK: 打断

    func testRemoveInterruptsAShowInProgress() async throws {
        mac.script { $0.creation = { _ in .neverOnline } }
        let keeper = makeKeeper(online: .seconds(30))
        let showing = Task { [retina] in try await keeper.show(retina) }
        try await eventually { !self.mac.specs.isEmpty }
        await keeper.remove()
        await assertCancelled(showing)
        assertUntouched(keeper)
    }

    /// 现成的屏不用等就能交出去，可是它马上要被撤掉了。
    func testShowOvertakenWhileWakingHandsOutNothing() async throws {
        let keeper = makeKeeper()
        _ = try await keeper.show(retina)
        let isWaking = Atomic(false)
        mac.script { $0.wake = {
            isWaking.store(true, ordering: .relaxed)
            while !Task.isCancelled { usleep(1_000) }
        } }
        let showing = Task { [retina] in try await keeper.show(retina) }
        try await eventually { isWaking.load(ordering: .relaxed) }
        await keeper.remove()
        await assertCancelled(showing)
        assertUntouched(keeper)
    }

    func testCancellingTheCallerInterruptsTheShow() async throws {
        mac.script { $0.creation = { _ in .neverOnline } }
        let keeper = makeKeeper(online: .seconds(30))
        let showing = Task { [retina] in try await keeper.show(retina) }
        try await eventually { !self.mac.specs.isEmpty }
        showing.cancel()
        await assertCancelled(showing)
        assertUntouched(keeper)
    }

    /// 已经当上主屏才被打断，也要收拾到底。
    func testCancellingLateStillCleansUp() async throws {
        let isMain = Atomic(false)
        mac.script { $0.reading = { spec, reads in
            guard reads > 0 else { return .matching(spec.request) }
            isMain.store(true, ordering: .relaxed)
            return .plain(spec.request)
        } }
        let keeper = makeKeeper(settle: .seconds(30))
        let showing = Task { [retina] in try await keeper.show(retina) }
        try await eventually { isMain.load(ordering: .relaxed) }
        showing.cancel()
        await assertCancelled(showing)
        assertUntouched(keeper)
    }

    func testNewerShowReplacesTheOneInProgress() async throws {
        mac.script { [retina] in $0.creation = { $0.request == retina ? .neverOnline : .works } }
        let keeper = makeKeeper(online: .seconds(30))
        let showing = Task { [retina] in try await keeper.show(retina) }
        try await eventually { !self.mac.specs.isEmpty }
        let id = try await keeper.show(wide)
        await assertCancelled(showing)
        XCTAssertEqual(keeper.shown?.request, wide)
        XCTAssertEqual(mac.main, id)
        XCTAssertEqual(mac.livingHelpers, [id])
    }

    // MARK: 工具

    private let retina = try! VirtualDisplayRequest(width: 1728, height: 1116, scale: 2, refreshRate: .hz60, isHDR: false)
    private let wide = try! VirtualDisplayRequest(width: 2560, height: 1080, scale: 1, refreshRate: .hz60, isHDR: false)
    private let hdr = try! VirtualDisplayRequest(width: 1728, height: 1116, scale: 2, refreshRate: .hz60, isHDR: true)
    private let fast = try! VirtualDisplayRequest(width: 1728, height: 1116, scale: 2, refreshRate: .hz120, isHDR: false)

    private func makeKeeper(
        on other: FakeMac? = nil,
        dynamicRanges: [VirtualDisplayDynamicRange]? = [.referenceHDR, .toneMappedHDR, .standard], online: Duration = .seconds(10), settle: Duration = .milliseconds(40)
    ) -> VirtualDisplayKeeper {
        let mac = other ?? mac
        return VirtualDisplayKeeper(
            dynamicRanges: dynamicRanges, desktop: mac.desktop,
            timing: .init(online: online, settle: settle, retry: .milliseconds(3), poll: .milliseconds(1), steadyLooks: 5, recheck: .milliseconds(5)),
            launch: { [mac] in try mac.launchHelper($0) }, wake: { [mac] in mac.wake() }, onLost: { [mac] in mac.noteLoss() })
    }

    private func assertFails(_ keeper: VirtualDisplayKeeper, _ request: VirtualDisplayRequest, _ expected: VirtualDisplayError, line: UInt = #line) async {
        do {
            _ = try await keeper.show(request)
            XCTFail("应该报错", line: line)
        } catch {
            XCTAssertEqual(error as? VirtualDisplayError, expected, line: line)
        }
    }

    private func assertCancelled(_ showing: Task<CGDirectDisplayID, any Error>, line: UInt = #line) async {
        do {
            _ = try await showing.value
            XCTFail("应该被取消", line: line)
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)", line: line)
        }
    }

    /// 和从没建过虚拟屏一样。
    private func assertUntouched(_ keeper: VirtualDisplayKeeper, line: UInt = #line) {
        XCTAssertNil(keeper.shown, line: line)
        XCTAssertEqual(mac.livingHelpers, [], line: line)
        XCTAssertEqual(mac.main, FakeMac.monitor, line: line)
        XCTAssertTrue(mac.screenIDs.allSatisfy { $0 < 100 }, "\(mac.screenIDs)", line: line)
        XCTAssertFalse(mac.isReverting, "系统还没恢复完就交差，紧接着建的屏会丢掉主屏", line: line)
    }

    private func eventually(line: UInt = #line, _ isTrue: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !isTrue() {
            guard .now < deadline else { return XCTFail("等不到", line: line) }
            try await Task.sleep(for: .milliseconds(1))
        }
    }
}

/// 人另外加的屏，也在这台假的 Mac 上：扩展桌面，不当主屏，不挪别的屏，撤掉就一点不剩。
final class AddedScreensTests: XCTestCase {
    private let mac = FakeMac(), told = Told()
    private let first = AddedScreen(slot: 1, shape: .init(width: 1728, height: 1116, scale: 2)), second = AddedScreen(slot: 2, shape: .init(width: 1728, height: 1116, scale: 2))

    /// 说过的话。
    private final class Told: Sendable {
        private let states = Mutex<[[AddedScreenState]]>([])
        func note(_ now: [AddedScreenState]) { states.withLock { $0.append(now) } }
        var last: [AddedScreenState]? { states.withLock(\.last) }
        var count: Int { states.withLock(\.count) }
    }

    override func tearDown() {
        XCTAssertEqual(mac.problems, [])
    }

    // MARK: 加

    func testAddedScreenExtendsTheDesktop() async throws {
        let (added, keeper) = make()
        show([first], on: added)
        XCTAssertEqual(told.last, [], "还在建，先不说")
        try await eventually { self.told.last == [.init(slot: 1, display: 101)] }
        XCTAssertEqual(mac.log, ["唤醒", "启动 101"], "显示器睡着时建不出屏，要先唤醒")
        XCTAssertEqual(mac.specs.map(\.request), [try VirtualDisplayRequest(width: 1728, height: 1116, scale: 2, refreshRate: .hz60, isHDR: false)])
        XCTAssertEqual(mac.main, FakeMac.monitor)
        XCTAssertEqual(mac.origin(of: 101), .init(id: 101, x: 1920, y: 0))
        XCTAssertEqual(mac.arrangedIDs, [], "系统放得好好的，就不去动")
        XCTAssertNil(keeper.shown)
    }

    /// 三块一样大，也要各是各的，不然系统只让建一块。
    func testTwoCanBeAddedNextToTheMainOne() async throws {
        let (added, keeper) = make()
        let main = try await keeper.show(retina)
        show([first, second], on: added)
        try await eventually { self.told.last == [.init(slot: 1, display: 102), .init(slot: 2, display: 103)] }
        XCTAssertEqual(Set(mac.specs.map(\.identity)).count, 3)
        XCTAssertEqual(mac.main, main)
        XCTAssertEqual(mac.origin(of: FakeMac.monitor), .init(id: FakeMac.monitor, x: -1920, y: 0))
        XCTAssertEqual(mac.livingHelpers, [101, 102, 103])

        show([], on: added)
        XCTAssertEqual(told.last, [])
        XCTAssertEqual(mac.livingHelpers, [main], "不用等，马上就撤")
        await finish(keeper)
        XCTAssertEqual(mac.screenIDs, [FakeMac.monitor, main])
        XCTAssertEqual(mac.main, main)
    }

    func testOnlyTheDifferenceIsCarriedOut() async throws {
        let (added, keeper) = make()
        show([first], on: added)
        try await eventually { self.told.last?.count == 1 }
        show([first], on: added)
        XCTAssertEqual(told.last, [.init(slot: 1, display: 101)], "重新连上的也要知道有哪几块")
        show([second, first], on: added)
        try await eventually { self.told.last?.count == 2 }
        show([second], on: added)
        XCTAssertEqual(told.last, [.init(slot: 2, display: 102)])
        XCTAssertEqual(mac.livingHelpers, [102])
        await finish(keeper)
        XCTAssertEqual(mac.specs.count, 2)
        XCTAssertEqual(mac.screenIDs, [FakeMac.monitor, 102])

        // 换了一台主控端，屏的大小不一样了。
        show([AddedScreen(slot: 2, shape: .init(width: 2560, height: 1080, scale: 1))], on: added)
        try await eventually { self.told.last == [.init(slot: 2, display: 103)] }
        XCTAssertEqual(mac.livingHelpers, [103])
    }

    // MARK: 不碰别的屏

    /// 系统按记得的排列让新来的当了主屏。
    func testMainScreenStaysWhereItIs() async throws {
        mac.script { [mac] in $0.reading = { spec, reads in
            if reads == 0 { mac.makeMain(101) }
            return .matching(spec.request)
        } }
        let (added, keeper) = make()
        show([first], on: added)
        try await eventually { self.told.last == [.init(slot: 1, display: 101)] }
        XCTAssertEqual(mac.main, FakeMac.monitor)
        XCTAssertEqual(mac.origin(of: 101), .init(id: 101, x: 1920, y: 0), "还在主屏右边，没叠在一起")
        XCTAssertEqual(mac.repairs, 0, "由它自己的小进程来改，它一死系统就恢复原样")
        show([], on: added)
        await finish(keeper)
        XCTAssertEqual(mac.main, FakeMac.monitor)
        XCTAssertEqual(mac.screenIDs, [FakeMac.monitor])
    }

    func testOtherScreensStayWhereTheyAre() async throws {
        mac.plugIn(2, at: (1920, 300))
        mac.script { [mac] in
            $0.arrangementRefusals = 2
            $0.reading = { spec, reads in
                if reads == 0 { mac.unplug(2); mac.plugIn(2, at: (-1920, 0)) }
                return .matching(spec.request)
            }
        }
        let (added, _) = make()
        show([first], on: added)
        try await eventually { self.told.last == [.init(slot: 1, display: 101)] }
        XCTAssertEqual(mac.origin(of: 2), .init(id: 2, x: 1920, y: 300))
        XCTAssertEqual(mac.main, FakeMac.monitor)
    }

    /// 放不回去的话，别的屏差一点还能用，主屏换了人不行。
    func testScreenThatInsistsOnBeingMainIsGivenUp() async throws {
        mac.script { [mac] in
            $0.arrangementRefusals = .max
            $0.reading = { spec, reads in
                if reads == 0 { mac.makeMain(101) }
                return .matching(spec.request)
            }
        }
        let (added, keeper) = make(online: .milliseconds(200))
        show([first], on: added)
        try await eventually { self.told.last == [.init(slot: 1, display: nil)] }
        await finish(keeper)
        assertNothingLeft()
    }

    func testMisplacedNeighbourIsNoReasonToGiveUp() async throws {
        mac.plugIn(2, at: (1920, 300))
        mac.script { [mac] in
            $0.arrangementRefusals = .max
            $0.reading = { spec, reads in
                if reads == 0 { mac.unplug(2); mac.plugIn(2, at: (-1920, 0)) }
                return .matching(spec.request)
            }
        }
        let (added, _) = make(online: .milliseconds(200))
        show([first], on: added)
        try await eventually { self.told.last == [.init(slot: 1, display: 101)] }
    }

    /// 正好这时插上一台显示器，记下的排列就不作数了，听系统的。
    func testMonitorPluggedInMeanwhileIsLeftToTheSystem() async throws {
        mac.script { [mac] in $0.reading = { spec, reads in
            if reads == 0 { mac.plugIn(2, at: (-1920, 0)) }
            return .matching(spec.request)
        } }
        let (added, _) = make()
        show([first], on: added)
        try await eventually { self.told.last == [.init(slot: 1, display: 101)] }
        XCTAssertEqual(mac.arrangedIDs, [])
        XCTAssertEqual(mac.origin(of: 2), .init(id: 2, x: -1920, y: 0))
    }

    // MARK: 和当主屏的那块

    /// 加的那块一撤，系统会把两边改过的排列都撤销，主屏就换走了。
    func testMainVirtualScreenGetsItsPlaceBack() async throws {
        mac.script { [mac] in $0.reading = { spec, reads in
            if spec.slot != nil, reads == 0 { mac.makeMain(102) }
            return .matching(spec.request)
        } }
        let (added, keeper) = make()
        let main = try await keeper.show(retina)
        show([first], on: added)
        try await eventually { self.told.last == [.init(slot: 1, display: 102)] }
        XCTAssertEqual(mac.main, main)
        show([], on: added)
        await finish(keeper)
        XCTAssertFalse(mac.isReverting, "系统撤销完了才算完")
        XCTAssertEqual(mac.main, main)
        XCTAssertEqual(mac.screenIDs, [FakeMac.monitor, main])
        XCTAssertEqual(mac.repairs, 0, "也由它自己的小进程来改")
        await keeper.remove()
        assertNothingLeft()
    }

    func testOriginalMainComesBackNextToAnAddedScreen() async throws {
        for (forgetsArrangement, isAddedFirst) in [(false, false), (true, false), (false, true), (true, true)] {
            let mac = FakeMac(), told = Told(), name = "\(forgetsArrangement) \(isAddedFirst)"
            mac.script { $0.forgetsArrangement = forgetsArrangement }
            let keeper = makeKeeper(mac), added = AddedScreens(keeper: keeper)
            if !isAddedFirst { _ = try await keeper.show(retina) }
            added.show([first]) { told.note($0) }
            try await eventually { told.last?.count == 1 }
            if isAddedFirst { _ = try await keeper.show(retina) }
            await keeper.remove()
            let id = try XCTUnwrap(told.last?.first?.display)
            XCTAssertEqual(mac.main, FakeMac.monitor, name)
            XCTAssertEqual(mac.screenIDs, [FakeMac.monitor, id], name)
            XCTAssertNotEqual(mac.origin(of: id)?.x, 0, name)
            XCTAssertEqual(mac.problems, [], name)
        }
    }

    /// 撤掉一块以后，系统照它记得的另一种排列换了主屏。
    func testTheMainScreenIsKeptWhenAnAddedOneLeaves() async throws {
        mac.plugIn(2, at: (1920, 300))
        mac.script { [mac] in $0.reading = { spec, reads in
            if reads == 0 { mac.makeMain(101) }
            return .matching(spec.request)
        } }
        let (added, keeper) = make()
        show([first], on: added)
        try await eventually { self.told.last == [.init(slot: 1, display: 101)] }
        // 系统记得的是第二块当主屏，眼前的不是。
        mac.makeMain(2)
        XCTAssertTrue(mac.desktop.arrange([.init(id: FakeMac.monitor, x: 0, y: 0), .init(id: 2, x: 1920, y: 300), .init(id: 101, x: 3840, y: 0)]))
        show([], on: added)
        await finish(keeper)
        XCTAssertFalse(mac.isReverting)
        XCTAssertEqual(mac.main, FakeMac.monitor)
        XCTAssertEqual(mac.origin(of: 2), .init(id: 2, x: 1920, y: 300))
    }

    /// 加的这块跟着会话走，马上也要撤，不能靠它留住画面。
    func testMainVirtualScreenDoesNotCountOnAnAddedOne() async throws {
        mac.unplug(FakeMac.monitor)
        let (added, keeper) = make()
        let main = try await keeper.show(retina)
        show([first], on: added)
        try await eventually { self.told.last?.count == 1 }
        keeper.removeSoon(after: .milliseconds(5))
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(keeper.shown?.id, main)
    }

    // MARK: 建不成

    /// 系统按身份恢复了旧模式，换个身份就好。它也可能晚一步才恢复。
    func testWrongModeIsRebuiltOnceUnderAnotherIdentity() async throws {
        for isLate in [false, true] {
            let mac = FakeMac(), told = Told()
            mac.script { $0.reading = { spec, reads in spec.isSalted || isLate && reads < 1 ? .matching(spec.request) : .plain(spec.request) } }
            let keeper = makeKeeper(mac), added = AddedScreens(keeper: keeper)
            added.show([first]) { told.note($0) }
            try await eventually { told.last?.count == 1 }
            XCTAssertEqual(told.last, [.init(slot: 1, display: 102)], "\(isLate)")
            XCTAssertEqual(mac.specs.map(\.isSalted), [false, true], "\(isLate)")
            XCTAssertEqual(mac.specs.map(\.slot), [1, 1])
            await finish(keeper)
            XCTAssertEqual(mac.screenIDs, [FakeMac.monitor, 102], "\(isLate)")
        }
    }

    func testFailuresAreReportedAndLeaveNothing() async throws {
        let failures: [(@Sendable (inout FakeMac.Script) -> Void, String)] = [
            ({ $0.creation = { _ in .fails("系统拒绝了这个模式") } }, "拒绝"), ({ $0.creation = { _ in .crashes } }, "崩溃"), ({ $0.creation = { _ in .neverOnline } }, "不上线"),
            ({ $0.cannotLaunch = true }, "启动不了"), ({ $0.reading = { spec, _ in .plain(spec.request) } }, "模式一直不对"),
        ]
        for (fail, name) in failures {
            let mac = FakeMac(), told = Told()
            mac.script(fail)
            let keeper = makeKeeper(mac, online: .milliseconds(60)), added = AddedScreens(keeper: keeper)
            added.show([first]) { told.note($0) }
            try await eventually { told.last == [.init(slot: 1, display: nil)] }
            await finish(keeper)
            XCTAssertEqual(mac.livingHelpers, [], name)
            XCTAssertEqual(mac.screenIDs, [FakeMac.monitor], name)
            XCTAssertEqual(mac.main, FakeMac.monitor, name)
        }
    }

    /// 名单来自网络。
    func testNonsenseIsIgnored() async throws {
        let (added, keeper) = make(), silly = VirtualDisplayShape(width: .max, height: -1, scale: 0)
        show([.init(slot: 0, shape: first.shape), .init(slot: .max, shape: first.shape), .init(slot: 3, shape: first.shape), .init(slot: 1, shape: silly), first, second], on: added)
        try await eventually { self.told.last == [.init(slot: 1, display: nil), .init(slot: 2, display: 101)] }
        await finish(keeper)
        XCTAssertEqual(mac.livingHelpers, [101])
    }

    // MARK: 撤和丢

    /// 没了就是没了，等人再要，免得建了又没、没了又建。
    func testLostScreenIsReportedAndNotRebuilt() async throws {
        let (added, keeper) = make()
        show([first], on: added)
        try await eventually { self.told.last?.first?.display != nil }
        mac.crashHelper(of: 101)
        XCTAssertEqual(told.last, [.init(slot: 1, display: nil)])
        show([first], on: added)
        await finish(keeper)
        XCTAssertEqual(told.last, [.init(slot: 1, display: nil)])
        assertNothingLeft()
        XCTAssertEqual(mac.specs.count, 1)

        show([], on: added)
        XCTAssertEqual(told.last, [])
        show([first], on: added)
        try await eventually { self.told.last == [.init(slot: 1, display: 102)] }
    }

    func testUnwantedWhileBeingMade() async throws {
        mac.script { $0.creation = { _ in .neverOnline } }
        let (added, keeper) = make(online: .seconds(30))
        show([first, second], on: added)
        try await eventually { !self.mac.specs.isEmpty }
        show([], on: added)
        XCTAssertEqual(mac.livingHelpers, [], "不等它建完")
        await finish(keeper)
        XCTAssertEqual(mac.specs.count, 1, "排在后面的那块也不用建了")
        XCTAssertEqual(told.last, [])
        assertNothingLeft()

        mac.script { $0.creation = { _ in .works } }
        show([first], on: added)
        try await eventually { self.told.last == [.init(slot: 1, display: 102)] }
    }

    func testReleasingRemovesThem() async throws {
        var added: AddedScreens? = AddedScreens(keeper: makeKeeper(mac))
        added?.show([first]) { [told] in told.note($0) }
        try await eventually { self.told.last?.count == 1 }
        added = nil
        try await eventually { self.mac.livingHelpers.isEmpty }
    }

    // MARK: 工具

    private let retina = try! VirtualDisplayRequest(width: 1728, height: 1116, scale: 2, refreshRate: .hz60, isHDR: false)

    private func makeKeeper(_ mac: FakeMac, online: Duration = .seconds(10)) -> VirtualDisplayKeeper {
        VirtualDisplayKeeper(
            dynamicRanges: [.standard], desktop: mac.desktop,
            timing: .init(online: online, settle: .milliseconds(40), retry: .milliseconds(3), poll: .milliseconds(1), steadyLooks: 5, recheck: .milliseconds(5)),
            launch: { try mac.launchHelper($0) }, wake: { mac.wake() }, onLost: { mac.noteLoss() })
    }

    private func make(online: Duration = .seconds(10)) -> (added: AddedScreens, keeper: VirtualDisplayKeeper) {
        let keeper = makeKeeper(mac, online: online)
        return (AddedScreens(keeper: keeper), keeper)
    }

    private func show(_ screens: [AddedScreen], on added: AddedScreens) { added.show(screens) { [told] in told.note($0) } }

    /// 等排着队的都办完。
    private func finish(_ keeper: VirtualDisplayKeeper) async {
        await withCheckedContinuation { isDone in keeper.inTurn { isDone.resume() } }
    }

    private func assertNothingLeft(line: UInt = #line) {
        XCTAssertEqual(mac.livingHelpers, [], line: line)
        XCTAssertEqual(mac.screenIDs, [FakeMac.monitor], line: line)
        XCTAssertEqual(mac.main, FakeMac.monitor, line: line)
    }

    private func eventually(line: UInt = #line, _ isTrue: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !isTrue() {
            guard .now < deadline else { return XCTFail("等不到", line: line) }
            try await Task.sleep(for: .milliseconds(1))
        }
    }
}

private extension VirtualDisplayReading {
    static func matching(_ request: VirtualDisplayRequest) -> Self {
        .init(width: request.width, height: request.height, pixelWidth: request.pixelWidth, pixelHeight: request.pixelHeight, refreshRate: Double(request.refreshRate.rawValue), isMirrored: false)
    }

    /// 尺寸都对，只是最多 60 帧。
    static func sixtyHertz(_ request: VirtualDisplayRequest) -> Self {
        .init(width: request.width, height: request.height, pixelWidth: request.pixelWidth, pixelHeight: request.pixelHeight, refreshRate: 60, isMirrored: false)
    }

    /// 尺寸对，但只有 1 倍，画面发糊；本来就是 1 倍的则是刷新率不对。
    static func plain(_ request: VirtualDisplayRequest) -> Self {
        .init(width: request.width, height: request.height, pixelWidth: request.width, pixelHeight: request.height, refreshRate: request.scale == 1 ? 30 : Double(request.refreshRate.rawValue), isMirrored: false)
    }
}

/// 假的 Mac。一开始只接着一台 1920×1080 的显示器，编号 1；虚拟屏从 101 开始编号，每个小进程一块。
///
/// 主屏总是放在原点的那块。小进程死后，它的屏过一会儿才消失；它改过排列的话，系统还要再晚一点才恢复成会话里记着的排列。
/// 晚多少按桌面又被看过几次算，不按时间算，机器再忙结果也一样。
private final class FakeMac: Sendable {
    enum Creation: Sendable { case works, neverOnline, silent, crashes, fails(String) }

    struct Script: Sendable {
        var creation: @Sendable (VirtualDisplaySpec) -> Creation = { _ in .works }
        /// 第二个参数是这块屏之前被读过几次。
        var reading: @Sendable (VirtualDisplaySpec, Int) -> VirtualDisplayReading = { spec, _ in .matching(spec.request) }
        var headroom: @Sendable (VirtualDisplaySpec) -> Double? = { $0.dynamicRange == .referenceHDR ? 10 : 5 }
        var wake: @Sendable () -> Void = {}
        var canSelectMode = false
        var arrangementRefusals = 0
        /// 小进程死后，它的屏过多久才消失。
        var lingering = DispatchTimeInterval.milliseconds(3)
        /// 虚拟屏当上主屏后，系统还会把主屏还给显示器几次。
        var takesMainBack = 0
        /// 小进程死后系统没有恢复原来的排列。
        var forgetsArrangement = false
        var cannotLaunch = false
    }

    struct Screen { var id: CGDirectDisplayID, x: Int32, y: Int32, width: Int32, isMirroring = false }

    struct Helper {
        var spec: VirtualDisplaySpec?
        var reads = 0, hasSelectedMode = false
        var isAlive = true
        var hasArranged = false
        var onEvent: @Sendable (VirtualDisplayChildEvent) -> Void
    }

    private struct State {
        var script = Script()
        var screens = [Screen(id: monitor, x: 0, y: 0, width: 1920)]
        var session = [Screen(id: monitor, x: 0, y: 0, width: 1920)]
        var helpers: [CGDirectDisplayID: Helper] = [:]
        var specs: [VirtualDisplaySpec] = []
        var fewestScreens = 1
        var log: [String] = [], problems: [String] = []
        var arrangedIDs: Set<CGDirectDisplayID> = []
        /// 死掉的小进程里排列还没撤销的，和它的屏消失后桌面被看过几次。
        var reverting: [CGDirectDisplayID: Int] = [:]
        var repairs = 0, losses = 0, modeSelections = 0

        var main: CGDirectDisplayID? { screens.first { $0.x == 0 && $0.y == 0 && !$0.isMirroring }?.id }

        mutating func change(_ change: (inout [Screen]) -> Void) {
            let before = main
            change(&screens)
            // 主屏没了，系统会另选一块放到原点。
            if main == nil, let next = screens.last(where: { !$0.isMirroring }) {
                for index in screens.indices { (screens[index].x, screens[index].y) = (screens[index].x - next.x, screens[index].y - next.y) }
            }
            fewestScreens = min(fewestScreens, screens.count)
            if let main, main != before { log.append("主屏 \(main)") }
        }

        mutating func look() -> [VirtualDisplayDesktop.Screen] {
            let main = main, seen = screens.map { VirtualDisplayDesktop.Screen(id: $0.id, x: $0.x, y: $0.y, isMain: $0.id == main, isMirroring: $0.isMirroring, isAdded: helpers[$0.id]?.spec?.slot != nil) }
            for (id, looks) in reverting where !screens.contains(where: { $0.id == id }) {
                reverting[id] = looks < 2 ? looks + 1 : nil
                if looks == 2 { restoreArrangement() }
            }
            if script.takesMainBack > 0, let main, main > 100 {
                script.takesMainBack -= 1
                makeMain(FakeMac.monitor)
            }
            return seen
        }

        /// 会话里没记着的（虚拟屏）往右边排。
        mutating func restoreArrangement() {
            let session = session
            change { screens in
                var right = session.filter { old in screens.contains { $0.id == old.id } }.map { $0.x + $0.width }.max() ?? 0
                for index in screens.indices {
                    if let old = session.first(where: { $0.id == screens[index].id }) {
                        (screens[index].x, screens[index].y) = (old.x, old.y)
                    } else {
                        (screens[index].x, screens[index].y) = (right, 0)
                        right += screens[index].width
                    }
                }
            }
        }

        mutating func makeMain(_ id: CGDirectDisplayID) {
            func moved(_ screens: [Screen]) -> [Screen] {
                guard let main = screens.first(where: { $0.id == id }) else { return screens }
                return screens.map { Screen(id: $0.id, x: $0.x - main.x, y: $0.y - main.y, width: $0.width, isMirroring: $0.isMirroring) }
            }
            session = moved(session)
            change { $0 = moved($0) }
        }

        mutating func arrange(_ placements: [VirtualDisplayPlacement]) -> Bool {
            if script.arrangementRefusals > 0 {
                script.arrangementRefusals -= 1
                return false
            }
            guard placements.allSatisfy({ placement in screens.contains { $0.id == placement.id } }) else { return false }
            if Set(placements.map(\.id)).count < placements.count { problems.append("同一块屏摆了两次") }
            change { screens in
                for placement in placements {
                    let index = screens.firstIndex { $0.id == placement.id }!
                    (screens[index].x, screens[index].y) = (placement.x, placement.y)
                }
            }
            return true
        }
    }

    static let monitor: CGDirectDisplayID = 1
    private let state = Mutex(State())
    private let queue = DispatchQueue(label: "fake.mac")

    // MARK: 摆布和检查

    func script(_ change: @Sendable (inout Script) -> Void) { state.withLock { change(&$0.script) } }
    func plugIn(_ id: CGDirectDisplayID, at origin: (Int32, Int32), mirroring: Bool = false) {
        let screen = Screen(id: id, x: origin.0, y: origin.1, width: 1920, isMirroring: mirroring)
        state.withLock { state in
            // 拔了又插的，系统还记得它原来的位置。
            if !state.session.contains(where: { $0.id == id }) { state.session.append(screen) }
            state.change { $0.append(screen) }
        }
    }
    func unplug(_ id: CGDirectDisplayID) { state.withLock { $0.change { $0.removeAll { $0.id == id } } } }
    func forgetFewestScreens() { state.withLock { $0.fewestScreens = $0.screens.count } }
    func crashHelper(of id: CGDirectDisplayID) { end(id) }
    func restoreSession() {
        state.withLock { state in
            let session = state.session
            state.change { $0 = session }
        }
    }

    /// 有人在系统设置里换了主屏。
    func makeMain(_ id: CGDirectDisplayID) { state.withLock { $0.makeMain(id) } }

    func wake() {
        state.withLock { state in
            state.log.append("唤醒")
            return state.script.wake
        }()
    }

    func noteLoss() { state.withLock { $0.losses += 1 } }

    var main: CGDirectDisplayID? { state.withLock(\.main) }
    var screenIDs: [CGDirectDisplayID] { state.withLock { $0.screens.map(\.id) } }
    var livingHelpers: [CGDirectDisplayID] { state.withLock { $0.helpers.filter(\.value.isAlive).keys.sorted() } }
    var specs: [VirtualDisplaySpec] { state.withLock(\.specs) }
    var log: [String] { state.withLock(\.log) }
    var problems: [String] { state.withLock(\.problems) }
    var fewestScreens: Int { state.withLock(\.fewestScreens) }
    var repairs: Int { state.withLock(\.repairs) }
    var modeSelections: Int { state.withLock(\.modeSelections) }
    var isReverting: Bool { state.withLock { !$0.reverting.isEmpty } }
    var losses: Int { state.withLock(\.losses) }
    var arrangedIDs: Set<CGDirectDisplayID> { state.withLock(\.arrangedIDs) }
    func origin(of id: CGDirectDisplayID) -> VirtualDisplayPlacement? { state.withLock { $0.screens.first { $0.id == id }.map { .init(id: $0.id, x: $0.x, y: $0.y) } } }

    // MARK: 系统调用

    var desktop: VirtualDisplayDesktop {
        VirtualDisplayDesktop(
            screens: { self.state.withLock { $0.look() } },
            reading: { id in
                let known = self.state.withLock { state -> (Script, VirtualDisplaySpec, Int)? in
                    guard state.screens.contains(where: { $0.id == id }), let helper = state.helpers[id], let spec = helper.spec else { return nil }
                    state.helpers[id]?.reads += 1
                    if helper.hasSelectedMode { return (Script(), spec, helper.reads) }
                    return (state.script, spec, helper.reads)
                }
                return known.map { $0.reading($1, $2) }
            },
            selectMode: { id, _ in
                self.state.withLock { state in
                    state.modeSelections += 1
                    if state.script.canSelectMode { state.helpers[id]?.hasSelectedMode = true }
                }
            },
            headroom: { id in self.state.withLock { state in state.helpers[id]?.spec.map { (state.script, $0) } }.flatMap { $0.headroom($1) } },
            arrange: { placements in
                self.state.withLock { state in
                    state.repairs += 1
                    return state.arrange(placements)
                }
            })
    }

    // MARK: 小进程

    func launchHelper(_ onEvent: @escaping @Sendable (VirtualDisplayChildEvent) -> Void) throws -> VirtualDisplayChild {
        let id = try state.withLock { state in
            if state.script.cannotLaunch { throw VirtualDisplayError.helperFailed("找不到文件") }
            let id = CGDirectDisplayID(101 + state.helpers.count)
            state.helpers[id] = Helper(onEvent: onEvent)
            state.log.append("启动 \(id)")
            return id
        }
        return VirtualDisplayChild(
            send: { command in self.queue.async { self.receive(command, by: id) } },
            kill: {
                self.state.withLock { if $0.helpers[id]?.isAlive == true { $0.log.append("杀 \(id)") } }
                self.end(id)
            })
    }

    private func receive(_ command: VirtualDisplayCommand, by id: CGDirectDisplayID) {
        let answer = state.withLock { state -> (reply: VirtualDisplayReply?, crashes: Bool) in
            guard let helper = state.helpers[id], helper.isAlive else { return (nil, false) }
            switch command {
            case .create(let spec):
                state.specs.append(spec)
                if state.helpers.contains(where: { $0.value.isAlive && $0.value.spec?.identity == spec.identity }) { state.problems.append("同一身份的两块屏") }
                state.helpers[id]?.spec = spec
                switch state.script.creation(spec) {
                case .works:
                    let right = state.screens.map { $0.x + $0.width }.max() ?? 0
                    state.change { $0.append(Screen(id: id, x: right, y: 0, width: Int32(spec.request.width))) }
                    return (.created(id), false)
                case .neverOnline: return (.created(id), false)
                case .silent: return (nil, false)
                case .crashes: return (nil, true)
                case .fails(let reason): return (.failed(reason), false)
                }
            case .arrange(let placements):
                state.arrangedIDs.formUnion(placements.map(\.id))
                let isDone = state.arrange(placements)
                if isDone { state.helpers[id]?.hasArranged = true }
                return (.arranged(isDone), false)
            }
        }
        if let reply = answer.reply { state.withLock { $0.helpers[id]?.onEvent }?(.reply(reply)) }
        if answer.crashes { end(id) }
    }

    private func end(_ id: CGDirectDisplayID) {
        let ended = state.withLock { state -> (onEvent: @Sendable (VirtualDisplayChildEvent) -> Void, lingering: DispatchTimeInterval)? in
            guard let helper = state.helpers[id], helper.isAlive else { return nil }
            state.helpers[id]?.isAlive = false
            if helper.hasArranged, !state.script.forgetsArrangement { state.reverting[id] = 0 }
            return (helper.onEvent, state.script.lingering)
        }
        guard let ended else { return }
        ended.onEvent(.exited)
        queue.asyncAfter(deadline: .now() + ended.lingering) { self.unplug(id) }
    }
}

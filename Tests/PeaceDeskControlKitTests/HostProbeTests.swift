import CoreGraphics
import CoreVideo
import PeaceDeskCore
@testable import PeaceDeskHostKit
import PeaceDeskMedia
import PeaceDeskTestKit
import XCTest

/// 出门前实测会不会把「不行」说成「行」。机器是假的：不录屏、不动真的键鼠、不锁屏。
@MainActor final class HostProbeTests: XCTestCase {
    private let machine = FakeHostMachine()
    private var pointerWorks = true, keysWork = true, displayCanSleep = true, displaySleeps = 0
    /// 熄屏的那一刻再发生点什么。
    private var onDisplaySleep: () -> Void = {}
    /// 编码是真的在跑，跑测试的机器忙起来会很慢，默认不拿它当毛病。
    private var slowestEncoding = Duration.seconds(5)
    private let folder = FileManager.default.temporaryDirectory.appending(path: "peacedesk-probe-\(UUID().uuidString)")

    private static let bounds = CGRect(x: 100, y: 50, width: 320, height: 200)
    private static let start = CGPoint(x: 180, y: 90)

    override func setUp() async throws {
        machine.arrange { ($0.isContentMoving, $0.isContentResponsive) = (false, true) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        chmod(folder.path, 0o700)
        try FileManager.default.removeItem(at: folder)
    }

    private var probe: HostProbe {
        HostProbe(services: machine.services(), senses: .init(
            pointer: { [unowned self] in
                guard pointerWorks, let last = machine.now.moves.last else { return Self.start }
                return CGPoint(x: Self.bounds.minX + Double(last.x) * Self.bounds.width, y: Self.bounds.minY + Double(last.y) * Self.bounds.height)
            },
            isKeyDown: { [unowned self] code in
                keysWork && machine.now.events.reversed().lazy.compactMap { if case .key(code, let isDown, _, _) = $0 { isDown } else { nil } }.first ?? false
            },
            bounds: { _ in Self.bounds },
            sleepDisplay: { [unowned self] in
                displaySleeps += 1
                XCTAssertNil(machine.now.captureTarget, "采集开着时，屏一熄它自己就会去点亮，试不出人后来连上时能不能点亮")
                machine.arrange { [displayCanSleep] in $0.isDisplayAsleep = displayCanSleep }
                onDisplaySleep()
            },
            isDisplayAsleep: { [unowned self] in machine.now.isDisplayAsleep }, folders: [("桌面", FileManager.default.temporaryDirectory), ("文稿", folder)]),
            timing: .init(firstPicture: .milliseconds(500), reaction: .milliseconds(250), displaySleep: .milliseconds(100), darkness: .milliseconds(20), quiet: .milliseconds(80), locked: .milliseconds(50), encodedFrames: 30, slowestEncoding: slowestEncoding))
    }

    private func results() async -> [String: HostCheck] {
        var items: [HostCheck] = []
        for step in probe.steps { items += await step.run() }
        XCTAssertEqual(Set(items.map(\.title)).count, items.count, "界面按标题认每一条，不能重名")
        return Dictionary(uniqueKeysWithValues: items.map { ($0.title, $0) })
    }

    func testEverythingPassesOnAHealthyMac() async {
        let results = await results()
        XCTAssertEqual(results.values.filter { $0.status != .good }.map { "\($0.title)：\($0.detail)" }, [])
        XCTAssertEqual(results.count, 18, results.keys.sorted().joined(separator: "、"))

        let after = machine.now
        XCTAssertEqual(after.locks, 1)
        XCTAssertEqual(displaySleeps, 1)
        XCTAssertNil(after.virtualDisplay, "虚拟屏要撤掉")
        XCTAssertNil(after.captureTarget, "采集要停下")
        let moved = after.moves.last.map { CGPoint(x: Self.bounds.minX + Double($0.x) * Self.bounds.width, y: Self.bounds.minY + Double($0.y) * Self.bounds.height) } ?? .zero
        XCTAssertLessThan(hypot(moved.x - Self.start.x, moved.y - Self.start.y), 0.1, "指针要放回原处")
        // 打进密码框的字要删干净，也不能按回车。
        let codes = after.events.compactMap { if case .key(let code, true, _, _) = $0 { code } else { nil } }
        XCTAssertEqual(codes.filter { $0 == 0 }.count, codes.filter { $0 == 51 }.count)
        XCTAssertFalse(codes.contains(36))
    }

    func testBrokenThingsAreNamed() async {
        (pointerWorks, keysWork) = (false, false)
        chmod(folder.path, 0)
        machine.arrange { ($0.isContentResponsive, $0.supportsVirtualDisplays, $0.canWakeDisplay, $0.canSwitchInputSource) = (false, false, false, false) }
        let results = await results()
        for title in ["鼠标", "键盘", "切换输入法", "换屏幕大小", "锁屏后输入", "锁屏两分钟后输入", "熄屏后点亮"] {
            XCTAssertEqual(results[title]?.status, .needsAttention, title)
            XCTAssertNotNil(results[title])
        }
        XCTAssertEqual(results["锁屏后的画面"]?.status, .good)
        XCTAssertEqual(results["文件夹授权"]?.status, .needsAttention)
        XCTAssertTrue(results["文件夹授权"]?.detail.contains("「文稿」") ?? false)
        XCTAssertEqual(results["文件夹授权"]?.buttons.map(\.action), [.openSettings(.filesAndFolders)])
    }

    /// 锁屏后从外面看不到画面时，锁不锁由人选，应用不替他把桌面敞着。
    func testABlankLockScreenLeavesTheChoiceToThePerson() async {
        machine.arrange { $0.canWakeDisplay = false }
        displayCanSleep = true
        let results = await results()
        XCTAssertEqual(results["熄屏后点亮"]?.buttons.map(\.action), [.keepLocking, .setLocksWhenDisconnected(false)])
        XCTAssertEqual(HostCheck.blankWhenLocked().buttons.map(\.title), ["继续锁屏", "断开后不锁屏"])
    }

    /// 录屏的弹窗没人点，本来就没有画面。以前也算到锁屏头上，劝人改成断开后不锁屏，桌面从此一直敞着。
    func testNoPictureToBeginWithIsNotBlamedOnTheLock() async {
        machine.arrange { ($0.isDisplayAsleep, $0.canWakeDisplay) = (true, false) }
        let results = await results()
        XCTAssertEqual(results["录屏"]?.status, .needsAttention)
        XCTAssertEqual(results["锁屏"]?.status, .good, "锁不锁得上照样要试")
        XCTAssertEqual(results["锁屏后的画面"]?.status, .unknown)
        XCTAssertEqual(results["锁屏后的画面"]?.buttons, [])
    }

    /// 锁屏上看不出还没做完，人会提前解锁接着用。这时再打字，会打进他最前面的窗口，删除键还会连着删掉东西。
    func testNothingIsTypedOnceTheScreenIsUnlocked() async {
        func typed() -> Int { machine.now.events.filter { if case .key(let code, _, _, _) = $0 { code == 0 || code == 51 } else { false } }.count }
        var typedBefore = 0
        onDisplaySleep = { [machine] in
            typedBefore = typed()
            machine.setScreen(.unlocked)
        }
        let results = await results()
        XCTAssertGreaterThan(typedBefore, 0, "锁着的时候试过一次")
        XCTAssertEqual(typed(), typedBefore)
        XCTAssertEqual(results["锁屏后输入"]?.status, .good)
        XCTAssertEqual(results["锁屏两分钟后输入"]?.status, .unknown, "没试过的事不能报成好消息")
    }

    /// 点了「停止」，或者有人连上来了：等的那一段一取消就会往下走。
    func testStoppingWhileLockedTypesNothingMore() async throws {
        var probe = probe
        probe.timing.locked = .seconds(60)
        let step = try XCTUnwrap(probe.steps.last), running = Task { await step.run() }
        await expect("锁上以后试完一次，正等着") { self.displaySleeps == 1 && self.machine.now.captureTarget != nil }
        await pause(200)
        let before = machine.now.events.count
        running.cancel()
        _ = await running.value
        XCTAssertEqual(machine.now.events.count, before)
    }

    /// 还没锁就停下的，不能再去锁：多半是有人连上来了。
    func testStoppingBeforeTheLockLeavesTheScreenAlone() async throws {
        machine.arrange { ($0.isDisplayAsleep, $0.canWakeDisplay) = (true, false) }
        let step = try XCTUnwrap(probe.steps.last), running = Task { await step.run() }
        await pause(50)
        running.cancel()
        _ = await running.value
        XCTAssertEqual(machine.now.locks, 0)
    }

    // MARK: 第一次设置时单独做的两件

    /// 系统的第二次询问要等人点，没点之前不能说取到了。
    func testAPictureCountsOnlyWhenItReallyCame() async {
        let isTaken = await probe.takesPicture()
        XCTAssertTrue(isTaken)
        XCTAssertNil(machine.now.captureTarget, "取完就停")
        machine.arrange { $0.isDisplayAsleep = true }
        let isTakenInTheDark = await probe.takesPicture()
        XCTAssertFalse(isTakenInTheDark)
        XCTAssertNil(machine.now.captureTarget)
    }

    func testAskingForTheFoldersAllAtOnce() async {
        var answer = await probe.openFolders()
        XCTAssertEqual(answer.status, .good)
        chmod(folder.path, 0)
        answer = await probe.openFolders()
        XCTAssertEqual(answer.status, .needsAttention)
        XCTAssertFalse(answer.detail.contains("「桌面」"), "打得开的不提")
    }

    func testEncodingThatCannotKeepUpIsNamed() async throws {
        slowestEncoding = .zero
        let step = try XCTUnwrap(probe.steps.first { $0.title == "画面跟不跟得上" }), items = await step.run()
        XCTAssertEqual(items.map(\.status), [.needsAttention, .needsAttention])
        XCTAssertTrue(items.allSatisfy { $0.detail.contains("跟不上每秒 60 帧") }, "\(items.map(\.detail))")
    }

    /// 系统的编码器卡住时两分钟才报错。实测就是要当场问出这种事，不能陪它等。
    func testAnEncoderThatGivesNothingIsNamed() async throws {
        machine.arrange { ($0.encoderHangs, $0.newEncodersHang) = (true, true) }
        defer { machine.arrange { $0.encoderHangs = false } }
        var probe = probe
        probe.timing.firstEncoding = .milliseconds(200)
        let started = ContinuousClock.now, items = await probe.steps.first { $0.title == "画面跟不跟得上" }!.run()
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(5), "它一卡就是两分钟，不能陪着等")
        XCTAssertEqual(items.map(\.status), [.needsAttention, .needsAttention])
        XCTAssertTrue(items.allSatisfy { $0.detail.contains("一帧都没有") }, "\(items.map(\.detail))")
        XCTAssertTrue(items.first?.fix?.contains("省流") ?? false)
    }

    func testAScreenThatWillNotGoDarkIsNotCalledWorking() async {
        displayCanSleep = false
        let results = await results()
        XCTAssertEqual(results["熄屏后点亮"]?.status, .unknown)
        XCTAssertEqual(results["锁屏两分钟后输入"]?.status, .good, "后面的照做")
    }

    func testAScreenThatWillNotLockEndsThere() async {
        machine.arrange { $0.canLock = false }
        let results = await results()
        XCTAssertEqual(results["锁屏"]?.status, .needsAttention)
        XCTAssertEqual(results["锁屏"]?.buttons.map(\.action), [.openSettings(.lockScreen)])
        XCTAssertNil(results["锁屏后的画面"])
        XCTAssertFalse(machine.now.events.contains { if case .key(0, _, _, _) = $0 { true } else { false } }, "没锁上就打字，会打进别人的文档里")
    }

    /// 动态壁纸本来就一直在变，画面变了不说明字打进去了。
    func testAMovingWallpaperIsNotTakenForTyping() async {
        machine.arrange { ($0.isContentMoving, $0.isContentResponsive) = (true, false) }
        let results = await results()
        XCTAssertEqual(results["锁屏后输入"]?.status, .unknown)
        XCTAssertFalse(machine.now.events.contains { if case .key(0, _, _, _) = $0 { true } else { false } })
    }

    func testNothingIsTriedWithoutPermission() async {
        machine.arrange { $0.missingPermissions = [.screenRecordingDenied, .accessibilityDenied] }
        let results = await results()
        XCTAssertEqual(results["录屏"]?.status, .needsAttention)
        XCTAssertEqual(results["录屏"]?.buttons.map(\.action), [.requestPermission(.screenRecording)])
        XCTAssertEqual(results["鼠标和键盘"]?.status, .needsAttention)
        XCTAssertTrue(machine.now.events.isEmpty)
        XCTAssertTrue(machine.now.moves.isEmpty)
    }

    func testWordsFollowTheGuide() async {
        // 屏幕没亮起来、键鼠不听使唤，能说出来的话最多。
        (pointerWorks, keysWork) = (false, false)
        machine.arrange { ($0.isContentResponsive, $0.canWakeDisplay, $0.canSwitchInputSource) = (false, false, false) }
        for (title, check) in await results() {
            for text in [title, check.detail, check.fix ?? ""] + check.buttons.map(\.title) {
                XCTAssertNil(text.range(of: "请|抱歉|主控端|被控端|对方|会话|编码|码率|画质|虚拟屏|自检|探针", options: .regularExpression), text)
            }
        }
        for step in probe.steps { XCTAssertNil(step.title.range(of: "编码|虚拟屏|探针", options: .regularExpression), step.title) }
    }

    /// 系统的原话只有修它的人看得懂，这里只说结果。
    func testAScreenThatCannotBeMadeIsSaidPlainly() async {
        machine.arrange { $0.refusesVirtualDisplay = { _ in true } }
        let details = await results().values.map(\.detail)
        XCTAssertTrue(details.contains { $0.hasPrefix("没有换成。") }, "\(details)")
    }

    func testStoppingInTheMiddleIsQuick() async {
        machine.arrange { $0.isContentMoving = false }
        var probe = probe
        probe.timing = .init()
        for step in probe.steps {
            let start = ContinuousClock.now, running = Task { await step.run() }
            await pause(30)
            running.cancel()
            _ = await running.value
            XCTAssertLessThan(ContinuousClock.now - start, .seconds(2), step.title)
        }
        XCTAssertNil(machine.now.captureTarget)
    }

    // MARK: 滚动画面

    func testScrollingKeepsEveryRow() throws {
        for color in [PictureColor.standard, .hdr] {
            let screen = SyntheticScreen(width: 646, height: 402, pages: 2, color: color), frame = screen.frame(offset: 0, marker: 1, capturedAt: 0)
            let scrolled = try XCTUnwrap(frame.scrolled(by: 100)), before = rows(of: frame.pixels), after = rows(of: scrolled)
            XCTAssertEqual(before.count, 2)
            for (plane, offset) in [(0, 100), (1, 50)] {
                XCTAssertNotEqual(before[plane], after[plane])
                XCTAssertEqual(Array(before[plane][offset...] + before[plane][..<offset]), after[plane])
            }
            XCTAssertEqual(rows(of: try XCTUnwrap(frame.scrolled(by: 0))), before)
        }
    }

    private func rows(of pixels: CVPixelBuffer) -> [[Data]] {
        CVPixelBufferLockBaseAddress(pixels, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        let bytesPerSample = CVPixelBufferGetPixelFormatType(pixels) == PictureColor.hdr.pixelFormat ? 2 : 1
        return (0..<CVPixelBufferGetPlaneCount(pixels)).map { plane in
            let base = CVPixelBufferGetBaseAddressOfPlane(pixels, plane)!, stride = CVPixelBufferGetBytesPerRowOfPlane(pixels, plane)
            // 色度面每个采样是两个分量。
            let used = CVPixelBufferGetWidthOfPlane(pixels, plane) * bytesPerSample * (plane == 0 ? 1 : 2)
            return (0..<CVPixelBufferGetHeightOfPlane(pixels, plane)).map { Data(bytes: base + $0 * stride, count: used) }
        }
    }
}

import CoreGraphics
import CoreVideo
import PeaceDeskCore
import PeaceDeskLink
import PeaceDeskMedia
import Foundation
import os
import Synchronization

/// 出门前实测的各个步骤：不需要另一台 Mac，在这台上把最没把握的几件事各做一遍，走的是和正式会话同一套系统能力。
///
/// 锁屏放在最后：做完屏幕就锁着，要人自己解锁。
@MainActor struct HostProbe {
    /// 做完以后怎么知道真的生效了。测试时换成替身。
    @MainActor struct Senses {
        var pointer: () -> CGPoint?
        var isKeyDown: (_ code: UInt16) -> Bool
        var bounds: (_ display: UInt32) -> CGRect
        var sleepDisplay: () async -> Void
        var isDisplayAsleep: () -> Bool
        /// 传文件时最常打开、系统又要单独授权的那几个。
        var folders: [(name: String, url: URL)]

        static let live = Senses(
            pointer: { CGEvent(source: nil)?.location }, isKeyDown: { CGEventSource.keyState(.combinedSessionState, key: $0) },
            bounds: { CGDisplayBounds($0) }, sleepDisplay: { _ = await SystemCommand.run("/usr/bin/pmset", ["displaysleepnow"]) },
            isDisplayAsleep: { CGDisplayIsAsleep(CGMainDisplayID()) != 0 },
            folders: [(String(localized: "桌面"), "Desktop"), (String(localized: "文稿"), "Documents"), (String(localized: "下载"), "Downloads")].map { ($0, FileManager.default.homeDirectoryForCurrentUser.appending(path: $1)) })
    }

    struct Timing {
        /// 第一次真正录屏时系统会再问一次，要留时间给人去点。
        var firstPicture = Duration.seconds(60)
        var reaction = Duration.seconds(5)
        var displaySleep = Duration.seconds(6)
        /// 刚熄的屏一碰就亮，等它熄稳。
        var darkness = Duration.seconds(3)
        /// 不碰它时，画面这么久没变才算是静止的。
        var quiet = Duration.seconds(2)
        var locked = Duration.seconds(120)
        var encodedFrames = 240
        /// 编码器这么久一帧都不出，就是卡住了。
        var firstEncoding = Duration.seconds(5)
        /// 编码器里最多同时有两帧，所以每帧不超过两个刷新间隔就跟得上 60 帧。
        var slowestEncoding = Duration.milliseconds(33)
    }

    static let pictureTitle = String(localized: "录屏"), lockedPictureTitle = String(localized: "锁屏后的画面"), wokenPictureTitle = String(localized: "熄屏后点亮")
    /// 中途停下时加上的那一条。
    static let unfinishedTitle = String(localized: "没有做完")
    /// 出错时的原话只有修它的人看得懂，记在系统日志里。
    private static let log = Logger(subsystem: "peacedesk", category: "probe")

    let services: HostServices
    var senses = Senses.live
    var timing = Timing()

    var steps: [HostProbeStep] {
        [
            HostProbeStep(title: String(localized: "录屏"), run: capturePicture),
            HostProbeStep(title: String(localized: "文件夹授权")) { [await openFolders()] },
            HostProbeStep(title: String(localized: "画面跟不跟得上"), run: measureEncoding),
            HostProbeStep(title: String(localized: "鼠标和键盘"), run: useMouseAndKeyboard),
            HostProbeStep(title: String(localized: "切换输入法"), run: switchInputSource),
            HostProbeStep(title: String(localized: "换成另一块屏幕的大小"), run: makeVirtualDisplays),
            HostProbeStep(title: String(localized: "锁屏以后还能不能用"), run: useLockedScreen),
        ]
    }

    // MARK: 录屏

    /// 真的取一帧。录屏授权给了以后，系统在这时候还会再问一次，所以要等到有人点了为止。
    func takesPicture() async -> Bool { await hasPicture(within: timing.firstPicture) }

    private func hasPicture(within limit: Duration) async -> Bool {
        let watch = PictureWatch(services, .mainDisplay)
        defer { watch.stop() }
        return await wait(limit, until: { watch.seen.count > 0 })
    }

    private func capturePicture() async -> [HostCheck] {
        let displays = services.displays.displays().map { String(localized: "「\($0.name)」\(Self.describe($0))") }
        let items = [
            HostCheck(title: String(localized: "系统"), status: .good, detail: String(localized: "\(services.systemDescription)。")),
            displays.isEmpty ? HostCheck(title: String(localized: "显示器"), status: .good, detail: String(localized: "一块都没有。连上以后，会自动补一块和那边一样大的。")) : HostCheck(title: String(localized: "显示器"), status: .good, detail: String(localized: "\(displays.joined(separator: String(localized: "；")))。")),
        ]
        guard !services.missingPermissions().contains(.screenRecordingDenied) else {
            return items + [HostCheck(title: Self.pictureTitle, status: .needsAttention, detail: String(localized: "还没给授权，没有试。"), fix: String(localized: "先把授权打开，再测一次。"), buttons: [HostButton(String(localized: "去打开（开关）", defaultValue: "去打开"), .requestPermission(.screenRecording))])]
        }
        let start = ContinuousClock.now, watch = PictureWatch(services, .mainDisplay)
        defer { watch.stop() }
        guard await wait(timing.firstPicture, until: { watch.seen.count > 0 }), let picture = watch.seen.latest else {
            return items + [HostCheck(title: Self.pictureTitle, status: .needsAttention, detail: String(localized: "等了 \(timing.firstPicture.components.seconds) 秒也没有画面。"),
                                      fix: String(localized: "看看系统有没有弹窗在等你点「允许」。允许过了，就点「重新打开」。"), buttons: [HostButton(String(localized: "重新打开"), .reopen)])]
        }
        return items + [HostCheck(title: Self.pictureTitle, status: .good, detail: String(localized: "\(picture.width)×\(picture.height)，等了 \(milliseconds(since: start)) 毫秒就有了画面。"))]
    }

    private static func describe(_ display: DisplayInfo) -> String {
        display.supportsHDR ? String(localized: "\(display.width)×\(display.height) 像素，\(Int(display.refreshRate.rounded())) Hz，支持 HDR") : String(localized: "\(display.width)×\(display.height) 像素，\(Int(display.refreshRate.rounded())) Hz")
    }

    // MARK: 文件夹

    /// 应用第一次打开这几个文件夹时，系统要各问一次。趁有人在机器前问完，省得在外面传文件时卡在那里。
    func openFolders() async -> HostCheck {
        final class Answer: Sendable { let isAllowed = Mutex<Bool?>(nil) }
        let title = String(localized: "文件夹授权")
        var refused: [String] = []
        for (name, url) in senses.folders {
            let answer = Answer()
            // 有人回答之前，这一句一直不返回。
            DispatchQueue.global().async {
                let isAllowed = (try? FileManager.default.contentsOfDirectory(atPath: url.path)) != nil
                answer.isAllowed.withLock { $0 = isAllowed }
            }
            guard await wait(timing.firstPicture, until: { answer.isAllowed.withLock { $0 != nil } }) else {
                return HostCheck(title: title, status: .needsAttention, detail: String(localized: "打开「\(name)」时一直没有结果。"), fix: String(localized: "看看系统有没有弹窗在等你点「允许」，点完再试一次。"),
                                 buttons: [HostButton(String(localized: "再试一次"), .askForFolders)])
            }
            if answer.isAllowed.withLock({ $0 == false }) { refused.append(name) }
        }
        return refused.isEmpty ? HostCheck(title: title, status: .good, detail: String(localized: "\(String.quotedNames(senses.folders.map { $0.name }))都打得开。"))
            : HostCheck(title: title, status: .needsAttention, detail: String(localized: "打不开\(String.quotedNames(refused))，从外面取不到里面的文件。"), fix: String(localized: "用得着的话，把它们打开。"),
                        buttons: [HostButton(String(localized: "去打开（开关）", defaultValue: "去打开"), .openSettings(.filesAndFolders))])
    }

    // MARK: 压缩

    private func measureEncoding() async -> [HostCheck] {
        guard !services.missingPermissions().contains(.screenRecordingDenied) else { return [] }
        return [
            await measureEncoding(String(localized: "清晰"), maxWidth: nil, .fast, bitsPerSecond: 50_000_000),
            await measureEncoding(String(localized: "省流量"), maxWidth: 2_560, .lossTolerant, bitsPerSecond: 8_000_000),
        ].compactMap { $0 }
    }

    /// 按每秒 60 帧送，内容一直在滚动，和真的在用差不多。
    private func measureEncoding(_ name: String, maxWidth: Int?, _ rateControl: EncoderSettings.RateControl, bitsPerSecond: Int) async -> HostCheck? {
        let title = String(localized: "画面跟不跟得上（\(name)）"), watch = PictureWatch(services, CaptureTarget(display: kCGNullDirectDisplay, maxWidth: maxWidth, framesPerSecond: 60))
        _ = await wait(timing.reaction, until: { watch.seen.count > 0 })
        watch.stop()
        guard let picture = watch.seen.latest else { return nil }
        let pages = (0..<8).compactMap { picture.scrolled(by: $0 * 24).map { VideoFrame(pixels: $0, capturedAt: 0) } }
        do {
            let encoder = try services.makeVideoEncoder(EncoderSettings(width: picture.width, height: picture.height, framesPerSecond: 60, rateControl: rateControl), bitsPerSecond)
            let sorted = await encodingTimes(of: pages, with: encoder).sorted()
            guard !sorted.isEmpty else {
                return HostCheck(title: title, status: .needsAttention, detail: String(localized: "\(picture.width)×\(picture.height)，一帧都没有出来。"), fix: rateControl == .fast ? String(localized: "连上以后，打开「省流量」。") : nil)
            }
            func value(at share: Double) -> Double { Double(sorted[Int(Double(sorted.count - 1) * share)]) / 1_000 }
            let slow = value(at: 0.95), detail = String(format: String(localized: "%d×%d，一帧一半在 %.1f 毫秒以内，95%% 在 %.1f 毫秒以内"), picture.width, picture.height, value(at: 0.5), slow)
            if slow > timing.slowestEncoding / .milliseconds(1) { return HostCheck(title: title, status: .needsAttention, detail: String(localized: "\(detail)。跟不上每秒 60 帧。"), fix: rateControl == .fast ? String(localized: "连上以后，打开「省流量」，或者把帧率调低。") : String(localized: "连上以后，把帧率调低。")) }
            return HostCheck(title: title, status: .good, detail: slow > 16 ? String(localized: "\(detail)。每秒 60 帧够用。") : String(localized: "\(detail)。每秒 120 帧也够用。"))
        } catch {
            Self.log.error("压缩画面：\(error.localizedDescription, privacy: .public)")
            return HostCheck(title: title, status: .needsAttention, detail: String(localized: "\(picture.width)×\(picture.height)，压缩不出画面。"), fix: rateControl == .fast ? String(localized: "连上以后，打开「省流量」。") : nil)
        }
    }

    /// 每帧从送进去到压好，微秒。用单独的线程准时送：普通任务睡 16 毫秒，在后台应用里会被拖成一百毫秒。
    private func encodingTimes(of pages: [VideoFrame], with encoder: any VideoEncoding) async -> [UInt64] {
        final class Progress: Sendable {
            let times = Mutex<[UInt64]>([])
            let isStopped = Atomic(false), isDone = Atomic(false)
        }
        let progress = Progress(), count = timing.encodedFrames
        Thread.detachNewThread {
            PreciseTiming.makeCurrentThreadRealtime()
            let start = LinkClock.now()
            for index in 0..<count where !progress.isStopped.load(ordering: .relaxed) {
                PreciseTiming.sleep(until: start + UInt64(index) * 1_000_000 / 60)
                let sentAt = LinkClock.now()
                encoder.encode(pages[index % pages.count], request: .init()) { output in
                    if case .frame = output { progress.times.withLock { $0.append(LinkClock.now() - sentAt) } }
                }
            }
            encoder.finish()
            progress.isDone.store(true, ordering: .relaxed)
        }
        // 系统的编码器卡住时要两分钟才报错，不陪它等。
        if await wait(timing.firstEncoding, until: { progress.times.withLock { !$0.isEmpty } }) {
            _ = await wait(.seconds(count / 60) + timing.firstEncoding, until: { progress.isDone.load(ordering: .relaxed) })
        }
        progress.isStopped.store(true, ordering: .relaxed)
        return progress.times.withLock { $0 }
    }

    // MARK: 键鼠

    private func useMouseAndKeyboard() async -> [HostCheck] {
        guard !services.missingPermissions().contains(.accessibilityDenied) else {
            return [HostCheck(title: String(localized: "鼠标和键盘"), status: .needsAttention, detail: String(localized: "授权还没给好，没有试。"), fix: String(localized: "先把授权给好，再测一次。"),
                              buttons: [HostButton(String(localized: "去打开（开关）", defaultValue: "去打开"), .requestPermission(.accessibility))])]
        }
        guard let display = services.displays.displays().first else { return [HostCheck(title: String(localized: "鼠标和键盘"), status: .unknown, detail: String(localized: "没有显示器，没有试。"))] }
        let bounds = senses.bounds(display.id), before = senses.pointer()
        services.injector.aim(at: display.id)
        services.injector.movePointer(to: PointerPosition(sequence: 1, x: 0.5, y: 0.5), heldButtons: [])
        let moves = await wait(timing.reaction, until: { senses.pointer().map { hypot($0.x - bounds.midX, $0.y - bounds.midY) < 3 } ?? false })
        if let before, bounds.contains(before) {
            let position = PointerPosition(sequence: 2, x: Float((before.x - bounds.minX) / bounds.width), y: Float((before.y - bounds.minY) / bounds.height))
            services.injector.movePointer(to: position, heldButtons: [])
        }
        // F20：键盘上没有这个键，也没有应用会理它。
        let key: UInt16 = 0x5A
        services.injector.inject(.key(code: key, isDown: true, isRepeat: false, flags: []))
        let presses = await wait(timing.reaction, until: { senses.isKeyDown(key) })
        services.injector.inject(.key(code: key, isDown: false, isRepeat: false, flags: []))
        let releases = await wait(timing.reaction, until: { !senses.isKeyDown(key) })
        let fix = String(localized: "看看有没有别的远程控制软件在运行，它可能占住了键盘和鼠标。")
        return [
            moves ? HostCheck(title: String(localized: "鼠标"), status: .good, detail: String(localized: "移动以后，系统读到的位置是对的。")) : HostCheck(title: String(localized: "鼠标"), status: .needsAttention, detail: String(localized: "移动了，但系统没有反应。"), fix: fix),
            presses && releases ? HostCheck(title: String(localized: "键盘"), status: .good, detail: String(localized: "按下和抬起，系统都收到了。")) : HostCheck(title: String(localized: "键盘"), status: .needsAttention, detail: String(localized: "按了键，但系统没有反应。"), fix: fix),
        ]
    }

    // MARK: 输入法

    private func switchInputSource() async -> [HostCheck] {
        guard !services.missingPermissions().contains(.accessibilityDenied) else { return [] }
        let title = String(localized: "切换输入法")
        // 切两次：只有两个输入法时正好回到原来的。
        guard let first = await services.switchInputSource(), let second = await services.switchInputSource() else {
            return [HostCheck(title: title, status: .unknown, detail: String(localized: "没有切。可能只启用了一个输入法。"))]
        }
        return [first != second ? HostCheck(title: title, status: .good, detail: String(localized: "先切到「\(first)」，再切到「\(second)」。打出来的字对不对，要你自己打几个看看。"))
            : HostCheck(title: title, status: .needsAttention, detail: String(localized: "切了两次都还是「\(first)」。"), fix: String(localized: "在「键盘快捷键 → 输入法」里，看看切换输入法的快捷键有没有打开。"),
                        buttons: [HostButton(String(localized: "去打开"), .openSettings(.keyboard))])]
    }

    // MARK: 虚拟屏

    private func makeVirtualDisplays() async -> [HostCheck] {
        guard services.virtualDisplays.isSupported else { return [HostCheck(title: String(localized: "换屏幕大小"), status: .needsAttention, detail: String(localized: "这个系统版本换不了，从外面看到的是这台 Mac 自己的屏幕。"))] }
        var items: [HostCheck] = []
        for (name, framesPerSecond, isHDR) in [("60 Hz", 60, false), ("120 Hz", 120, false), ("HDR", 60, true)] where !Task.isCancelled {
            items.append(await makeVirtualDisplay(String(localized: "换屏幕大小（\(name)）"), VirtualDisplayWish(shape: .init(width: 1_728, height: 1_116, scale: 2), framesPerSecond: framesPerSecond, wantsHDR: isHDR)))
        }
        // 中途停下多半是有人连上来了，那边可能正用着一块，不能再去撤。是人自己停的，由 `HostRuntime` 撤。
        guard !Task.isCancelled else { return items }
        await services.virtualDisplays.remove()
        let isGone = await wait(timing.reaction, until: { !services.displays.displays().contains(where: \.isVirtual) })
        return items + [isGone ? HostCheck(title: String(localized: "换回原来的屏幕"), status: .good, detail: String(localized: "已经换回来了。"))
            : HostCheck(title: String(localized: "换回原来的屏幕"), status: .needsAttention, detail: String(localized: "多出来的那块屏幕还在，窗口可能跑到上面去。"), fix: String(localized: "点「重新打开」，它就会消失。"), buttons: [HostButton(String(localized: "重新打开"), .reopen)])]
    }

    private func makeVirtualDisplay(_ title: String, _ wish: VirtualDisplayWish) async -> HostCheck {
        let start = ContinuousClock.now
        do {
            let showing = services.virtualDisplays.show(wish)
            let id = try await withTaskCancellationHandler { try await showing.value } onCancel: { showing.cancel() }, took = milliseconds(since: start)
            guard let display = services.displays.displays().first(where: { $0.id == id }) else { return HostCheck(title: title, status: .needsAttention, detail: String(localized: "换了，但系统里找不到那块屏幕。")) }
            let watch = PictureWatch(services, CaptureTarget(display: id, framesPerSecond: wish.framesPerSecond, wantsHDR: wish.wantsHDR))
            let hasPicture = await wait(timing.reaction, until: { watch.seen.count > 0 })
            watch.stop()
            let detail = String(localized: "\(Self.describe(display))，\(took) 毫秒换好")
            if !hasPicture { return HostCheck(title: title, status: .needsAttention, detail: String(localized: "\(detail)，但没有画面。")) }
            let isAsAsked = Int(display.refreshRate.rounded()) == wish.framesPerSecond && (!wish.wantsHDR || display.supportsHDR)
            return HostCheck(title: title, status: isAsAsked ? .good : .needsAttention, detail: String(localized: "\(detail)。"), fix: isAsAsked ? nil : String(localized: "能用，只是没有要求的那么流畅或者那么亮。"))
        } catch {
            Self.log.error("换屏幕大小：\(error.localizedDescription, privacy: .public)")
            return HostCheck(title: title, status: .needsAttention, detail: String(localized: "没有换成。连上以后，看到的是这台 Mac 自己的屏幕大小。"))
        }
    }

    // MARK: 锁屏

    private func useLockedScreen() async -> [HostCheck] {
        let canRecord = !services.missingPermissions().contains(.screenRecordingDenied)
        // 锁屏之前就没有画面的，不能算到锁屏头上，劝人改成不锁屏。
        var hadPicture = false
        if canRecord { hadPicture = await hasPicture(within: timing.reaction * 2) }
        // 停下多半是有人连上来了，锁屏会让他突然看不到画面。
        guard !Task.isCancelled else { return [] }
        guard await services.lockScreen() else {
            return [HostCheck(title: String(localized: "锁屏"), status: .needsAttention, detail: String(localized: "几种办法都没有锁上。断开以后，桌面会一直敞着。"), fix: String(localized: "把「显示器关闭后需要密码」改成「立即」。"),
                              buttons: [HostButton(String(localized: "去打开"), .openSettings(.lockScreen))])]
        }
        var items = [HostCheck(title: String(localized: "锁屏"), status: .good, detail: String(localized: "锁上了。"))]
        guard canRecord else { return items }
        let deadline = ContinuousClock.now + timing.locked
        // 不用会话的那一份「别熄屏」：中途可能有人连上来，这里一结束就会把它的也收走。
        let awake = ProcessInfo.processInfo.beginActivity(options: .idleDisplaySleepDisabled, reason: String(localized: "PeaceDeskHost 出门前实测"))
        services.wakeDisplay()
        var watch = PictureWatch(services, .mainDisplay)
        defer {
            watch.stop()
            ProcessInfo.processInfo.endActivity(awake)
        }
        let screenSharing = String(localized: "从外面解锁，可能要改用系统的「屏幕共享」。"), later = String(localized: "锁屏两分钟后输入")
        let seesLockScreen = await wait(timing.reaction * 2, until: { watch.seen.count > 0 })
        guard await isLocked() else { return items + [Self.unlockedTooSoon(Self.lockedPictureTitle)] }
        guard seesLockScreen else {
            return items + [hadPicture ? HostCheck.blankWhenLocked(title: Self.lockedPictureTitle, String(localized: "看不到。"))
                : HostCheck(title: Self.lockedPictureTitle, status: .unknown, detail: String(localized: "锁屏之前就没有画面，没有试成。"))]
        }
        items.append(HostCheck(title: Self.lockedPictureTitle, status: .good, detail: String(localized: "看得到。")))
        items.append(await typeOnLockScreen(watch, String(localized: "锁屏后输入"), fix: screenSharing))
        // 人已经在接着用了，不能把他的屏幕熄掉。
        guard !Task.isCancelled, await isLocked() else { return items + [Self.wokenPictureTitle, later].map { Self.unlockedTooSoon($0) } }

        // 和人在外面连上来时一样：屏早就熄了，也没有在录。采集要是开着，屏一熄它自己就会去点亮。
        watch.stop()
        await senses.sleepDisplay()
        let isDark = await wait(timing.displaySleep, until: senses.isDisplayAsleep)
        if isDark { try? await Task.sleep(for: timing.darkness) }
        let wokenAt = ContinuousClock.now
        services.wakeDisplay()
        watch = PictureWatch(services, .mainDisplay)
        let returns = await wait(timing.reaction * 2, until: { watch.seen.count > 0 }), isStillLocked = await isLocked()
        items.append(!isStillLocked ? Self.unlockedTooSoon(Self.wokenPictureTitle)
            : !returns ? .blankWhenLocked(title: Self.wokenPictureTitle, String(localized: "屏幕熄灭以后，点不亮，或者没有画面。"))
            : isDark ? HostCheck(title: Self.wokenPictureTitle, status: .good, detail: String(localized: "\(milliseconds(since: wokenAt)) 毫秒后有画面。"))
            : HostCheck(title: Self.wokenPictureTitle, status: .unknown, detail: String(localized: "屏幕没有熄灭，没有试成。")))

        while ContinuousClock.now < deadline, !Task.isCancelled, await isLocked() { try? await Task.sleep(for: .milliseconds(200)) }
        return items + [await typeOnLockScreen(watch, later, fix: screenSharing)]
    }

    /// 锁屏上看不出还没做完，人会提前解了锁接着用。
    private func isLocked() async -> Bool {
        // 另开一个任务来问：这一个被停下以后，就什么都等不到了。
        await Task { [services] () async -> Bool in
            for await state in services.screenStates() { return state == .locked }
            return false
        }.value
    }

    private static func unlockedTooSoon(_ title: String) -> HostCheck { HostCheck(title: title, status: .unknown, detail: String(localized: "还没做完就解了锁，没有试成。")) }

    /// 在密码框里打几个字，看画面变没变，再删掉。不按回车，不会真的去解锁。
    ///
    /// 每按一下之前都看是不是还锁着：解了锁再按，会打进人正用着的窗口，删除键还会删掉他的东西。
    private func typeOnLockScreen(_ watch: PictureWatch, _ title: String, fix: String) async -> HostCheck {
        guard !services.missingPermissions().contains(.accessibilityDenied) else { return HostCheck(title: title, status: .unknown, detail: String(localized: "授权还没给好，没有试。")) }
        let before = watch.seen.latest
        func changes(within limit: Duration) async -> Bool {
            await wait(limit, until: { if let before, let now = watch.seen.latest { !PictureComparison.looksSame(before.pixels, now.pixels) } else { false } })
        }
        let isMoving = await changes(within: timing.quiet)
        // 停下多半是有人连上来了，他可能正在输密码。
        guard !Task.isCancelled, await isLocked() else { return Self.unlockedTooSoon(title) }
        guard !isMoving else {
            return HostCheck(title: title, status: .unknown, detail: String(localized: "锁屏的壁纸一直在动，看不出字有没有打进去。"), fix: String(localized: "把锁屏壁纸换成不动的，再测一次。"))
        }
        func press(_ code: UInt16) async {
            services.injector.inject(.key(code: code, isDown: true, isRepeat: false, flags: []))
            services.injector.inject(.key(code: code, isDown: false, isRepeat: false, flags: []))
            try? await Task.sleep(for: .milliseconds(30))
        }
        let letters = 6
        var typed = 0
        while typed < letters, !Task.isCancelled, await isLocked() {
            await press(0)
            typed += 1
        }
        let hasChanged = await changes(within: timing.reaction)
        for _ in 0..<typed {
            guard await isLocked() else { break }
            await press(51)
        }
        guard typed == letters, await isLocked() else { return Self.unlockedTooSoon(title) }
        return hasChanged ? HostCheck(title: title, status: .good, detail: String(localized: "打了几个字，画面跟着变了，已经删掉。"))
            : HostCheck(title: title, status: .needsAttention, detail: String(localized: "打了几个字，画面没有变化，可能没有打进去。"), fix: fix)
    }

    // MARK: 工具

    /// 被停下时立刻不再等。
    private func wait(_ limit: Duration, until isMet: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + limit
        while !isMet() {
            guard ContinuousClock.now < deadline, !Task.isCancelled else { return false }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return true
    }

    private func milliseconds(since start: ContinuousClock.Instant) -> Int { Int((ContinuousClock.now - start) / .milliseconds(1)) }
}

extension HostCheck {
    /// 锁不锁由人选：锁了，从外面要换一条路解锁；不锁，桌面就一直敞着。
    static func blankWhenLocked(title: String = String(localized: "锁屏后，从外面看不到画面"), _ detail: String? = nil) -> HostCheck {
        HostCheck(title: title, status: .needsAttention, detail: .paragraph(detail, String(localized: "断开后要是锁了屏，再连上来就只能用系统的「屏幕共享」解锁；不锁，桌面会一直敞着。")),
                  buttons: [HostButton(String(localized: "继续锁屏"), .keepLocking), HostButton(String(localized: "断开后不锁屏"), .setLocksWhenDisconnected(false))], isUrgent: true)
    }
}

private extension CaptureTarget {
    static let mainDisplay = CaptureTarget(display: kCGNullDirectDisplay, framesPerSecond: 60)
}

/// 采集一会儿，记下来了多少画面、最后一张是什么。
private final class PictureWatch: Sendable {
    struct Seen {
        var count = 0
        var latest: VideoFrame?
    }

    private final class Record: Sendable { let seen = Mutex(Seen()) }
    private let record = Record()
    private let capture: any ScreenCapturing

    init(_ services: HostServices, _ target: CaptureTarget) {
        capture = services.makeScreenCapture({ [record] frame in
            record.seen.withLock {
                $0.count += 1
                $0.latest = frame
            }
        }, { _ in })
        capture.capture(target)
    }

    var seen: Seen { record.seen.withLock { $0 } }
    func stop() { capture.stop() }
}

extension VideoFrame {
    /// 整页向上滚动这么多行，顶上滚出去的接到底下。行数取偶数。
    func scrolled(by rows: Int) -> CVPixelBuffer? {
        var created: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
        guard CVPixelBufferCreate(nil, width, height, CVPixelBufferGetPixelFormatType(pixels), attributes, &created) == kCVReturnSuccess, let copy = created else { return nil }
        CVBufferPropagateAttachments(pixels, copy)
        CVPixelBufferLockBaseAddress(pixels, .readOnly)
        CVPixelBufferLockBaseAddress(copy, [])
        defer {
            CVPixelBufferUnlockBaseAddress(copy, [])
            CVPixelBufferUnlockBaseAddress(pixels, .readOnly)
        }
        for plane in 0..<CVPixelBufferGetPlaneCount(pixels) {
            guard let from = CVPixelBufferGetBaseAddressOfPlane(pixels, plane), let to = CVPixelBufferGetBaseAddressOfPlane(copy, plane) else { return nil }
            let stride = CVPixelBufferGetBytesPerRowOfPlane(pixels, plane), newStride = CVPixelBufferGetBytesPerRowOfPlane(copy, plane)
            let height = CVPixelBufferGetHeightOfPlane(pixels, plane), offset = plane == 0 ? rows : rows / 2
            for row in 0..<height { (to + row * newStride).copyMemory(from: from + (row + offset) % height * stride, byteCount: min(stride, newStride)) }
        }
        return copy
    }
}

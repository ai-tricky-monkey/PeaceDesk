import AppKit
import PeaceDeskCore
import PeaceDeskMedia
import PeaceDeskTestKit
import Metal
import QuartzCore
import Synchronization
import XCTest
@testable import PeaceDeskControlKit

/// 假屏幕：和真的一样最多两张在手，但每次刷新由测试推动，什么也不会显示出来。
final class FakeScreen: CAMetalLayer, @unchecked Sendable {
    private let condition = NSCondition()
    // 以下都由 `condition` 保护。
    private var free = 2, queued: [FakeDrawable] = [], front: FakeDrawable?, blocked = 0, presents = 0, refusals = 0, unused = 0, refuses = false
    private var whileWaiting: (@Sendable () -> Void)?, afterUnused: (@Sendable () -> Void)?

    private func locked<T>(_ body: () -> T) -> T {
        condition.lock()
        defer { condition.unlock() }
        return body()
    }

    /// 正卡在 `nextDrawable` 里的有几个。
    var blockedCalls: Int { locked { blocked } }
    /// 已经提交、等下一次刷新的有几张。
    var waitingForRefresh: Int { locked { queued.count } }
    var presentCount: Int { locked { presents } }
    var refusalCount: Int { locked { refusals } }
    /// 拿到了却没用、原样还回来的有几张。
    var unusedCount: Int { locked { unused } }
    /// 打开后一直给不出 drawable。
    var isUnavailable: Bool {
        get { locked { refuses } }
        set { locked { refuses = newValue; condition.broadcast() } }
    }
    /// 每次有人来要 drawable、还没给出去的时候做一件事。
    var onRequest: (@Sendable () -> Void)? {
        get { locked { whileWaiting } }
        set { locked { whileWaiting = newValue } }
    }
    /// 每次有一张没用就还回来的时候做一件事。
    var onUnused: (@Sendable () -> Void)? {
        get { locked { afterUnused } }
        set { locked { afterUnused = newValue } }
    }
    /// 此刻屏幕上的内容。
    var shown: (any MTLTexture)? { locked { front?.texture } }

    override func nextDrawable() -> (any CAMetalDrawable)? {
        let size = drawableSize, format = pixelFormat
        onRequest?()
        let isGranted = locked {
            let deadline = Date(timeIntervalSinceNow: 1)
            blocked += 1
            while free == 0, !refuses, condition.wait(until: deadline) {}
            blocked -= 1
            guard free > 0, !refuses else {
                refusals += 1
                return false
            }
            free -= 1
            return true
        }
        guard isGranted, let device, size.width >= 1, size.height >= 1 else { return nil }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: Int(size.width), height: Int(size.height), mipmapped: false)
        descriptor.usage = .renderTarget
        descriptor.storageMode = .shared
        return FakeDrawable(texture: device.makeTexture(descriptor: descriptor)!, screen: self)
    }

    fileprivate func queue(_ drawable: FakeDrawable) {
        locked {
            presents += 1
            queued.append(drawable)
        }
    }

    fileprivate func giveBack(isUsed: Bool) {
        locked {
            free += 1
            if !isUsed { unused += 1 }
            condition.broadcast()
        }
        if !isUsed { onUnused?() }
    }

    /// 刷新一次：显示最新提交的一张，更早的那些白画了。`isSkipped` 表示系统这次一张也没显示。
    func refresh(at time: CFTimeInterval = 1, isSkipped: Bool = false) {
        let (old, new) = locked { () -> ([FakeDrawable], FakeDrawable?) in
            var old = queued
            let new = isSkipped ? nil : old.popLast()
            queued = []
            if let new {
                if let front { old.append(front) }
                front = new
            }
            return (old, new)
        }
        for drawable in old { drawable.leave() }
        new?.appear(at: time)
    }
}

final class FakeDrawable: NSObject, CAMetalDrawable, @unchecked Sendable {
    let texture: any MTLTexture
    // 屏幕拿着正在显示的那张，反过来不能再拿着屏幕。
    private weak let screen: FakeScreen?
    let drawableID = 0
    private let state = Mutex((time: 0.0, handlers: [MTLDrawablePresentedHandler](), isPresented: false))

    init(texture: any MTLTexture, screen: FakeScreen) {
        self.texture = texture
        self.screen = screen
    }

    /// 拿了没用就放手的，和用完的一样要还给屏幕。
    deinit { screen?.giveBack(isUsed: state.withLock { $0.isPresented }) }

    var layer: CAMetalLayer { screen! }
    var presentedTime: CFTimeInterval { state.withLock { $0.time } }
    func addPresentedHandler(_ block: @escaping MTLDrawablePresentedHandler) {
        state.withLock { $0.handlers.append(block) }
    }
    func present() {
        state.withLock { $0.isPresented = true }
        screen?.queue(self)
    }
    func present(at presentationTime: CFTimeInterval) { present() }
    func present(afterMinimumDuration duration: CFTimeInterval) { present() }

    fileprivate func appear(at time: CFTimeInterval) {
        state.withLock { $0.time = time }
        finish()
    }

    /// 没轮到显示就被换掉的，时刻一直是 0。
    fileprivate func leave() { finish() }

    private func finish() {
        let handlers = state.withLock { state in
            defer { state.handlers = [] }
            return state.handlers
        }
        for handler in handlers { handler(self) }
    }
}

/// 从不显示的窗口，遮没遮住、倍率多少由测试说了算。
final class HiddenWindow: NSWindow {
    var scale: CGFloat = 1
    var isShowing = true
    override var backingScaleFactor: CGFloat { scale }
    override var occlusionState: NSWindow.OcclusionState { isShowing ? .visible : [] }
}

/// 一个装着画面视图的窗口和它的假屏幕。
@MainActor final class PictureViewRig {
    /// 编号写在画面左上角，要至少 384 像素宽。
    static let size = CGSize(width: 480, height: 320)
    private nonisolated static let standard = SyntheticScreen(width: 480, height: 320, pages: 1), hdr = SyntheticScreen(width: 480, height: 320, pages: 1, color: .hdr)

    let screen = FakeScreen(), window: HiddenWindow, view: PictureView
    /// 报告过上屏的画面编号和时刻。
    private let log: Log
    private final class Log: Sendable { let entries = Mutex<[(id: Int, at: UInt64)]>([]) }
    var presented: [Int] { log.entries.withLock { $0.map(\.id) } }
    var presentedAt: [UInt64] { log.entries.withLock { $0.map(\.at) } }

    init(size: CGSize = PictureViewRig.size) throws {
        let log = Log()
        self.log = log
        view = try PictureView(layer: screen) { picture, time in log.entries.withLock { $0.append((Int(picture.id.raw), time)) } }
        window = HiddenWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = view
    }

    nonisolated static func picture(_ id: Int, color: PictureColor = .standard) -> ReceivedPicture {
        picture((color == .hdr ? hdr : standard).frame(offset: 0, marker: id, capturedAt: 0), id: id)
    }

    /// 整张一个亮度，没有编号。`level` 是编码值，HDR 时是 10 位的。
    nonisolated static func flat(_ width: Int, _ height: Int, level: Int = 128, color: PictureColor = .standard, id: Int = 1) throws -> ReceivedPicture {
        var created: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, color.pixelFormat, [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &created)
        let pixels = try XCTUnwrap(created)
        color.tag(pixels)
        CVPixelBufferLockBaseAddress(pixels, [])
        defer { CVPixelBufferUnlockBaseAddress(pixels, []) }
        for (plane, value) in [level, color == .hdr ? 512 : 128].enumerated() {
            let base = CVPixelBufferGetBaseAddressOfPlane(pixels, plane)!, bytes = CVPixelBufferGetBytesPerRowOfPlane(pixels, plane) * CVPixelBufferGetHeightOfPlane(pixels, plane)
            if color == .hdr { base.bindMemory(to: UInt16.self, capacity: bytes / 2).update(repeating: UInt16(value) << 6, count: bytes / 2) } else { memset(base, Int32(value), bytes) }
        }
        return picture(VideoFrame(pixels: pixels, capturedAt: 0), id: id)
    }

    private nonisolated static func picture(_ frame: VideoFrame, id: Int) -> ReceivedPicture {
        ReceivedPicture(frame: frame, id: FrameID(UInt32(id)), epoch: 1, capturedAt: nil, firstPacketAt: 0, completedAt: 0, decodedAt: 0)
    }

    /// 等画好的一张提交上去，再刷新一次。
    func drawAndRefresh(at time: CFTimeInterval = 1, line: UInt = #line) {
        XCTAssertTrue(eventually { self.screen.waitingForRefresh > 0 }, "没有画", line: line)
        screen.refresh(at: time)
    }

    /// 刷新到没有东西要画为止。
    func settle() {
        repeat { screen.refresh() } while eventually(within: 0.03) { self.screen.waitingForRefresh > 0 }
    }

    func post(_ name: Notification.Name) { NotificationCenter.default.post(name: name, object: window) }

    /// 屏幕上那张画面的编号。只在 1:1 显示时有意义。机器忙时 GPU 可能还没画完，读出来是 0，要等一下。
    var shownMarker: Int? {
        guard let texture = screen.shown else { return nil }
        var marker: Int { (0..<24).reduce(0) { Self.pixel(texture, $1 * 16 + 8, 8).x > 128 ? $0 | 1 << $1 : $0 } }
        _ = eventually(within: 1) { marker != 0 }
        return marker
    }

    /// 红绿蓝，按纹理的位数。
    static func pixel(_ texture: any MTLTexture, _ x: Int, _ y: Int) -> SIMD3<Int> {
        var value: UInt32 = 0
        texture.getBytes(&value, bytesPerRow: texture.width * 4, from: MTLRegionMake2D(x, y, 1, 1), mipmapLevel: 0)
        let bits = Int(value)
        return texture.pixelFormat == .rgb10a2Unorm ? SIMD3(bits & 1023, bits >> 10 & 1023, bits >> 20 & 1023) : SIMD3(bits >> 16 & 255, bits >> 8 & 255, bits & 255)
    }
}

/// 边等边让主线程处理自己的事。
@MainActor func eventually(within seconds: Double = 5, _ condition: () -> Bool) -> Bool {
    let deadline = Date(timeIntervalSinceNow: seconds)
    while !condition() {
        guard Date() < deadline else { return false }
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.001))
    }
    return true
}

/// 什么时候画、画哪一张。屏幕是假的，刷新由测试推动。
@MainActor final class PictureViewPresentingTests: XCTestCase {
    /// 屏幕慢时中间的画面直接丢掉：一张张排队显示，延迟会越积越大。
    func testOnlyTheNewestPictureIsDrawnWhenTheScreenIsBusy() throws {
        let rig = try PictureViewRig()
        rig.view.show(PictureViewRig.picture(1))
        rig.drawAndRefresh()
        rig.view.show(PictureViewRig.picture(2))
        XCTAssertTrue(eventually { rig.screen.waitingForRefresh == 1 })
        // 一张正在显示，一张等着刷新，再画就得等。送画面的人不能跟着等。
        for id in 3...50 { rig.view.show(PictureViewRig.picture(id)) }
        XCTAssertTrue(eventually { rig.screen.blockedCalls == 1 })
        rig.screen.refresh()
        XCTAssertEqual(rig.shownMarker, 2)
        rig.drawAndRefresh()
        XCTAssertEqual(rig.shownMarker, 50)
        XCTAssertTrue(eventually { rig.presented == [1, 2, 50] })
        XCTAssertEqual(rig.screen.presentCount, 3)
    }

    /// 画面停下后不会再有新的来。那一刻屏幕给不出位置，最后一张也要在恢复后自己补上。
    func testLastPictureAppearsOnceTheScreenIsAvailableAgain() throws {
        let rig = try PictureViewRig()
        rig.view.show(PictureViewRig.picture(1))
        rig.drawAndRefresh()
        rig.screen.isUnavailable = true
        rig.view.show(PictureViewRig.picture(2))
        rig.view.show(PictureViewRig.picture(3))
        XCTAssertTrue(eventually { rig.screen.refusalCount >= 2 }, "拿不到时要接着试")
        XCTAssertEqual(rig.shownMarker, 1)
        rig.screen.isUnavailable = false
        rig.drawAndRefresh()
        XCTAssertEqual(rig.shownMarker, 3)
    }

    /// 提交了不等于显示了，系统可以跳过。最后一张被跳过就得重画。
    func testLastPictureIsDrawnAgainWhenTheSystemSkippedIt() throws {
        let rig = try PictureViewRig()
        rig.view.show(PictureViewRig.picture(1))
        XCTAssertTrue(eventually { rig.screen.waitingForRefresh == 1 })
        rig.screen.refresh(isSkipped: true)
        rig.drawAndRefresh()
        XCTAssertEqual(rig.shownMarker, 1)
        XCTAssertTrue(eventually { rig.presented == [1] })
    }

    /// 系统一直不显示（比如屏幕已经关了）时不能没完没了地画。
    func testRedrawingGivesUpUntilSomethingChanges() throws {
        let rig = try PictureViewRig()
        rig.view.show(PictureViewRig.picture(1))
        while eventually(within: 0.4, { rig.screen.waitingForRefresh > 0 }) {
            rig.screen.refresh(isSkipped: true)
            guard rig.screen.presentCount < 20 else { return XCTFail("一直在重画") }
        }
        XCTAssertEqual(rig.presented, [])
        rig.view.show(PictureViewRig.picture(2))
        // 机器忙的时候，上一张的最后一次重画可能这时才到。
        XCTAssertTrue(eventually {
            rig.screen.refresh()
            return rig.shownMarker == 2
        })
    }

    /// 统计的「每秒上屏多少张」和「上屏延迟」都从这里来，重画旧画面不能算进去。
    func testEachPictureIsReportedOnceWithTheTimeItReachedTheScreen() throws {
        let rig = try PictureViewRig()
        rig.view.show(PictureViewRig.picture(1))
        rig.drawAndRefresh(at: 12.345678)
        XCTAssertTrue(eventually { rig.presented == [1] })
        XCTAssertEqual(rig.presentedAt, [12_345_678])
        rig.window.setContentSize(CGSize(width: PictureViewRig.size.width + 20, height: PictureViewRig.size.height))
        XCTAssertTrue(eventually { rig.screen.waitingForRefresh > 0 }, "改了大小要重画")
        rig.settle()
        rig.view.show(PictureViewRig.picture(2))
        rig.drawAndRefresh(at: 14)
        XCTAssertTrue(eventually { rig.presented.count == 2 })
        XCTAssertEqual(rig.presented, [1, 2])
        XCTAssertEqual(rig.presentedAt, [12_345_678, 14_000_000])
    }

    /// 两张落进同一次刷新之后，后面每一张都得等前一张先上屏，延迟就一直多出一次刷新。
    /// 丢掉一张就能追回来，不能一直这样下去；丢的那张要是正好是最后一张，也得补上。
    func testPermanentExtraRefreshOfDelayIsWorkedOff() throws {
        for isLast in [false, true] {
            let rig = try PictureViewRig()
            var id = 1
            rig.view.show(PictureViewRig.picture(id))
            rig.drawAndRefresh()
            id += 1
            rig.view.show(PictureViewRig.picture(id))
            var lateCount = 0
            // 每次刷新前都已经有一张在排队，新来的只能等，一直到有一张等到了位置也不画。
            while rig.screen.unusedCount == 0 {
                lateCount += 1
                guard lateCount < 100 else { return XCTFail("一直晚一次刷新") }
                XCTAssertTrue(eventually { rig.screen.waitingForRefresh == 1 })
                id += 1
                rig.view.show(PictureViewRig.picture(id))
                XCTAssertTrue(eventually { rig.screen.blockedCalls == 1 })
                // 丢掉的那张过一会儿会补画。下一张要赶在它前面到，机器忙的时候从测试里送就来不及。
                if !isLast { rig.screen.onUnused = { [view = rig.view, next = PictureViewRig.picture(id + 1)] in view.show(next) } }
                usleep(3_000)
                rig.screen.refresh()
                XCTAssertTrue(eventually { rig.screen.waitingForRefresh == 1 || rig.screen.unusedCount == 1 })
            }
            XCTAssertGreaterThan(lateCount, 10, "偶尔等一次不算，不能急着丢画面")
            if !isLast {
                for step in 0..<5 {
                    id += 1
                    if step > 0 { rig.view.show(PictureViewRig.picture(id)) }
                    rig.drawAndRefresh()
                    XCTAssertEqual(rig.shownMarker, id, "追回来之后，下一次刷新就该看到")
                }
                XCTAssertTrue(eventually { rig.presented.last == id })
                XCTAssertGreaterThanOrEqual(rig.presented.count, id - 2, "只丢一张")
            } else {
                rig.drawAndRefresh()
            }
            XCTAssertEqual(rig.shownMarker, id)
        }
    }

    /// 会话结束时画面早就停了，也要能清掉。
    func testStoppedPictureCanStillBeCleared() throws {
        let rig = try PictureViewRig()
        rig.view.show(PictureViewRig.picture(0xFFFFFF))
        rig.drawAndRefresh()
        XCTAssertEqual(rig.shownMarker, 0xFFFFFF)
        rig.view.clear()
        rig.drawAndRefresh()
        let cleared = try XCTUnwrap(rig.screen.shown)
        // GPU 还没画完时读出来也是黑的，所以多看一会儿。
        XCTAssertFalse(eventually(within: 0.1) { PictureViewRig.pixel(cleared, 8, 8) != SIMD3(repeating: 0) })
        XCTAssertEqual(rig.view.pictureRect, .zero)
        rig.view.show(PictureViewRig.picture(3))
        rig.drawAndRefresh()
        XCTAssertEqual(rig.shownMarker, 3, "清空之后重新连上，要能接着显示")
    }

    /// 跟着视图一起销毁，记下是不是在主线程。
    private final class Witness: Sendable {
        let onEnd: @Sendable (Bool) -> Void
        init(onEnd: @escaping @Sendable (Bool) -> Void) { self.onEnd = onEnd }
        deinit { onEnd(Thread.isMainThread) }
    }

    /// 窗口关掉时解码线程还在送，画面队列正卡在等屏幕。最后放手的是解码线程，视图却只能在主线程销毁。
    func testViewCanBeClosedWhileTheDecoderIsStillShowing() throws {
        final class Tally: Sendable { let closed = Atomic(0), onMain = Atomic(0) }
        let tally = Tally(), rounds = 20
        for round in 1...rounds {
            weak var view: PictureView?, screen: FakeScreen?
            try autoreleasepool {
                let rig = try PictureViewRig()
                (view, screen) = (rig.view, rig.screen)
                objc_setAssociatedObject(rig.view, "witness", Witness { if $0 { tally.onMain.add(1, ordering: .relaxed) } }, .OBJC_ASSOCIATION_RETAIN)
                Thread.detachNewThread { [view = rig.view] in
                    var id = 0
                    while tally.closed.load(ordering: .acquiring) < round {
                        id += 1
                        view.show(PictureViewRig.picture(id))
                    }
                }
                XCTAssertTrue(eventually { rig.screen.blockedCalls > 0 })
                rig.window.contentView = nil
            }
            tally.closed.store(round, ordering: .releasing)
            screen?.isUnavailable = true
            XCTAssertTrue(eventually { view == nil && screen == nil }, "第 \(round) 轮没有放掉")
        }
        XCTAssertEqual(tally.onMain.load(ordering: .relaxed), rounds)
    }
}

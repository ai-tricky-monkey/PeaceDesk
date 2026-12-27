import AppKit
import PeaceDeskCore
import Synchronization
import XCTest
@testable import PeaceDeskHostKit

@MainActor
final class CaptureCursorTests: XCTestCase {
    private var tracker = CursorTracker()
    private var encodings = 0

    /// 一个假的光标，`name` 决定它长什么样。
    private func cursor(_ name: UInt8, hotSpot: CGPoint = .zero, isEncodable: Bool = true) -> CursorReading {
        .image(CursorFingerprint(hotSpot: hotSpot, size: CGSize(width: 16, height: 16), pixels: Data(repeating: name, count: 64))) {
            self.encodings += 1
            return isEncodable ? self.shape(name, hotSpot: hotSpot) : nil
        }
    }

    private func shape(_ name: UInt8, hotSpot: CGPoint = .zero) -> CursorShape {
        CursorShape(png: Data([name]), width: 16, height: 16, hotSpotX: hotSpot.x, hotSpotY: hotSpot.y)
    }

    // MARK: 什么时候报

    func testReportsTheSameShapeOnlyOnce() {
        XCTAssertEqual(tracker.change(from: cursor(1)), .shape(shape(1)), "开始时先报一次")
        for _ in 0..<100 { XCTAssertNil(tracker.change(from: cursor(1))) }
        XCTAssertEqual(encodings, 1, "没变就不要再编一遍")
        XCTAssertEqual(tracker.change(from: cursor(2)), .shape(shape(2)))
        XCTAssertEqual(tracker.change(from: cursor(2, hotSpot: CGPoint(x: 3, y: 4))), .shape(shape(2, hotSpot: CGPoint(x: 3, y: 4))), "只有热点不同也是另一个光标")
    }

    func testHiddenCursorComesBackWithoutEncodingAgain() {
        _ = tracker.change(from: cursor(1))
        XCTAssertEqual(tracker.change(from: .hidden), .hidden)
        XCTAssertNil(tracker.change(from: .hidden))
        XCTAssertEqual(tracker.change(from: cursor(1)), .shape(shape(1)))
        XCTAssertEqual(encodings, 1)
    }

    /// 偶尔读不到一次不算，连着读不到才改成录进画面。
    func testUnreadableCursorIsDrawnInThePictureInstead() {
        _ = tracker.change(from: cursor(1))
        for _ in 0..<10 {
            XCTAssertNil(tracker.change(from: .unreadable))
            XCTAssertNil(tracker.change(from: cursor(1)))
        }
        let changes = (0..<10).compactMap { _ in tracker.change(from: .unreadable) }
        XCTAssertEqual(changes, [.drawnInPicture])
        XCTAssertEqual(tracker.change(from: cursor(1)), .shape(shape(1)), "又读到了就改回来")
    }

    func testFailedEncodingIsRetried() {
        XCTAssertNil(tracker.change(from: cursor(1, isEncodable: false)))
        XCTAssertEqual(tracker.change(from: cursor(1)), .shape(shape(1)))
    }

    // MARK: 编成 PNG

    private func image(width: Int, height: Int, isNoise: Bool = false) -> CGImage {
        var seed: UInt64 = 1
        let bytes = (0..<width * height * 4).map { index -> UInt8 in
            guard isNoise else { return index % 4 == 3 ? 255 : 90 }
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return index % 4 == 3 ? 255 : UInt8(truncatingIfNeeded: seed >> 40)
        }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: CGDataProvider(data: Data(bytes) as CFData)!, decode: nil,
                       shouldInterpolate: false, intent: .defaultIntent)!
    }

    private func pixels(_ shape: CursorShape) throws -> CGSize {
        let picture = try XCTUnwrap(NSBitmapImageRep(data: shape.png))
        return CGSize(width: picture.pixelsWide, height: picture.pixelsHigh)
    }

    func testKeepsTwoPixelsPerPoint() throws {
        let shape = try XCTUnwrap(CursorShape(drawing: image(width: 56, height: 80), size: CGSize(width: 28, height: 40), hotSpot: CGPoint(x: 5, y: 6)))
        XCTAssertEqual([shape.width, shape.height, shape.hotSpotX, shape.hotSpotY], [28, 40, 5, 6])
        XCTAssertEqual(try pixels(shape), CGSize(width: 56, height: 80))
        let coarse = try XCTUnwrap(CursorShape(drawing: image(width: 28, height: 40), size: CGSize(width: 28, height: 40), hotSpot: .zero))
        XCTAssertEqual(try pixels(coarse), CGSize(width: 28, height: 40), "没有更清楚的就不放大")
        let fine = try XCTUnwrap(CursorShape(drawing: image(width: 280, height: 400), size: CGSize(width: 28, height: 40), hotSpot: .zero))
        XCTAssertEqual(try pixels(fine), CGSize(width: 56, height: 80))
    }

    func testShrinksHugeCursors() throws {
        let shape = try XCTUnwrap(CursorShape(drawing: image(width: 1_024, height: 512), size: CGSize(width: 512, height: 256), hotSpot: CGPoint(x: 100, y: 50)))
        XCTAssertEqual([shape.width, shape.height, shape.hotSpotX, shape.hotSpotY], [256, 128, 50, 25])
        XCTAssertLessThanOrEqual(try pixels(shape).width, 512)
    }

    /// 应用可以拿任何图当光标，压不动的也不能超过上限。
    func testCursorThatCompressesBadlyLosesResolutionNotSize() throws {
        let shape = try XCTUnwrap(CursorShape(drawing: image(width: 512, height: 512, isNoise: true), size: CGSize(width: 256, height: 256), hotSpot: .zero))
        XCTAssertLessThanOrEqual(shape.png.count, 256 << 10)
        XCTAssertEqual([shape.width, shape.height], [256, 256])
        XCTAssertGreaterThan(try pixels(shape).width, 128)
    }

    func testOddCursorsDoNotCrash() throws {
        let picture = image(width: 4, height: 4)
        for size in [.zero, CGSize(width: -1, height: 5), CGSize(width: CGFloat.nan, height: 5), CGSize(width: CGFloat.infinity, height: 5)] {
            XCTAssertNil(CursorShape(drawing: picture, size: size, hotSpot: .zero))
        }
        let thin = try XCTUnwrap(CursorShape(drawing: image(width: 1, height: 3_000), size: CGSize(width: 1, height: 3_000), hotSpot: CGPoint(x: -50, y: 9_000)))
        XCTAssertLessThanOrEqual(thin.height, 256)
        XCTAssertEqual([thin.hotSpotX, thin.hotSpotY], [0, thin.height], "热点不能落在图外面")
    }

    // MARK: 定时去看

    func testReadsTwiceASecondWhenNobodyTouchesTheMac() {
        var reads = 0
        let idle = Mutex(0.0)
        let system = CursorWatcher.System(read: { reads += 1; return self.cursor(1) }, idleTime: { idle.withLock { $0 } })
        let poller = CursorPoller(system: system) { _ in }
        // 每 50 ms 一次，共 5 秒。
        for _ in 0..<100 { poller.tick() }
        XCTAssertEqual(reads, 100)
        idle.withLock { $0 = 30 }
        reads = 0
        for _ in 0..<100 { poller.tick() }
        XCTAssertEqual(reads, 10)
        idle.withLock { $0 = 0 }
        reads = 0
        poller.tick()
        XCTAssertEqual(reads, 1, "一动就马上看")
    }

    func testFirstLookDoesNotWaitEvenWhenIdle() {
        let changes = Mutex<[CursorState]>([])
        let poller = CursorPoller(system: CursorWatcher.System(read: { self.cursor(1) }, idleTime: { 3_600 })) { change in changes.withLock { $0.append(change) } }
        poller.tick()
        XCTAssertEqual(changes.withLock { $0 }, [.shape(shape(1))])
    }

    func testStartReportsThenStopStaysQuiet() {
        let name = Mutex<UInt8>(1), changes = Mutex<[CursorState]>([])
        let watcher = CursorWatcher(system: CursorWatcher.System(read: { self.cursor(name.withLock { $0 }) }, idleTime: { 0 }))
        func eventually(_ expected: [CursorState]) {
            let deadline = Date.now + 5
            while changes.withLock({ $0 }) != expected, Date.now < deadline { RunLoop.main.run(until: .now + 0.01) }
            XCTAssertEqual(changes.withLock { $0 }, expected)
        }
        watcher.start { change in changes.withLock { $0.append(change) } }
        eventually([.shape(shape(1))])
        name.withLock { $0 = 2 }
        eventually([.shape(shape(1)), .shape(shape(2))])
        // 重新开始要再报一次现在的样子，也不能有两个定时器一起报。
        watcher.start { change in changes.withLock { $0.append(change) } }
        eventually([.shape(shape(1)), .shape(shape(2)), .shape(shape(2))])
        watcher.stop()
        name.withLock { $0 = 3 }
        RunLoop.main.run(until: .now + 0.15)
        XCTAssertEqual(changes.withLock { $0.count }, 3)
    }

    /// 真的读一次本机的光标。没有图形会话的机器上读不到，不算错。
    func testReadsTheRealCursor() throws {
        guard case .image(let fingerprint, let encode) = CursorWatcher.System.live.read() else { throw XCTSkip("现在读不到光标") }
        XCTAssertFalse(fingerprint.pixels.isEmpty)
        let shape = try XCTUnwrap(encode())
        XCTAssertEqual(shape.width, fingerprint.size.width, accuracy: 0.01)
        XCTAssertEqual(try pixels(shape).width, (shape.width * 2).rounded(), accuracy: 1)
        XCTAssertGreaterThanOrEqual(CursorWatcher.System.live.idleTime(), 0)
    }
}

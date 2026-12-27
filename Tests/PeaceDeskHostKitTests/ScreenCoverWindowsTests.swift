import AppKit
import XCTest
@testable import PeaceDeskHostKit

/// 窗口真的建出来，但从不显示：显示和收起都换成了记一笔。
@MainActor final class ScreenCoverWindowsTests: XCTestCase {
    @MainActor private final class FakeScreens {
        var frames: [NSRect]
        var refusesToShow = false
        /// 正在屏幕上的，按显示的先后。
        private(set) var shown: [NSWindow] = []
        /// 每一步之后，每块屏都盖着没有。
        private(set) var wasEverUncovered = false
        private(set) var windows: ScreenCoverWindows!

        init(_ frames: [NSRect]) {
            self.frames = frames
            _ = NSApplication.shared
            windows = ScreenCoverWindows(system: .init(
                screens: { [unowned self] in self.frames },
                present: { [unowned self] in if !refusesToShow { shown.append($0) } },
                isPresented: { [unowned self] window in shown.contains { $0 === window } },
                dismiss: { [unowned self] window in
                    // 拆旧的之前，新的要已经盖好。
                    if !self.frames.allSatisfy({ frame in shown.contains { $0.frame == frame } }) { wasEverUncovered = true }
                    shown.removeAll { $0 === window }
                    window.close()
                }))
        }
    }

    private static let builtIn = NSRect(x: 0, y: 0, width: 1_728, height: 1_117), external = NSRect(x: 1_728, y: -200, width: 2_560, height: 1_440)

    func testEveryScreenGetsABlackWindowAndALargerOneBehindIt() throws {
        let screens = FakeScreens([Self.builtIn, Self.external])
        let windows = try XCTUnwrap(screens.windows.refresh(minute: 0))
        XCTAssertEqual(Set(windows), Set(screens.shown.map { CGWindowID($0.windowNumber) }))
        XCTAssertEqual(windows.count, 4)
        XCTAssertEqual(Set(windows).count, 4)
        for screen in [Self.builtIn, Self.external] {
            let front = try XCTUnwrap(screens.shown.first { $0.frame == screen }), behind = try XCTUnwrap(screens.shown.first { $0.frame != screen && $0.frame.contains(screen) && $0.frame.midX == screen.midX })
            XCTAssertEqual(front.level.rawValue, Int(CGShieldingWindowLevel()))
            XCTAssertEqual(behind.level.rawValue, front.level.rawValue - 1)
            XCTAssertGreaterThan(behind.frame.width, screen.width * 1.29, "锁屏的动画会把窗口缩小，不能露边")
            XCTAssertGreaterThan(behind.frame.height, screen.height * 1.29)
        }
        for window in screens.shown {
            XCTAssertTrue(window.ignoresMouseEvents, "远程的点击要穿得过去")
            XCTAssertFalse(window.canBecomeKey || window.canBecomeMain || window.canHide || window.hidesOnDeactivate || window.isOpaque)
            XCTAssertEqual(window.backgroundColor, .black)
            XCTAssertTrue(window.collectionBehavior.isSuperset(of: [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]))
        }
        XCTAssertNil(screens.windows.refresh(minute: 0), "没换过就不用再说一遍")
        let notes = screens.shown.flatMap { $0.contentView?.subviews ?? [] }.compactMap { $0 as? ScreenCoverNote }
        XCTAssertEqual(notes.count, 2, "每块屏一行字，垫在后面的那层没有")
        let places = notes.map(\.frame)
        XCTAssertNil(screens.windows.refresh(minute: 1), "字挪了地方，窗口没换")
        XCTAssertTrue(zip(notes, places).allSatisfy { $0.frame.origin != $1.origin && $0.frame.size == $1.size })
    }

    /// 正好是 1 的话，系统会当底下的应用都被挡住了，它们不再画，远程的画面就停了。
    func testIsNearlyInvisibleFirstAndNeverFullyOpaque() {
        let screens = FakeScreens([Self.builtIn])
        _ = screens.windows.refresh(minute: 0)
        for window in screens.shown { XCTAssertEqual(window.alphaValue, 0.001, accuracy: 0.000_1) }
        XCTAssertTrue(screens.windows.show())
        screens.frames.append(Self.external)
        XCTAssertEqual(screens.windows.refresh(minute: 0)?.count, 4)
        for window in screens.shown {
            XCTAssertLessThan(window.alphaValue, 1)
            XCTAssertEqual(window.alphaValue, 0.999_9, accuracy: 0.000_05, "后来接上的屏，一出现就要是黑的")
        }
    }

    func testNewScreensAreCoveredBeforeOldWindowsGo() {
        let screens = FakeScreens([Self.builtIn, Self.external])
        _ = screens.windows.refresh(minute: 0)
        XCTAssertTrue(screens.windows.show())
        // 换了分辨率，另一块拔掉了。
        screens.frames = [NSRect(x: 0, y: 0, width: 1_512, height: 982)]
        XCTAssertEqual(screens.windows.refresh(minute: 0)?.count, 2)
        XCTAssertEqual(screens.shown.count, 2)
        XCTAssertFalse(screens.wasEverUncovered)
        // 屏都熄了又回来。
        screens.frames = []
        XCTAssertEqual(screens.windows.refresh(minute: 0), [])
        XCTAssertFalse(screens.windows.show(), "一块屏都没有，说不上遮住了")
        screens.frames = [Self.builtIn]
        XCTAssertEqual(screens.windows.refresh(minute: 0)?.count, 2)
        XCTAssertTrue(screens.windows.show())
    }

    func testSaysSoWhenAScreenCouldNotBeCovered() {
        let screens = FakeScreens([Self.builtIn])
        screens.refusesToShow = true
        _ = screens.windows.refresh(minute: 0)
        XCTAssertFalse(screens.windows.show())
        screens.refusesToShow = false
        XCTAssertNotNil(screens.windows.refresh(minute: 0), "过一会儿再试")
        XCTAssertTrue(screens.windows.show())
        XCTAssertEqual(screens.shown.count, 2)
    }

    // MARK: 黑幕上的字

    /// 把黑幕连字画成一张图，不经过屏幕。
    private func picture(minute: Int, size: NSSize) throws -> NSBitmapImageRep {
        let screen = NSView(frame: NSRect(origin: .zero, size: size)), note = ScreenCoverNote()
        screen.addSubview(note)
        note.move(minute: minute)
        let image = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height), bitsPerSample: 8, samplesPerPixel: 4,
                                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: image))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        NSColor.black.setFill()
        screen.bounds.fill()
        context.cgContext.translateBy(x: note.frame.minX, y: note.frame.minY)
        note.draw(note.bounds)
        return image
    }

    /// 有字的那一块，左下角是原点；最亮的地方有多亮。
    private func text(in image: NSBitmapImageRep) throws -> (frame: NSRect, brightness: Double) {
        let data = try XCTUnwrap(image.bitmapData)
        var (minX, minY, maxX, maxY, brightest) = (Int.max, Int.max, -1, -1, 0)
        for y in 0..<image.pixelsHigh {
            for x in 0..<image.pixelsWide {
                let value = Int(data[y * image.bytesPerRow + x * 4 + 1])
                guard value > 24 else { continue }
                (minX, maxX, minY, maxY, brightest) = (min(minX, x), max(maxX, x), min(minY, y), max(maxY, y), max(brightest, value))
            }
        }
        XCTAssertGreaterThan(maxX, 0, "没有字")
        return (NSRect(x: minX, y: image.pixelsHigh - 1 - maxY, width: maxX - minX, height: maxY - minY), Double(brightest) / 255)
    }

    /// 暗、小，在中间偏下；每过一分钟挪几个点，免得烧屏。
    func testNoteIsDimSmallAndMoves() throws {
        for size in [NSSize(width: 1_470, height: 956), NSSize(width: 2_560, height: 1_440)] {
            var origins: [NSPoint] = []
            for minute in 0..<9 {
                let (frame, brightness) = try text(in: picture(minute: minute, size: size))
                XCTAssertEqual(frame.midX, size.width / 2, accuracy: 12)
                XCTAssertLessThan(frame.maxY, size.height / 2)
                XCTAssertGreaterThan(frame.minY, size.height / 4)
                XCTAssertLessThan(frame.height, 60)
                XCTAssertLessThan(brightness, 0.5)
                XCTAssertGreaterThan(brightness, 0.3, "太暗就没人看得见了")
                origins.append(frame.origin)
            }
            XCTAssertEqual(Set(origins.map { "\($0)" }).count, 8)
            XCTAssertEqual(origins.first, origins.last)
            for (one, next) in zip(origins, origins.dropFirst()) { XCTAssertLessThan(hypot(one.x - next.x, one.y - next.y), 15, "只挪几个点") }
        }
    }

    /// 要看图时设 `PEACEDESK_SHOTS=<目录>`。
    func testNoteScreenshot() throws {
        guard let folder = ProcessInfo.processInfo.environment["PEACEDESK_SHOTS"] else { return }
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let image = try picture(minute: 0, size: NSSize(width: 1_470, height: 956))
        try XCTUnwrap(image.converting(to: .sRGB, renderingIntent: .default)?.representation(using: .png, properties: [:])).write(to: URL(filePath: folder).appending(path: "screen-cover.png"))
    }
}

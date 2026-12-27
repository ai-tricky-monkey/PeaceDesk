import AppKit
import PeaceDeskMedia
import Metal
import QuartzCore
import XCTest
@testable import PeaceDeskControlKit

/// 画面在窗口里的位置，以及窗口和画面变化之后的重画。
@MainActor final class PictureViewLayoutTests: XCTestCase {
    /// 屏幕上不是黑色的那一块，按像素。
    private func visibleArea(of texture: any MTLTexture) -> CGRect {
        var pixels = [UInt32](repeating: 0, count: texture.width * texture.height)
        texture.getBytes(&pixels, bytesPerRow: texture.width * 4, from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0)
        var left = Int.max, right = -1, top = Int.max, bottom = -1
        for y in 0..<texture.height {
            for x in 0..<texture.width where pixels[y * texture.width + x] & 0xFFFFFF != 0 { (left, right, top, bottom) = (min(left, x), max(right, x), min(top, y), max(bottom, y)) }
        }
        return right < 0 ? .zero : CGRect(x: left, y: top, width: right - left + 1, height: bottom - top + 1)
    }

    /// 鼠标位置按 `pictureRect` 换算成被控机上的位置，它和真正画出来的差一点，点击就会偏。
    func testPictureRectIsWhereThePictureReallyIs() throws {
        for (view, scale, picture) in [
            (CGSize(width: 400, height: 300), 2.0, (1_600, 900)), (CGSize(width: 400, height: 300), 1, (1_280, 800)), (CGSize(width: 333, height: 517), 2, (1_600, 900)),
            (CGSize(width: 400, height: 300), 2, (450, 800)), (CGSize(width: 801, height: 501), 1, (800, 500)), (CGSize(width: 300, height: 200), 2, (600, 400)),
            (CGSize(width: 403, height: 304), 2, (800, 600)), (CGSize(width: 805, height: 509), 1, (800, 500)),
        ] {
            let rig = try PictureViewRig(size: view)
            rig.window.scale = scale
            rig.post(NSWindow.didChangeScreenNotification)
            rig.view.show(try PictureViewRig.flat(picture.0, picture.1))
            XCTAssertTrue(eventually { rig.view.pictureRect != .zero && rig.screen.waitingForRefresh > 0 })
            let expected = rig.view.pictureRect.applying(CGAffineTransform(scaleX: scale, y: scale))
            var drawn = CGRect.zero
            // 机器忙时 GPU 可能还没画完，读到的是半张，要等一下。
            _ = eventually {
                rig.screen.refresh()
                drawn = rig.screen.shown.map(self.visibleArea) ?? .zero
                return drawn == expected
            }
            XCTAssertEqual(expected, drawn, "\(view) 倍率 \(scale) 画面 \(picture)")
            XCTAssertEqual(rig.screen.shown?.width, Int(view.width * scale))
        }
    }

    /// 被控端换分辨率、窗口改大小时，记着旧位置的一方要知道。
    func testPictureRectChangesAreAnnounced() throws {
        let rig = try PictureViewRig(size: CGSize(width: 400, height: 300))
        var announced: [CGRect] = []
        rig.view.onPictureRectChange = { announced.append($0) }
        rig.view.show(try PictureViewRig.flat(800, 400, id: 1))
        XCTAssertTrue(eventually { announced == [CGRect(x: 0, y: 50, width: 400, height: 200)] }, "\(announced)")
        rig.view.show(try PictureViewRig.flat(800, 400, id: 2))
        rig.view.show(try PictureViewRig.flat(600, 600, id: 3))
        XCTAssertTrue(eventually { announced.count == 2 })
        XCTAssertEqual(announced.last, CGRect(x: 50, y: 0, width: 300, height: 300))
        rig.window.setContentSize(CGSize(width: 200, height: 200))
        XCTAssertEqual(announced.last, CGRect(x: 0, y: 0, width: 200, height: 200))
        rig.view.clear()
        XCTAssertEqual(announced.last, .zero)
        XCTAssertEqual(announced.count, 4)
        XCTAssertEqual(announced.last, rig.view.pictureRect)
    }

    /// 画面停着不动时，这些事发生后都不会有新画面来，得自己重画一次。
    func testStillPictureIsRedrawnAfterTheWindowChanges() throws {
        let rig = try PictureViewRig()
        rig.view.show(PictureViewRig.picture(9))
        rig.drawAndRefresh()
        let changes: [(String, CGSize, () -> Void)] = [
            ("改大小", CGSize(width: 640, height: 400), { rig.window.setContentSize(CGSize(width: 640, height: 400)) }),
            ("倍率变成 2", CGSize(width: 1_280, height: 800), { rig.window.scale = 2; rig.view.viewDidChangeBackingProperties() }),
            ("移到另一块屏", CGSize(width: 640, height: 400), { rig.window.scale = 1; rig.post(NSWindow.didChangeScreenNotification) }),
            ("显示器参数变化", CGSize(width: 640, height: 400), { NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp) }),
            ("显示器睡醒", CGSize(width: 640, height: 400), {
                NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.screensDidWakeNotification, object: NSWorkspace.shared)
            }),
            ("回到 1:1", PictureViewRig.size, { rig.window.setContentSize(PictureViewRig.size) }),
        ]
        for (name, size, change) in changes {
            let before = rig.screen.presentCount
            change()
            rig.settle()
            XCTAssertGreaterThan(rig.screen.presentCount, before, "\(name)之后没有重画")
            let shown = try XCTUnwrap(rig.screen.shown)
            XCTAssertEqual(CGSize(width: shown.width, height: shown.height), size, name)
            XCTAssertNotEqual(visibleArea(of: shown), .zero, name)
        }
        XCTAssertEqual(rig.shownMarker, 9)
        XCTAssertEqual(rig.presented, [9], "重画不算新画面")
    }

    /// 拖动窗口边缘时尺寸每几毫秒变一次，每次等屏幕的工夫尺寸就又变了。不能因此一直画不成，整个拖动过程画面都停着。
    func testPictureKeepsMovingWhileTheWindowIsBeingResized() throws {
        let rig = try PictureViewRig()
        rig.view.show(PictureViewRig.picture(1))
        rig.drawAndRefresh()
        rig.screen.onRequest = { [window = rig.window] in
            DispatchQueue.main.sync { window.setContentSize(CGSize(width: window.frame.width + 1, height: window.frame.height + 1)) }
        }
        for id in 2...6 {
            rig.view.show(PictureViewRig.picture(id))
            XCTAssertTrue(eventually(within: 1) {
                rig.screen.refresh()
                return rig.presented.last == id
            }, "第 \(id) 张一直没有出来")
        }
        rig.screen.onRequest = nil
        rig.settle()
        XCTAssertEqual(rig.screen.shown?.width, Int(rig.window.frame.width), "停下后要按最后的尺寸重画")
    }

    /// 等屏幕的工夫被控端换成了 HDR，按 SDR 要来的那张就不能用了。
    func testPictureThatTurnsHDRWhileWaitingIsDrawnInItsOwnFormat() throws {
        let rig = try PictureViewRig()
        rig.view.show(PictureViewRig.picture(1))
        rig.drawAndRefresh()
        rig.screen.onRequest = { [screen = rig.screen, view = rig.view] in
            screen.onRequest = nil
            view.show(PictureViewRig.picture(3, color: .hdr))
        }
        rig.view.show(PictureViewRig.picture(2))
        rig.drawAndRefresh()
        XCTAssertEqual(rig.screen.shown?.pixelFormat, .rgb10a2Unorm)
        XCTAssertEqual(rig.shownMarker, 3)
    }

    /// 窗口被遮住时系统不收画面，硬画每次要白等一秒；露出来时要直接是最新的一张。
    func testCoveredWindowDrawsNothingAndCatchesUpWhenUncovered() throws {
        let rig = try PictureViewRig()
        rig.view.show(PictureViewRig.picture(1))
        rig.drawAndRefresh()
        func setShowing(_ isShowing: Bool) {
            rig.window.isShowing = isShowing
            rig.post(NSWindow.didChangeOcclusionStateNotification)
        }
        let covers: [(String, () -> Void, () -> Void)] = [
            ("被遮住", { setShowing(false) }, { setShowing(true) }),
            ("视图隐藏", { rig.view.isHidden = true }, { rig.view.isHidden = false }),
            ("移出窗口", { rig.window.contentView = nil }, { rig.window.contentView = rig.view }),
        ]
        var id = 1
        for (name, cover, uncover) in covers {
            cover()
            rig.settle()
            let before = rig.screen.presentCount
            for _ in 0..<10 {
                id += 1
                rig.view.show(PictureViewRig.picture(id))
            }
            XCTAssertFalse(eventually(within: 0.05) { rig.screen.presentCount > before || rig.screen.blockedCalls > 0 }, "\(name)时还在画")
            uncover()
            rig.settle()
            XCTAssertEqual(rig.shownMarker, id, "\(name)之后没有补上最新一张")
        }
    }

    /// 别的窗口被遮住和这个视图无关。
    func testOtherWindowsAreIgnored() throws {
        let rig = try PictureViewRig(), other = try PictureViewRig()
        rig.view.show(PictureViewRig.picture(1))
        rig.drawAndRefresh()
        let before = rig.screen.presentCount
        other.post(NSWindow.didChangeOcclusionStateNotification)
        XCTAssertFalse(eventually(within: 0.05) { rig.screen.presentCount > before })
    }

    /// 像素格式和色彩空间不跟着换，HDR 画面会发灰，换回来的 SDR 画面会过曝。
    func testLayerFollowsThePictureBetweenStandardAndHDR() throws {
        let rig = try PictureViewRig()
        for (id, color) in [PictureColor.standard, .hdr, .hdr, .standard, .hdr].enumerated() {
            rig.view.show(PictureViewRig.picture(id + 1, color: color))
            rig.drawAndRefresh()
            XCTAssertEqual(rig.screen.shown?.pixelFormat, color.textureFormat)
            XCTAssertEqual(rig.screen.colorspace?.name, color == .hdr ? CGColorSpace.itur_2100_PQ : CGColorSpace.sRGB)
            XCTAssertTrue(eventually { rig.screen.wantsExtendedDynamicRangeContent == (color == .hdr) }, "第 \(id) 张")
        }
        rig.view.clear()
        rig.drawAndRefresh()
        XCTAssertFalse(rig.screen.wantsExtendedDynamicRangeContent, "没有画面时不必让屏幕维持高亮度")
        XCTAssertEqual(rig.screen.pixelFormat, .bgra8Unorm)
    }

    func testMouseEventsPassThroughToWhateverHandlesInput() throws {
        let rig = try PictureViewRig()
        XCTAssertNil(rig.view.hitTest(NSPoint(x: 100, y: 100)))
        XCTAssertTrue(rig.view.isFlipped, "pictureRect 按左上角原点")
        XCTAssertFalse(rig.view.acceptsFirstResponder)
    }
}

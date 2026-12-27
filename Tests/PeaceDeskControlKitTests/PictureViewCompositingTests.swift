import AppKit
import PeaceDeskMedia
import Metal
import QuartzCore
import XCTest
@testable import PeaceDeskControlKit

/// 用真的 CAMetalLayer 走完整条路，再由系统离屏合成，看最后落到屏幕上的是什么颜色。
@MainActor final class PictureViewCompositingTests: XCTestCase {
    /// 一个从不显示的窗口，和把它的图层画进纹理的合成器。
    @MainActor private final class Stage {
        let view: PictureView, window: HiddenWindow
        private let device = MTLCreateSystemDefaultDevice()!, queue: any MTLCommandQueue, target: any MTLTexture, renderer: CARenderer

        init(width: Int, height: Int) throws {
            view = try PictureView()
            window = HiddenWindow(contentRect: CGRect(x: 0, y: 0, width: width, height: height), styleMask: [.borderless], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = view
            queue = device.makeCommandQueue()!
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: width, height: height, mipmapped: false)
            descriptor.usage = [.renderTarget, .shaderRead]
            descriptor.storageMode = .shared
            target = device.makeTexture(descriptor: descriptor)!
            // 线性、不截断的 sRGB：1 就是桌面的白，超过 1 的是高光。
            renderer = CARenderer(mtlTexture: target, options: [kCARendererColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!, kCARendererMetalCommandQueue: queue])
        }

        /// 合成一次，按从上到下、从左到右返回每个像素。
        func composite() -> [SIMD4<Float16>] {
            // 窗口的图层树要到第一次布局才搭好，之后根图层才不再变。
            window.layoutIfNeeded()
            var root: CALayer = view.layer!
            while let parent = root.superlayer { root = parent }
            renderer.layer = root
            renderer.bounds = root.bounds
            CATransaction.flush()
            renderer.beginFrame(atTime: CACurrentMediaTime(), timeStamp: nil)
            renderer.addUpdate(renderer.bounds)
            renderer.render()
            renderer.endFrame()
            let commands = queue.makeCommandBuffer()!
            commands.commit()
            commands.waitUntilCompleted()
            var pixels = [SIMD4<Float16>](repeating: .zero, count: target.width * target.height)
            target.getBytes(&pixels, bytesPerRow: target.width * 8, from: MTLRegionMake2D(0, 0, target.width, target.height), mipmapLevel: 0)
            return (0..<target.height).reversed().flatMap { pixels[$0 * target.width..<($0 + 1) * target.width] }
        }
    }

    private func encoded(_ linear: Float16) -> Double {
        let value = Double(linear)
        return 255 * (value <= 0.0031308 ? 12.92 * value : 1.055 * pow(value, 1 / 2.4) - 0.055)
    }

    /// 上下颠倒、色彩空间写错、黑边多一个像素，都会在这里露出来。
    func testStandardPictureIsShownWithTheSameValuesItWasDrawnWith() throws {
        let stage = try Stage(width: 480, height: 360), picture = PictureViewRig.picture(0xA5A5A5)
        stage.view.show(picture)
        let renderer = try PictureRenderer(), descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 480, height: 360, mipmapped: false)
        descriptor.usage = .renderTarget
        descriptor.storageMode = .shared
        let expected = try XCTUnwrap(renderer.device.makeTexture(descriptor: descriptor)), commands = try renderer.draw(picture.frame.pixels, into: expected)
        commands.commit()
        commands.waitUntilCompleted()
        var wrong = -1
        XCTAssertTrue(eventually {
            let shown = stage.composite()
            wrong = stride(from: 0, to: shown.count, by: 7).count { index in
                let wanted = PictureViewRig.pixel(expected, index % 480, index / 480)
                return (0..<3).contains { abs(self.encoded(shown[index][$0]) - Double(wanted[$0])) > 0.6 }
            }
            return wrong == 0
        }, "有 \(wrong) 个像素不一样")
        XCTAssertEqual(stage.view.pictureRect, CGRect(x: 0, y: 20, width: 480, height: 320))
    }

    /// 拖动窗口边缘时新画面总要晚一点才画好。这一瞬间旧画面可以小一点，但不能压扁。
    func testOldPictureKeepsItsProportionsUntilTheNewOneIsDrawn() throws {
        let stage = try Stage(width: 480, height: 360)
        stage.view.show(try PictureViewRig.flat(480, 360, level: 235))
        XCTAssertTrue(eventually { stage.composite()[20 * 480 + 120].x > 0.9 })
        // 遮住窗口，让它没有机会重画。
        stage.window.isShowing = false
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: stage.window)
        stage.window.setContentSize(CGSize(width: 240, height: 360))
        XCTAssertTrue(eventually {
            let shown = stage.composite()
            return shown[180 * 480 + 120].x > 0.9 && shown[45 * 480 + 120].x < 0.01 && shown[315 * 480 + 120].x < 0.01
        }, "上下应当留黑")
    }

    /// 被控机的白色按 100 尼特采集，要和本机窗口的白色一样亮；高光要比它亮得多。
    /// 让系统按元数据压缩高光的话，整个桌面会一起变暗。
    func testHDRKeepsDesktopWhiteAndLetsHighlightsThrough() throws {
        let stage = try Stage(width: 64, height: 48)
        func level(nits: Double) -> Int {
            let y = pow(nits / 10_000, 2_610.0 / 16_384), pq = pow((3_424.0 / 4_096 + 2_413.0 / 128 * y) / (1 + 2_392.0 / 128 * y), 2_523.0 / 32)
            return Int((64 + 876 * pq).rounded())
        }
        for (id, nits) in [100.0, 1_000, 10].enumerated() {
            stage.view.show(try PictureViewRig.flat(64, 48, level: level(nits: nits), color: .hdr, id: id))
            var shown = SIMD4<Float16>.zero
            XCTAssertTrue(eventually {
                shown = stage.composite()[24 * 64 + 32]
                return (0..<3).allSatisfy { abs(Double(shown[$0]) - nits / 100) < nits / 100 * 0.02 }
            }, "\(nits) 尼特合成后是 \(shown)")
        }
        stage.view.show(try PictureViewRig.flat(64, 48, level: 235, id: 9))
        XCTAssertTrue(eventually { (0..<3).allSatisfy { [pixel = stage.composite()[24 * 64 + 32]] in abs(Double(pixel[$0]) - 1) < 0.01 } }, "换回 SDR 后白色要正好是 1")
    }
}

import CoreVideo
import PeaceDeskMedia
import Metal
import XCTest

final class RenderScalingTests: XCTestCase {
    /// 杂乱但每次相同的亮度，偏一个像素就对不上。
    private static func noise(_ x: Int, _ y: Int) -> Int { 16 + (x &* 73 &+ y &* 151 &+ (x ^ y) &* 37) % 220 }
    private static func shown(_ luma: Double) -> Double { min(255, max(0, (luma - 16) / 219 * 255)) }

    private func noisePicture(_ width: Int, _ height: Int) throws -> CVPixelBuffer {
        try CVPixelBuffer.painted(width: width, height: height, luma: Self.noise, chroma: { _, _ in (128, 128) })
    }

    /// 按盖住的面积平均，直接照定义算。
    private func averaged(_ luma: (Int, Int) -> Int, x: ClosedRange<Double>, y: ClosedRange<Double>) -> Double {
        var sum = 0.0, total = 0.0
        for row in Int(y.lowerBound)..<Int(y.upperBound.rounded(.up)) {
            for column in Int(x.lowerBound)..<Int(x.upperBound.rounded(.up)) {
                let covered = (min(x.upperBound, Double(column + 1)) - max(x.lowerBound, Double(column))) * (min(y.upperBound, Double(row + 1)) - max(y.lowerBound, Double(row)))
                sum += covered * Double(luma(column, row))
                total += covered
            }
        }
        return sum / total
    }

    /// 被控端按这边的像素数出画面时，每个像素都要原样显示。
    func testEveryPixelIsExactAtFullSize() throws {
        let bench = try RenderBench(), picture = try noisePicture(640, 360)
        for (width, height, left, top) in [(640, 360, 0, 0), (640, 401, 0, 20), (655, 360, 7, 0)] {
            let result = try bench.render(picture, width: width, height: height)
            let wrong = (0..<360).reduce(0) { count, y in
                count + (0..<640).count { result[left + $0, top + y] != SIMD3(repeating: Int(Self.shown(Double(Self.noise($0, y))).rounded())) }
            }
            XCTAssertEqual(wrong, 0, "目标 \(width)×\(height)")
        }
    }

    /// 只在四个邻近像素之间取值的话，缩小一半以上时有的笔画会整条消失。
    func testShrinkingAveragesEverythingACoveredPixelStandsFor() throws {
        let bench = try RenderBench(), picture = try noisePicture(240, 160)
        for (width, height) in [(120, 80), (90, 60), (48, 32), (201, 134)] {
            let result = try bench.render(picture, width: width, height: height), scale = 240 / Double(width)
            for y in 0..<height {
                for x in 0..<width {
                    let expected = averaged(Self.noise, x: Double(x) * scale...min(240, Double(x + 1) * scale), y: Double(y) * scale...min(160, Double(y + 1) * scale))
                    guard abs(Double(result[x, y].x) - Self.shown(expected)) > 1 else { continue }
                    return XCTFail("缩到 \(width)×\(height)，(\(x),\(y)) 应为 \(Self.shown(expected))，实际 \(result[x, y].x)")
                }
            }
        }
    }

    /// 放大后均匀变化的地方仍然均匀，说明没有整体偏移半个像素，也没有把边缘拉花。
    func testEnlargingKeepsAnEvenGradientEvenAndInPlace() throws {
        let picture = try CVPixelBuffer.painted(width: 100, height: 60, luma: { x, y in 20 + x + y }, chroma: { _, _ in (128, 128) })
        for scale in [1.5, 2, 3.2] {
            let result = try RenderBench().render(picture, width: Int(100 * scale), height: Int(60 * scale))
            for y in Int(3 * scale)..<Int(57 * scale) {
                for x in Int(3 * scale)..<Int(97 * scale) {
                    let expected = Self.shown(20 + (Double(x) + 0.5) / scale - 0.5 + (Double(y) + 0.5) / scale - 0.5)
                    guard abs(Double(result[x, y].y) - expected) > 1 else { continue }
                    return XCTFail("放大 \(scale) 倍，(\(x),\(y)) 应为 \(expected)，实际 \(result[x, y].y)")
                }
            }
        }
    }

    /// 放大后的黑白分界仍要陡，不能糊成一大片。
    func testEnlargingKeepsEdgesSharperThanPlainInterpolation() throws {
        let picture = try CVPixelBuffer.painted(width: 40, height: 8, luma: { x, _ in x < 20 ? 60 : 200 }, chroma: { _, _ in (128, 128) })
        let result = try RenderBench().render(picture, width: 160, height: 32), low = Self.shown(60), high = Self.shown(200)
        let share = (76..<84).map { (Double(result[$0, 16].y) - low) / (high - low) }
        XCTAssertEqual(share[3] + share[4], 1, accuracy: 0.02, "分界要留在正中间")
        XCTAssertGreaterThan(share[4] - share[3], 0.27, "线性插值每个像素只能变 0.25")
    }

    /// 鼠标位置按 `placement` 换算，画的位置和它差一点，点击就会偏。
    func testBlackBarsAreExactlyWherePlacementSays() throws {
        let bench = try RenderBench(), white = ColorCode(grey: 1, format: CVPixelBuffer.videoRange)
        for (width, height, targetWidth, targetHeight) in [
            (320, 200, 640, 480), (320, 200, 500, 200), (320, 200, 333, 517), (320, 200, 123, 77), (200, 320, 640, 480),
            (200, 320, 97, 301), (322, 202, 101, 100), (2, 2, 77, 31), (640, 4, 100, 100), (4, 640, 100, 100),
        ] {
            let picture = try CVPixelBuffer.blocks(columns: width / 2, rows: height / 2) { _, _ in white }
            let area = PictureRenderer.placement(of: CGSize(width: width, height: height), in: CGSize(width: targetWidth, height: targetHeight))
            let result = try bench.render(picture, width: targetWidth, height: targetHeight), name = "\(width)×\(height) 放进 \(targetWidth)×\(targetHeight)"
            for y in 0..<targetHeight {
                for x in 0..<targetWidth where result[x, y] != SIMD3(repeating: area.contains(CGPoint(x: x, y: y)) ? 255 : 0) {
                    return XCTFail("\(name)：(\(x),\(y)) 是 \(result[x, y])，画面应在 \(area)")
                }
            }
            XCTAssertEqual(area, area.integral, name)
            XCTAssertTrue(area.width == CGFloat(targetWidth) || area.height == CGFloat(targetHeight), "\(name)：至少有一个方向要占满")
            XCTAssertLessThanOrEqual(abs(area.minX - (CGFloat(targetWidth) - area.maxX)), 1, "\(name)：左右要居中")
            XCTAssertLessThanOrEqual(abs(area.minY - (CGFloat(targetHeight) - area.maxY)), 1, "\(name)：上下要居中")
            let exact = min(CGFloat(targetWidth) / CGFloat(width), CGFloat(targetHeight) / CGFloat(height))
            XCTAssertEqual(area.width, max(1, CGFloat(width) * exact), accuracy: 0.5, name)
            XCTAssertEqual(area.height, max(1, CGFloat(height) * exact), accuracy: 0.5, name)
        }
    }

    /// 编码器只收偶数尺寸，窗口却可以是奇数像素。为了补满一个像素而整张重新插值，所有的字都会变糊。
    func testPictureAPixelSmallerThanTheTargetIsNotStretched() throws {
        let bench = try RenderBench(), picture = try noisePicture(320, 200)
        for (width, height) in [(321, 201), (322, 202)] {
            XCTAssertEqual(PictureRenderer.placement(of: CGSize(width: 320, height: 200), in: CGSize(width: width, height: height)).size, CGSize(width: 320, height: 200))
            let result = try bench.render(picture, width: width, height: height), left = (width - 320) / 2, top = (height - 200) / 2
            XCTAssertEqual(result[left + 100, top + 50].x, Int(Self.shown(Double(Self.noise(100, 50))).rounded()))
        }
        XCTAssertEqual(PictureRenderer.placement(of: CGSize(width: 320, height: 200), in: CGSize(width: 336, height: 210)).size, CGSize(width: 336, height: 210))
    }

    /// 全屏、分屏时窗口收不到和那边的桌面分毫不差。放大不到 2% 就不放大：留一圈细边，字还是清楚的。
    func testPictureSlightlySmallerThanTheTargetKeepsItsOwnPixels() {
        let picture = CGSize(width: 2_880, height: 1_800)
        func place(_ width: Int, _ height: Int) -> CGRect { PictureRenderer.placement(of: picture, in: CGSize(width: width, height: height)) }
        XCTAssertEqual(place(2_880, 1_800), CGRect(x: 0, y: 0, width: 2_880, height: 1_800))
        XCTAssertEqual(place(2_894, 1_816), CGRect(x: 7, y: 8, width: 2_880, height: 1_800))
        XCTAssertEqual(place(2_937, 1_900), CGRect(x: 28, y: 50, width: 2_880, height: 1_800))
        XCTAssertEqual(place(2_938, 1_900).size, CGSize(width: 2_938, height: 1_836), "差得多了还是要铺满")
        XCTAssertEqual(place(2_866, 1_900).size, CGSize(width: 2_866, height: 1_791), "放不下就得缩小，不能切掉一条")
    }

    /// 尺寸来自网络另一头和正在缩放的窗口，中间可能出现空的或荒唐的值。
    func testPlacementSurvivesNonsense() {
        for size in [CGSize.zero, CGSize(width: -5, height: 10), CGSize(width: CGFloat.nan, height: 10), CGSize(width: CGFloat.infinity, height: 1)] {
            XCTAssertEqual(PictureRenderer.placement(of: size, in: CGSize(width: 100, height: 100)), .zero)
            XCTAssertEqual(PictureRenderer.placement(of: CGSize(width: 100, height: 100), in: size), .zero)
        }
        let line = PictureRenderer.placement(of: CGSize(width: 100_000, height: 1), in: CGSize(width: 50, height: 50))
        XCTAssertEqual(line, CGRect(x: 0, y: 24, width: 50, height: 1), "再细也要留一个像素")
    }

    /// 被控端换分辨率、换到 HDR，都在同一个渲染器上接着画。
    func testPictureCanChangeSizeAndFormatFromFrameToFrame() throws {
        let bench = try RenderBench()
        for (index, size) in [(64, 48), (320, 200), (2, 2), (200, 320), (64, 48), (1_280, 720), (322, 18)].enumerated() {
            let format = [CVPixelBuffer.videoRange, CVPixelBuffer.tenBit, CVPixelBuffer.fullRange][index % 3], grey = Double(index + 1) / 8
            let picture = try CVPixelBuffer.blocks(columns: size.0 / 2, rows: size.1 / 2, format: format) { _, _ in ColorCode(grey: grey, format: format) }
            let result = try bench.render(picture), full = format == CVPixelBuffer.tenBit ? 1_023.0 : 255
            for (x, y) in [(0, 0), (size.0 - 1, size.1 - 1)] { XCTAssertEqual(Double(result[x, y].y), grey * full, accuracy: 1.5, "第 \(index) 张") }
        }
    }

    /// 一帧要在 8 毫秒的刷新间隔里画完，还得给系统合成留出余地。
    func testFullScreenPictureIsDrawnWellWithinOneRefresh() throws {
        let bench = try RenderBench(), white = ColorCode(grey: 0.7, format: CVPixelBuffer.videoRange)
        let picture = try CVPixelBuffer.blocks(columns: 1_728, rows: 1_117) { _, _ in white }
        for (name, width, height) in [("同尺寸", 3_456, 2_234), ("缩到一半", 1_728, 1_117), ("缩到三成", 1_037, 670), ("放大到 5K", 5_120, 3_310)] {
            let target = try bench.target(width, height, .bgra8Unorm)
            let times = try (0..<20).map { _ in
                let commands = try bench.renderer.draw(picture, into: target)
                commands.commit()
                commands.waitUntilCompleted()
                return (commands.gpuEndTime - commands.gpuStartTime) * 1_000
            }.sorted()
            print(String(format: "GPU 用时，3456×2234 %@：中位 %.2f 毫秒，最长 %.2f 毫秒", name, times[10], times[19]))
            XCTAssertLessThan(times[10], 8, name)
        }
    }
}

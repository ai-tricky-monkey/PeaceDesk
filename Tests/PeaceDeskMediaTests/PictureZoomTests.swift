import CoreVideo
import PeaceDeskMedia
import Metal
import XCTest

/// 在这台 Mac 上放大着看：几倍、看哪里、画在哪里。
final class PictureZoomTests: XCTestCase {
    /// 画面、目标，按像素。有正好填满的，有左右、上下留黑边的，也有小窗那么小的。
    private static let shapes = [
        (CGSize(width: 640, height: 400), CGSize(width: 640, height: 400)), (CGSize(width: 640, height: 400), CGSize(width: 640, height: 480)),
        (CGSize(width: 640, height: 400), CGSize(width: 901, height: 407)), (CGSize(width: 5_120, height: 2_880), CGSize(width: 3_024, height: 1_890)),
        (CGSize(width: 1_920, height: 1_080), CGSize(width: 333, height: 517)), (CGSize(width: 900, height: 1_600), CGSize(width: 480, height: 300)),
    ]

    /// 目标里的一点在画面的哪里，0...1。
    private func position(of point: CGPoint, in area: CGRect) -> CGPoint { CGPoint(x: (point.x - area.minX) / area.width, y: (point.y - area.minY) / area.height) }

    /// 大过目标的方向盖满，不露黑边；不够大的方向居中。都是整像素。
    private func assertFills(_ area: CGRect, _ target: CGSize, _ message: @autoclosure () -> String, line: UInt = #line) {
        XCTAssertEqual(area, area.integral, message(), line: line)
        for (start, length, space) in [(area.minX, area.width, target.width), (area.minY, area.height, target.height)] {
            if length >= space {
                XCTAssertTrue(start <= 0 && start + length >= space, "\(message())：\(area) 没有盖满 \(target)", line: line)
            } else {
                XCTAssertLessThanOrEqual(abs(start - (space - start - length)), 1, "\(message())：\(area) 在 \(target) 里没有居中", line: line)
            }
        }
    }

    func testUnmagnifiedPictureIsExactlyWherePlacementSays() {
        for (picture, target) in Self.shapes {
            var zoom = PictureZoom()
            XCTAssertEqual(zoom.scale, 1)
            XCTAssertEqual(zoom.placement(of: picture, in: target), PictureRenderer.placement(of: picture, in: target))
            zoom.move(by: CGSize(width: 50, height: -30), of: picture, in: target)
            XCTAssertEqual(zoom.placement(of: picture, in: target), PictureRenderer.placement(of: picture, in: target), "没放大时没有别处可看")
        }
    }

    func testScaleStaysBetweenOneAndEight() {
        let (picture, target) = Self.shapes[1]
        var zoom = PictureZoom()
        zoom.magnify(by: 100, around: .zero, of: picture, in: target)
        XCTAssertEqual(zoom.scale, 8)
        XCTAssertEqual(zoom.placement(of: picture, in: target).size, CGSize(width: 640 * 8, height: 400 * 8))
        zoom.magnify(by: 0.5, around: .zero, of: picture, in: target)
        XCTAssertEqual(zoom.scale, 4, "顶到头以后往回缩，马上就要动")
        zoom.magnify(by: 0.001, around: .zero, of: picture, in: target)
        XCTAssertEqual(zoom, PictureZoom(), "缩到头就和没放大过一样")
    }

    /// 只大一点点看不出来，字却全要重新插值，都糊了。
    func testAlmostOriginalSizeSnapsBackToTheWholePicture() {
        for (picture, target) in Self.shapes {
            var zoom = PictureZoom()
            zoom.magnify(by: 2, around: CGPoint(x: 100, y: 100), of: picture, in: target)
            zoom.magnify(by: 0.5075, around: CGPoint(x: 100, y: 100), of: picture, in: target)
            XCTAssertEqual(zoom.scale, 1, "1.015 倍")
            XCTAssertEqual(zoom.placement(of: picture, in: target), PictureRenderer.placement(of: picture, in: target))
            zoom.magnify(by: 1.01, around: CGPoint(x: 100, y: 100), of: picture, in: target)
            XCTAssertEqual(zoom.scale, 1.02515, accuracy: 1e-9)
        }
    }

    /// 手指动得慢时一步还不到百分之一。每一步都从 1 倍算起，就永远放不大。
    func testManyTinyStepsStillAddUp() {
        let (picture, target) = Self.shapes[3]
        var zoom = PictureZoom()
        for _ in 0..<100 { zoom.magnify(by: 1.005, around: CGPoint(x: 700, y: 400), of: picture, in: target) }
        XCTAssertEqual(zoom.scale, pow(1.005, 100), accuracy: 1e-9)
    }

    /// 鼠标对着的那个字，放大多少次都还在鼠标底下。每一步都取整的话，误差会攒起来。
    func testWhatIsUnderTheMouseStaysThereThroughManySteps() {
        let picture = CGSize(width: 5_120, height: 2_880), target = CGSize(width: 2_560, height: 1_440)
        for point in [CGPoint(x: 0, y: 0), CGPoint(x: 2_560, y: 1_440), CGPoint(x: 1_280, y: 720), CGPoint(x: 333, y: 1_200), CGPoint(x: 2_001.5, y: 77.25)] {
            var zoom = PictureZoom()
            let start = position(of: point, in: zoom.placement(of: picture, in: target))
            for step in 1...300 {
                zoom.magnify(by: 1.0071, around: point, of: picture, in: target)
                let area = zoom.placement(of: picture, in: target), now = position(of: point, in: area)
                guard abs(now.x - start.x) * area.width > 1 || abs(now.y - start.y) * area.height > 1 else { continue }
                return XCTFail("第 \(step) 步，\(point) 底下从 \(start) 变成了 \(now)")
            }
            XCTAssertEqual(zoom.scale, 8)
            for _ in 1...300 { zoom.magnify(by: 1 / 1.0071, around: point, of: picture, in: target) }
            XCTAssertEqual(zoom.placement(of: picture, in: target), PictureRenderer.placement(of: picture, in: target), "原路缩回来")
        }
    }

    func testMagnifiedPictureNeverLeavesABlackEdge() {
        var generator = SystemRandomNumberGenerator()
        for (picture, target) in Self.shapes {
            var zoom = PictureZoom()
            for step in 0..<400 {
                if step % 3 == 0 {
                    zoom.move(by: CGSize(width: .random(in: -900...900, using: &generator), height: .random(in: -900...900, using: &generator)), of: picture, in: target)
                } else {
                    let point = CGPoint(x: .random(in: -50...target.width + 50, using: &generator), y: .random(in: -50...target.height + 50, using: &generator))
                    zoom.magnify(by: .random(in: 0.6...1.7, using: &generator), around: point, of: picture, in: target)
                }
                assertFills(zoom.placement(of: picture, in: target), target, "\(picture) 放进 \(target)，第 \(step) 步，\(zoom)")
            }
        }
    }

    /// 有黑边的方向先长到填满，这之前没有别处可看；左右照样跟着鼠标。
    func testBlackBarsAreUsedUpBeforeAnythingIsCutOff() {
        let picture = CGSize(width: 640, height: 400), target = CGSize(width: 640, height: 480)
        var zoom = PictureZoom()
        zoom.magnify(by: 1.1, around: CGPoint(x: 0, y: 40), of: picture, in: target)
        XCTAssertEqual(zoom.placement(of: picture, in: target), CGRect(x: 0, y: 20, width: 704, height: 440))
        zoom.magnify(by: 2 / 1.1, around: CGPoint(x: 0, y: 40), of: picture, in: target)
        XCTAssertEqual(zoom.placement(of: picture, in: target).minX, 0, "左边那一列还在左边")
        assertFills(zoom.placement(of: picture, in: target), target, "放大到两倍")
    }

    func testMovingShowsTheRestAndStopsAtTheEdge() {
        let picture = CGSize(width: 640, height: 400), target = CGSize(width: 640, height: 400)
        var zoom = PictureZoom()
        zoom.magnify(by: 2, around: CGPoint(x: 320, y: 200), of: picture, in: target)
        XCTAssertEqual(zoom.placement(of: picture, in: target), CGRect(x: -320, y: -200, width: 1_280, height: 800))
        zoom.move(by: CGSize(width: 100, height: -50), of: picture, in: target)
        XCTAssertEqual(zoom.placement(of: picture, in: target), CGRect(x: -420, y: -150, width: 1_280, height: 800), "往右看，画面往左挪")
        for _ in 0..<50 { zoom.move(by: CGSize(width: 100, height: -50), of: picture, in: target) }
        XCTAssertEqual(zoom.placement(of: picture, in: target), CGRect(x: -640, y: 0, width: 1_280, height: 800))
        let edge = zoom
        zoom.move(by: CGSize(width: 100, height: -50), of: picture, in: target)
        XCTAssertEqual(zoom, edge, "到头了就不再变，不然停不下来")
        zoom.move(by: CGSize(width: -1, height: 1), of: picture, in: target)
        XCTAssertEqual(zoom.placement(of: picture, in: target), CGRect(x: -639, y: -1, width: 1_280, height: 800), "顶到头以后往回挪，马上就要动")
        for _ in 0..<40 { zoom.move(by: CGSize(width: 0.25, height: 0), of: picture, in: target) }
        XCTAssertEqual(zoom.placement(of: picture, in: target).minX, -640, "一次不到一个像素的，也要攒起来")
    }

    /// 放大着看的时候拖窗口的边、进出全屏、换分辨率：看的还是那一处，也不露黑边。
    func testAnotherWindowSizeKeepsShowingTheSamePlace() {
        let picture = CGSize(width: 2_560, height: 1_600), target = CGSize(width: 1_280, height: 800)
        var zoom = PictureZoom()
        zoom.magnify(by: 4, around: CGPoint(x: 900, y: 300), of: picture, in: target)
        let place = position(of: CGPoint(x: 640, y: 400), in: zoom.placement(of: picture, in: target))
        for (picture, target) in [(picture, CGSize(width: 1_600, height: 1_000)), (picture, CGSize(width: 640, height: 400)), (CGSize(width: 1_920, height: 1_200), target)] {
            let area = zoom.placement(of: picture, in: target), now = position(of: CGPoint(x: target.width / 2, y: target.height / 2), in: area)
            XCTAssertEqual(now.x, place.x, accuracy: 1 / area.width)
            XCTAssertEqual(now.y, place.y, accuracy: 1 / area.height)
        }
        var corner = zoom
        corner.move(by: CGSize(width: 9_999, height: 9_999), of: picture, in: target)
        for target in [CGSize(width: 400, height: 1_500), CGSize(width: 1_500, height: 400), CGSize(width: 90, height: 60), CGSize(width: 5_120, height: 2_160)] {
            assertFills(corner.placement(of: picture, in: target), target, "窗口变成 \(target)")
            var next = corner
            next.magnify(by: 1.0001, around: .zero, of: picture, in: target)
            assertFills(next.placement(of: picture, in: target), target, "窗口变成 \(target) 以后接着放大")
        }
    }

    /// 尺寸来自网络另一头和正在缩放的窗口，手势给的倍数也不能全信。
    func testNonsenseChangesNothing() {
        let (picture, target) = Self.shapes[0]
        var zoom = PictureZoom()
        zoom.magnify(by: 3, around: CGPoint(x: 10, y: 20), of: picture, in: target)
        let before = zoom
        for factor in [0, -1, Double.nan, .infinity] { zoom.magnify(by: factor, around: .zero, of: picture, in: target) }
        for size in [CGSize.zero, CGSize(width: -5, height: 10), CGSize(width: CGFloat.nan, height: 10), CGSize(width: CGFloat.infinity, height: 1)] {
            zoom.magnify(by: 2, around: .zero, of: size, in: target)
            zoom.magnify(by: 2, around: .zero, of: picture, in: size)
            zoom.move(by: CGSize(width: 5, height: 5), of: size, in: target)
            zoom.move(by: CGSize(width: 5, height: 5), of: picture, in: size)
            XCTAssertEqual(zoom.placement(of: size, in: target), .zero)
            XCTAssertEqual(zoom.placement(of: picture, in: size), .zero)
        }
        XCTAssertEqual(zoom, before)
    }

    // MARK: 画出来的

    /// 鼠标位置照 `placement` 换算。画出来的和照同样大小整块画、再从那里剪下来的，要每个像素都一样。
    func testMagnifiedPictureIsDrawnExactlyWherePlacementSays() throws {
        let bench = try RenderBench(), size = CGSize(width: 320, height: 200)
        let picture = try CVPixelBuffer.painted(width: 320, height: 200, luma: { 16 + ($0 &* 73 &+ $1 &* 151 &+ ($0 ^ $1) &* 37) % 220 }, chroma: { (100 + $0 % 50, 100 + $1 % 50) })
        for (width, height, scale, x, y) in [(320, 200, 2.0, 100.0, 60.0), (160, 120, 3, 0, 0), (160, 120, 3, 160, 120), (640, 200, 1.5, 300, 100), (80, 50, 8, 41, 13), (160, 130, 1.25, 20, 20)] {
            var zoom = PictureZoom()
            let target = CGSize(width: width, height: height)
            zoom.magnify(by: scale, around: CGPoint(x: x, y: y), of: size, in: target)
            let area = zoom.placement(of: size, in: target), whole = try bench.render(picture, width: Int(area.width), height: Int(area.height))
            XCTAssertEqual(PictureRenderer.placement(of: size, in: area.size), CGRect(origin: .zero, size: area.size), "整块画的那张不能有黑边，不然比不了")
            let result = try bench.render(picture, zoom: zoom, width: width, height: height), name = "\(width)×\(height) 放大 \(scale) 倍"
            for row in 0..<height {
                for column in 0..<width {
                    let isInside = area.contains(CGPoint(x: column, y: row)), expected = isInside ? whole[column - Int(area.minX), row - Int(area.minY)] : .zero
                    // 位置在显卡里是单精度的，差一个小数点末位，取整可能差 1。
                    let difference = result[column, row] &- expected
                    guard abs(difference.x) > 1 || abs(difference.y) > 1 || abs(difference.z) > 1 else { continue }
                    return XCTFail("\(name)：(\(column),\(row)) 是 \(result[column, row])，应为 \(expected)，画面在 \(area)")
                }
            }
        }
    }

    /// 5K 的画面放在小一半的窗口里，放大两倍正好一个像素对一个像素：每个都要原样，字才清楚。
    func testMagnifyingToFullSizeShowsEveryPixelExactly() throws {
        func luma(_ x: Int, _ y: Int) -> Int { 16 + (x &* 73 &+ y &* 151 &+ (x ^ y) &* 37) % 220 }
        let picture = try CVPixelBuffer.painted(width: 640, height: 360, luma: luma, chroma: { _, _ in (128, 128) })
        var zoom = PictureZoom()
        let size = CGSize(width: 640, height: 360), target = CGSize(width: 320, height: 180)
        zoom.magnify(by: 2, around: CGPoint(x: 77, y: 150), of: size, in: target)
        let area = zoom.placement(of: size, in: target), result = try RenderBench().render(picture, zoom: zoom, width: 320, height: 180)
        XCTAssertEqual(area, CGRect(x: -77, y: -150, width: 640, height: 360))
        let wrong = (0..<180).reduce(0) { count, y in
            count + (0..<320).count { result[$0, y] != SIMD3(repeating: Int((Double(luma($0 + 77, y + 150) - 16) / 219 * 255).rounded())) }
        }
        XCTAssertEqual(wrong, 0)
    }
}

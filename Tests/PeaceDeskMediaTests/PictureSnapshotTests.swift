import CoreGraphics
import CoreVideo
import PeaceDeskMedia
import ImageIO
import XCTest

/// 拷下来的图片，和屏幕上看到的是不是同一张。
final class PictureSnapshotTests: XCTestCase {
    /// 解开的图片，从左上角数起。
    private struct Copied {
        let width: Int, height: Int
        private let bytes: [UInt8]

        init(_ png: Data) throws {
            let image = try XCTUnwrap(CGImageSourceCreateWithData(png as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
            (width, height) = (image.width, image.height)
            var bytes = [UInt8](repeating: 0, count: width * height * 4)
            bytes.withUnsafeMutableBytes {
                let context = CGContext(data: $0.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
                context?.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            }
            self.bytes = bytes
        }

        subscript(x: Int, y: Int) -> SIMD3<Int> {
            let start = (y * width + x) * 4
            return SIMD3(Int(bytes[start]), Int(bytes[start + 1]), Int(bytes[start + 2]))
        }
    }

    /// 拷下来多半是为了看清字，所以一个像素都不能动，也不能上下颠倒、红蓝对调。
    func testEveryPixelIsTheOneOnTheScreen() throws {
        let picture = try CVPixelBuffer.painted(width: 322, height: 186, luma: { 16 + ($0 &* 73 &+ $1 &* 151) % 220 }, chroma: { (40 + $0 * 7 % 170, 40 + $1 * 11 % 170) })
        let shown = try RenderBench().render(picture), copied = try Copied(PictureSnapshot.png(of: picture))
        XCTAssertEqual([copied.width, copied.height], [322, 186])
        XCTAssertEqual((0..<186).reduce(0) { count, y in count + (0..<322).count { copied[$0, y] != shown[$0, y] } }, 0)
    }

    /// 编码器补出来的边，不是那台屏幕上的东西。
    func testThePaddingIsLeftOut() throws {
        let clean = CGRect(x: 6, y: 4, width: 40, height: 24)
        let picture = try CVPixelBuffer.painted(width: 64, height: 48, luma: { x, y in clean.contains(CGPoint(x: x, y: y)) ? 126 : 235 }, chroma: { _, _ in (128, 128) })
        CVBufferSetAttachment(picture, kCVImageBufferCleanApertureKey, [
            kCVImageBufferCleanApertureWidthKey: clean.width, kCVImageBufferCleanApertureHeightKey: clean.height,
            kCVImageBufferCleanApertureHorizontalOffsetKey: clean.midX - 32, kCVImageBufferCleanApertureVerticalOffsetKey: clean.midY - 24,
        ] as CFDictionary, .shouldPropagate)
        let copied = try Copied(PictureSnapshot.png(of: picture))
        XCTAssertEqual([copied.width, copied.height], [40, 24])
        for (x, y) in [(0, 0), (39, 0), (0, 23), (39, 23), (20, 12)] { XCTAssertEqual(copied[x, y], SIMD3(repeating: 128), "\(x),\(y)") }
    }

    /// HDR 画面里桌面的白是 100 尼特，拷下来要正好是白，字和图标的颜色也不能变。比它更亮的到白为止，不能绕回去变成黑的。
    func testHDRBecomesOrdinaryColors() throws {
        func encoded(_ nits: Double) -> Double {
            let y = pow(nits / 10_000, 2_610.0 / 16_384)
            return pow((3_424.0 / 4_096 + 2_413.0 / 128 * y) / (1 + 2_392.0 / 128 * y), 2_523.0 / 32)
        }
        // 按 BT.2020 的红绿蓝各多少尼特，换成 sRGB 该是多少。
        let colors: [(name: String, nits: SIMD3<Double>, expected: SIMD3<Int>)] = [
            ("黑", SIMD3(repeating: 0), SIMD3(repeating: 0)), ("深灰", SIMD3(repeating: 10), SIMD3(repeating: 89)), ("中灰", SIMD3(repeating: 21.586), SIMD3(repeating: 128)),
            ("桌面的白", SIMD3(repeating: 100), SIMD3(repeating: 255)), ("高光", SIMD3(repeating: 1_000), SIMD3(repeating: 255)), ("最亮", SIMD3(repeating: 10_000), SIMD3(repeating: 255)),
            ("网页上的纯红", SIMD3(62.7404, 6.9097, 1.6391), SIMD3(255, 0, 0)), ("网页上的纯绿", SIMD3(32.9283, 91.9540, 8.8013), SIMD3(0, 255, 0)),
            ("网页上的纯蓝", SIMD3(4.3313, 1.1362, 89.5595), SIMD3(0, 0, 255)),
        ]
        // 每种颜色占 3×3 个色度像素，只看中间，不受旁边颜色的影响。
        let picture = try CVPixelBuffer.blocks(columns: colors.count * 3, rows: 3, format: CVPixelBuffer.tenBit) { column, _ in
            let nits = colors[column / 3].nits
            return ColorCode(red: encoded(nits.x), green: encoded(nits.y), blue: encoded(nits.z), format: CVPixelBuffer.tenBit)
        }
        let copied = try Copied(PictureSnapshot.png(of: picture))
        for (index, color) in colors.enumerated() {
            let pixel = copied[index * 6 + 2, 2]
            // 10 位编码差一级，换到最暗的那几级会放大成好几级，看不出来。
            for channel in 0..<3 { XCTAssertEqual(Double(pixel[channel]), Double(color.expected[channel]), accuracy: color.expected[channel] == 0 ? 12 : 2, "\(color.name) \(pixel)") }
        }
    }

    /// 聊天和文档里都认的那种：不透明、8 位、sRGB。
    func testItIsAnOrdinaryPNG() throws {
        for format in [CVPixelBuffer.videoRange, CVPixelBuffer.tenBit] {
            let picture = try CVPixelBuffer.blocks(columns: 20, rows: 10, format: format) { _, _ in ColorCode(grey: 0.5, format: format) }
            let source = try XCTUnwrap(CGImageSourceCreateWithData(PictureSnapshot.png(of: picture) as CFData, nil))
            XCTAssertEqual(CGImageSourceGetType(source) as String?, "public.png")
            let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]), image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            XCTAssertEqual(properties[kCGImagePropertyDepth] as? Int, 8)
            XCTAssertNotEqual(properties[kCGImagePropertyHasAlpha] as? Bool, true)
            XCTAssertEqual(image.colorSpace?.name, CGColorSpace.sRGB)
        }
    }

    /// 画面的大小和格式都是那台 Mac 说的。
    func testNonsensePicturesAreRefused() throws {
        var unknown: CVPixelBuffer?
        CVPixelBufferCreate(nil, 16, 16, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &unknown)
        XCTAssertThrowsError(try PictureSnapshot.png(of: XCTUnwrap(unknown)))
        XCTAssertThrowsError(try PictureSnapshot.png(of: .painted(width: 20_000, height: 2, luma: { _, _ in 126 }, chroma: { _, _ in (128, 128) })), "显卡画不了这么宽的")
    }
}

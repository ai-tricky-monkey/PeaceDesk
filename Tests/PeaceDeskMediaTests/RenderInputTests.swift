import CoreVideo
import PeaceDeskMedia
import PeaceDeskTestKit
import Metal
import Synchronization
import XCTest

/// 画面的尺寸、行距和裁切都来自网络另一头发来的码流。
final class RenderInputTests: XCTestCase {
    private func gradient(_ x: Int, _ y: Int) -> Int { 20 + (x * 5 + y * 3) % 200 }
    private func shown(_ luma: Int) -> Int { Int((Double(luma - 16) / 219 * 255).rounded()) }

    func testOddSizesAndUnusualStridesAreReadCorrectly() throws {
        let bench = try RenderBench()
        for (width, height, stride) in [(101, 67, nil), (33, 21, 128), (100, 50, 4_096), (1, 1, nil), (639, 359, 1_024)] as [(Int, Int, Int?)] {
            let picture = try CVPixelBuffer.painted(width: width, height: height, stride: stride, luma: gradient, chroma: { _, _ in (128, 128) })
            if let stride { XCTAssertEqual(CVPixelBufferGetBytesPerRowOfPlane(picture, 0), stride) }
            let result = try bench.render(picture)
            for y in 0..<height { for x in 0..<width where result[x, y].y != shown(gradient(x, y)) { return XCTFail("\(width)×\(height) 行距 \(stride ?? 0)：(\(x),\(y))") } }
        }
    }

    /// 真正要画的是解码器给的缓冲，补边、行距和标签都由它说了算。把像素一个个抄出来另画一张，两张必须一样。
    func testDecodedPictureIsReadPixelByPixel() throws {
        let bench = try RenderBench(), width = 1_002, height = 602
        for color in [PictureColor.standard, .hdr] {
            let source = SyntheticScreen(width: width, height: height, pages: 1, color: color).frame(offset: 0, marker: 0x5A5A5A, capturedAt: 0)
            let encoder = try VideoEncoder(settings: EncoderSettings(width: width, height: height, framesPerSecond: 60, rateControl: .fast, color: color), bitsPerSecond: 80_000_000)
            let encoded = Mutex<[UInt8]>([])
            encoder.encode(source) { if case .frame(let video) = $0 { encoded.withLock { $0 = video.bytes } } }
            encoder.finish()
            let decoded = try VideoDecoder().decode(encoded.withLock { $0 })
            CVPixelBufferLockBaseAddress(decoded, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(decoded, .readOnly) }
            func code(_ plane: Int, _ element: Int, _ row: Int) -> Int {
                let line = CVPixelBufferGetBaseAddressOfPlane(decoded, plane)! + row * CVPixelBufferGetBytesPerRowOfPlane(decoded, plane)
                return color == .hdr ? Int(line.load(fromByteOffset: element * 2, as: UInt16.self) >> 6) : Int(line.load(fromByteOffset: element, as: UInt8.self))
            }
            let copy = try CVPixelBuffer.painted(width: width, height: height, format: color.pixelFormat, luma: { code(0, $0, $1) },
                                                 chroma: { (code(1, $0 * 2, $1), code(1, $0 * 2 + 1, $1)) })
            let shown = try bench.render(decoded), expected = try bench.render(copy)
            XCTAssertEqual((0..<width * height).count { shown[$0 % width, $0 / width] != expected[$0 % width, $0 / width] }, 0, "\(color)")
            XCTAssertGreaterThan(shown[1 * 16 + 8, 8].y, shown[0 * 16 + 8, 8].y, "画面不能是空的")
        }
    }

    /// 编码器把画面补到块的整数倍，补出来的边不能露出来，缩放时也不能渗进来。
    func testOnlyTheCleanPartOfThePictureIsShown() throws {
        let bench = try RenderBench(), clean = CGRect(x: 6, y: 4, width: 40, height: 24)
        let picture = try CVPixelBuffer.painted(width: 64, height: 48, luma: { x, y in clean.contains(CGPoint(x: x, y: y)) ? 126 : 235 },
                                                chroma: { x, y in clean.contains(CGPoint(x: x * 2, y: y * 2)) ? (128, 128) : (40, 220) })
        // 偏移量从两个中心算起。
        CVBufferSetAttachment(picture, kCVImageBufferCleanApertureKey, [
            kCVImageBufferCleanApertureWidthKey: clean.width, kCVImageBufferCleanApertureHeightKey: clean.height,
            kCVImageBufferCleanApertureHorizontalOffsetKey: clean.midX - 32, kCVImageBufferCleanApertureVerticalOffsetKey: clean.midY - 24,
        ] as CFDictionary, .shouldPropagate)
        XCTAssertEqual(PictureRenderer.visibleArea(of: picture), clean)
        for (width, height) in [(40, 24), (80, 48), (20, 12), (90, 54)] {
            let result = try bench.render(picture, width: width, height: height)
            for y in 0..<height { for x in 0..<width where result[x, y] != SIMD3(repeating: shown(126)) { return XCTFail("放进 \(width)×\(height)：(\(x),\(y)) 是 \(result[x, y])") } }
        }
    }

    func testNonsenseApertureFallsBackToTheWholePicture() throws {
        let bench = try RenderBench()
        for (width, height, x, y) in [(0, 0, 0, 0), (-20, 10, 0, 0), (1e30, 1e30, 0, 0), (Double.nan, 10, 0, 0), (10, 10, 1e9, 0), (40, 24, .infinity, .nan)] {
            let picture = try CVPixelBuffer.painted(width: 64, height: 48, luma: { _, _ in 126 }, chroma: { _, _ in (128, 128) })
            CVBufferSetAttachment(picture, kCVImageBufferCleanApertureKey, [
                kCVImageBufferCleanApertureWidthKey: width, kCVImageBufferCleanApertureHeightKey: height,
                kCVImageBufferCleanApertureHorizontalOffsetKey: x, kCVImageBufferCleanApertureVerticalOffsetKey: y,
            ] as CFDictionary, .shouldPropagate)
            let area = PictureRenderer.visibleArea(of: picture)
            XCTAssertTrue(CGRect(x: 0, y: 0, width: 64, height: 48).contains(area) && area.width >= 1 && area.height >= 1, "\(width),\(height),\(x),\(y) 得到 \(area)")
            XCTAssertEqual(try bench.render(picture)[32, 24].y, shown(126))
        }
    }

    func testMissingMetalDeviceIsAnErrorNotACrash() {
        XCTAssertThrowsError(try PictureRenderer(device: nil)) { XCTAssertTrue($0 is VideoError) }
    }

    func testPicturesTheRendererCannotReadAreRefused() throws {
        let bench = try RenderBench(), target = try bench.target(16, 16, .bgra8Unorm)
        func created(_ format: OSType, _ attributes: [CFString: Any]) throws -> CVPixelBuffer {
            var created: CVPixelBuffer?
            CVPixelBufferCreate(nil, 16, 16, format, attributes as CFDictionary, &created)
            return try XCTUnwrap(created)
        }
        let surface: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
        for (name, picture) in [
            ("不是 YCbCr", try created(kCVPixelFormatType_32BGRA, surface)), ("三个平面", try created(kCVPixelFormatType_420YpCbCr8Planar, surface)),
            ("4:4:4", try created(kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange, surface)), ("普通内存", try created(CVPixelBuffer.videoRange, [:])),
        ] { XCTAssertThrowsError(try bench.renderer.draw(picture, into: target), name) }
        let hdr = try CVPixelBuffer.painted(width: 16, height: 16, format: CVPixelBuffer.tenBit, luma: { _, _ in 500 }, chroma: { _, _ in (512, 512) })
        XCTAssertThrowsError(try bench.renderer.draw(hdr, into: target), "HDR 画面不能写进 8 位目标")
        let good = try CVPixelBuffer.painted(width: 16, height: 16, luma: { _, _ in 235 }, chroma: { _, _ in (128, 128) })
        XCTAssertEqual(try bench.render(good)[8, 8], SIMD3(repeating: 255), "出错之后仍能接着画")
    }

    func testNoPictureLeavesTheTargetBlack() throws {
        let bench = try RenderBench(), white = try CVPixelBuffer.painted(width: 16, height: 16, luma: { _, _ in 235 }, chroma: { _, _ in (128, 128) })
        let target = try bench.target(16, 16, .bgra8Unorm)
        for picture in [white, nil] {
            let commands = try bench.renderer.draw(picture, into: target)
            commands.commit()
            commands.waitUntilCompleted()
        }
        let result = RenderedPicture(target)
        for (x, y) in [(0, 0), (15, 0), (8, 8), (15, 15)] { XCTAssertEqual(result[x, y], SIMD3(repeating: 0)) }
    }

    /// 解码器的缓冲是循环用的：GPU 还没读完就还回去，会显示出下一帧的一半；用完不还，几帧之后就没有缓冲可用。
    func testPictureIsHeldUntilTheGPUIsDoneAndNoLonger() throws {
        let bench = try RenderBench(), target = try bench.target(16, 16, .bgra8Unorm)
        weak var held: CVPixelBuffer?
        let commands: any MTLCommandBuffer = try autoreleasepool {
            let picture = try CVPixelBuffer.painted(width: 16, height: 16, luma: { _, _ in 235 }, chroma: { _, _ in (128, 128) })
            held = picture
            return try bench.renderer.draw(picture, into: target)
        }
        XCTAssertNotNil(held)
        commands.commit()
        commands.waitUntilCompleted()
        XCTAssertEqual(RenderedPicture(target)[8, 8], SIMD3(repeating: 255))
        let deadline = ContinuousClock.now + .seconds(2)
        while held != nil, ContinuousClock.now < deadline { usleep(1_000) }
        XCTAssertNil(held)
    }
}

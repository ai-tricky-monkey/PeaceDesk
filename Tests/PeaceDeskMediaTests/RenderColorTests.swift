import AppKit
import CoreVideo
import PeaceDeskMedia
import Metal
import XCTest

/// 全部画进普通纹理再读回来，不上屏。
struct RenderBench {
    let renderer: PictureRenderer

    init(device: (any MTLDevice)? = MTLCreateSystemDefaultDevice()) throws { renderer = try PictureRenderer(device: device) }

    func target(_ width: Int, _ height: Int, _ format: MTLPixelFormat) throws -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
        descriptor.usage = .renderTarget
        descriptor.storageMode = .shared
        return try XCTUnwrap(renderer.device.makeTexture(descriptor: descriptor))
    }

    /// 目标尺寸不写就和画面一样大。
    func render(_ picture: CVPixelBuffer, zoom: PictureZoom = PictureZoom(), width: Int? = nil, height: Int? = nil) throws -> RenderedPicture {
        let target = try target(width ?? CVPixelBufferGetWidth(picture), height ?? CVPixelBufferGetHeight(picture), PictureColor(of: picture).textureFormat)
        let commands = try renderer.draw(picture, zoom: zoom, into: target)
        commands.commit()
        commands.waitUntilCompleted()
        XCTAssertNil(commands.error)
        return RenderedPicture(target)
    }
}

/// 读回来的像素。数值按目标的位数：SDR 是 0...255，HDR 是 0...1023。
struct RenderedPicture {
    let width: Int, height: Int
    private let pixels: [UInt32], isTenBit: Bool

    init(_ texture: any MTLTexture) {
        width = texture.width
        height = texture.height
        isTenBit = texture.pixelFormat == .rgb10a2Unorm
        var pixels = [UInt32](repeating: 0, count: width * height)
        pixels.withUnsafeMutableBytes {
            texture.getBytes($0.baseAddress!, bytesPerRow: texture.width * 4, from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0)
        }
        self.pixels = pixels
    }

    subscript(x: Int, y: Int) -> SIMD3<Int> {
        let value = Int(pixels[y * width + x])
        return isTenBit ? SIMD3(value & 1023, value >> 10 & 1023, value >> 20 & 1023) : SIMD3(value >> 16 & 255, value >> 8 & 255, value & 255)
    }
}

/// 一个像素的 YCbCr 编码值，按画面格式的位数。
struct ColorCode: Equatable {
    var y: Int, cb: Int, cr: Int

    /// 三个分量都是 0...1，已经是编码后的数值（SDR 是 sRGB，HDR 是 PQ）。
    init(red: Double, green: Double, blue: Double, format: OSType) {
        let isTenBit = format == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, isFull = format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        let (kr, kb) = isTenBit ? (0.2627, 0.0593) : (0.2126, 0.0722)
        let level = kr * red + (1 - kr - kb) * green + kb * blue
        let (black, range, middle, chroma) = isTenBit ? (64.0, 876.0, 512.0, 896.0) : isFull ? (0, 255, 128, 255) : (16, 219, 128, 224)
        // 全范围时最饱和的颜色会算到 255.5，编码器也是截到 255。
        let highest = isTenBit ? 1_023.0 : 255
        y = Int((black + level * range).rounded())
        cb = Int(min(highest, middle + (blue - level) / (2 - 2 * kb) * chroma).rounded())
        cr = Int(min(highest, middle + (red - level) / (2 - 2 * kr) * chroma).rounded())
    }

    init(grey: Double, format: OSType) { self.init(red: grey, green: grey, blue: grey, format: format) }
}

extension CVPixelBuffer {
    static let videoRange = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, fullRange = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
    static let tenBit = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange

    /// 每个亮度像素取自己的 `y`，每个色度像素取 `color(列, 行)` 的色度，列和行按色度平面数。
    static func painted(width: Int, height: Int, format: OSType = videoRange, stride: Int? = nil, luma: (Int, Int) -> Int, chroma: (Int, Int) -> (Int, Int)) throws -> CVPixelBuffer {
        var created: CVPixelBuffer?
        let bytes = format == tenBit ? 2 : 1, chromaWidth = (width + 1) / 2, chromaHeight = (height + 1) / 2
        if let stride {
            // 行距由 IOSurface 说了算，用来造出解码器不常给但合法的行距。
            let lumaBytes = stride * height
            let surface = try XCTUnwrap(IOSurface(properties: [
                .width: width, .height: height, .pixelFormat: format, .allocSize: lumaBytes + stride * chromaHeight,
                .planeInfo: [
                    [IOSurfacePropertyKey.planeWidth: width, .planeHeight: height, .planeBytesPerRow: stride, .planeOffset: 0, .planeSize: lumaBytes, .planeBytesPerElement: bytes],
                    [IOSurfacePropertyKey.planeWidth: chromaWidth, .planeHeight: chromaHeight, .planeBytesPerRow: stride, .planeOffset: lumaBytes,
                     .planeSize: stride * chromaHeight, .planeBytesPerElement: bytes * 2],
                ],
            ]))
            var unmanaged: Unmanaged<CVPixelBuffer>?
            XCTAssertEqual(CVPixelBufferCreateWithIOSurface(nil, surface, nil, &unmanaged), kCVReturnSuccess)
            created = unmanaged?.takeRetainedValue()
        } else {
            CVPixelBufferCreate(nil, width, height, format, [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary, kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary, &created)
        }
        let picture = try XCTUnwrap(created)
        CVPixelBufferLockBaseAddress(picture, [])
        defer { CVPixelBufferUnlockBaseAddress(picture, []) }
        func store(_ value: Int, plane: Int, element: Int, row: Int) {
            let start = CVPixelBufferGetBaseAddressOfPlane(picture, plane)! + row * CVPixelBufferGetBytesPerRowOfPlane(picture, plane) + element * bytes
            if bytes == 2 { start.storeBytes(of: UInt16(value) << 6, as: UInt16.self) } else { start.storeBytes(of: UInt8(value), as: UInt8.self) }
        }
        for y in 0..<height { for x in 0..<width { store(luma(x, y), plane: 0, element: x, row: y) } }
        for y in 0..<chromaHeight {
            for x in 0..<chromaWidth {
                let (cb, cr) = chroma(x, y)
                store(cb, plane: 1, element: x * 2, row: y)
                store(cr, plane: 1, element: x * 2 + 1, row: y)
            }
        }
        return picture
    }

    /// 每个色块盖住 2×2 个亮度像素，正好一个色度像素。
    static func blocks(columns: Int, rows: Int, format: OSType = videoRange, color: (Int, Int) -> ColorCode) throws -> CVPixelBuffer {
        try painted(width: columns * 2, height: rows * 2, format: format, luma: { color($0 / 2, $1 / 2).y }, chroma: { let code = color($0, $1); return (code.cb, code.cr) })
    }
}

final class RenderColorTests: XCTestCase {
    private func assertClose(_ actual: SIMD3<Int>, _ expected: SIMD3<Double>, within tolerance: Int, _ message: @autoclosure () -> String, line: UInt = #line) {
        for channel in 0..<3 where abs(actual[channel] - Int(expected[channel].rounded())) > tolerance {
            XCTFail("\(message())：应为 \(expected)，实际 \(actual)", line: line)
            return
        }
    }

    /// 被控端采集到的就是 sRGB 数值，标签写的却是 709。照标签再转一次传递函数，灰阶会整体发暗。
    func testEveryGreyLevelSurvivesWithinOneStep() throws {
        let bench = try RenderBench()
        for format in [CVPixelBuffer.videoRange, CVPixelBuffer.fullRange] {
            let picture = try CVPixelBuffer.blocks(columns: 256, rows: 1, format: format) { column, _ in ColorCode(grey: Double(column) / 255, format: format) }
            let result = try bench.render(picture)
            for level in 0...255 { assertClose(result[level * 2, 0], SIMD3(repeating: Double(level)), within: 1, "\(format) 灰阶 \(level)") }
        }
    }

    func testColoursSurviveWithinTwoSteps() throws {
        let bench = try RenderBench()
        for (format, scale) in [(CVPixelBuffer.videoRange, 255.0), (CVPixelBuffer.fullRange, 255), (CVPixelBuffer.tenBit, 1_023)] {
            func color(_ column: Int, _ row: Int) -> SIMD3<Double> { SIMD3(Double(column / 9), Double(row), Double(column % 9)) / 8 }
            // 每种颜色占 3×3 个色度像素，只看中间，不受旁边颜色插值的影响。
            let picture = try CVPixelBuffer.blocks(columns: 81 * 3, rows: 9 * 3, format: format) { column, row in
                let rgb = color(column / 3, row / 3)
                return ColorCode(red: rgb.x, green: rgb.y, blue: rgb.z, format: format)
            }
            let result = try bench.render(picture)
            for row in 0..<9 { for column in 0..<81 { assertClose(result[column * 6 + 2, row * 6 + 2], color(column, row) * scale, within: 2, "\(format) 颜色 \(column),\(row)") } }
        }
    }

    /// 天空和阴影这种缓慢变化的地方，两个相邻的编码值画成同一个值就会出现一条条的断层。
    func testTenBitRampHasNoSteps() throws {
        let picture = try CVPixelBuffer.painted(width: 877, height: 2, format: CVPixelBuffer.tenBit, luma: { x, _ in 64 + x }, chroma: { _, _ in (512, 512) })
        let result = try RenderBench().render(picture)
        for x in 0..<877 {
            assertClose(result[x, 0], SIMD3(repeating: Double(x) / 876 * 1_023), within: 1, "第 \(x) 级")
            if x > 0 { XCTAssertGreaterThan(result[x, 0].y, result[x - 1, 0].y, "第 \(x) 级和前一级一样") }
        }
    }

    /// 视频范围之外的值（比黑更黑、比白更白）编码后很常见，不能绕回来变成别的颜色。
    func testValuesOutsideVideoRangeAreClipped() throws {
        let picture = try CVPixelBuffer.painted(width: 4, height: 2, luma: { x, _ in x < 2 ? 0 : 255 }, chroma: { _, _ in (128, 128) })
        let result = try RenderBench().render(picture)
        XCTAssertEqual(result[0, 0], SIMD3(repeating: 0))
        XCTAssertEqual(result[3, 0], SIMD3(repeating: 255))
    }

    /// 左红右蓝。色度的位置差半个像素，彩色小字的边上就会多一圈杂色。
    func testColourEdgesFallWhereTheBufferSaysTheChromaIs() throws {
        let bench = try RenderBench(), red = ColorCode(red: 0.8, green: 0.2, blue: 0.2, format: CVPixelBuffer.videoRange)
        let blue = ColorCode(red: 0.2, green: 0.2, blue: 0.8, format: CVPixelBuffer.videoRange)
        /// 第 8 个色度像素开始变蓝。返回分界两边各个亮度像素里蓝色占多少。
        func blueShare(_ location: CFString?, isVertical: Bool, at positions: ClosedRange<Int>) throws -> [Double] {
            let picture = try CVPixelBuffer.painted(width: 32, height: 32, luma: { _, _ in 110 }, chroma: { x, y in
                let code = (isVertical ? y : x) < 8 ? red : blue
                return (code.cb, code.cr)
            })
            if let location { CVBufferSetAttachment(picture, kCVImageBufferChromaLocationTopFieldKey, location, .shouldPropagate) }
            let result = try bench.render(picture)
            func value(_ position: Int) -> Double { Double(isVertical ? result[5, position].z : result[position, 5].z) }
            return positions.map { (value($0) - value(0)) / (value(31) - value(0)) }
        }
        func assertShares(_ shares: [Double], _ expected: [Double], _ message: String, line: UInt = #line) {
            for (share, expected) in zip(shares, expected) { XCTAssertEqual(share, expected, accuracy: 0.02, message, line: line) }
        }
        // 靠左：偶数列正好落在色度像素上，奇数列在两个中间。没写标签时系统的约定也是靠左。
        for location in [nil, kCVImageBufferChromaLocation_Left] {
            try assertShares(blueShare(location, isVertical: false, at: 13...17), [0, 0, 0.5, 1, 1], "靠左，水平")
            try assertShares(blueShare(location, isVertical: true, at: 13...17), [0, 0, 0.25, 0.75, 1], "靠左，垂直方向在中间")
        }
        try assertShares(blueShare(kCVImageBufferChromaLocation_Center, isVertical: false, at: 13...17), [0, 0, 0.25, 0.75, 1], "居中")
        try assertShares(blueShare(kCVImageBufferChromaLocation_TopLeft, isVertical: false, at: 13...17), [0, 0, 0.5, 1, 1], "左上，水平")
        try assertShares(blueShare(kCVImageBufferChromaLocation_TopLeft, isVertical: true, at: 13...17), [0, 0, 0.5, 1, 1], "左上，垂直")
    }

    /// 代码编辑器里粉的、蓝的、红的小字。色度只有四分之一的点，直接放大时边上会糊成一圈。
    func testColouredTextKeepsItsEdges() throws {
        let width = 480, height = 216, original = try Self.colouredText(width: width, height: height)
        func code(_ x: Int, _ y: Int) -> ColorCode {
            let color = original[min(y, height - 1) * width + min(max(x, 0), width - 1)]
            return ColorCode(red: color.x, green: color.y, blue: color.z, format: CVPixelBuffer.videoRange)
        }
        let picture = try CVPixelBuffer.painted(width: width, height: height, luma: { code($0, $1).y }, chroma: { column, row in
            // 靠左取样：左右各占四分之一，自己占一半，上下两行平均。
            let nearby = [(-1, 1), (0, 2), (1, 1)].flatMap { offset, share in [0, 1].map { (code(column * 2 + offset, row * 2 + $0), share) } }
            return (nearby.reduce(4) { $0 + $1.0.cb * $1.1 } / 8, nearby.reduce(4) { $0 + $1.0.cr * $1.1 } / 8)
        })
        let result = try RenderBench().render(picture)
        var squares = 0.0, edges = 0
        for y in 0..<height - 1 {
            for x in 0..<width - 1 {
                let here = original[y * width + x], right = original[y * width + x + 1] - here, below = original[(y + 1) * width + x] - here
                guard (right * right).sum() + (below * below).sum() > 0.01 else { continue }
                let shown = result[x, y], error = SIMD3(Double(shown.x), Double(shown.y), Double(shown.z)) - here * 255
                squares += (error * error).sum() / 3
                edges += 1
            }
        }
        XCTAssertGreaterThan(edges, 5_000)
        XCTAssertGreaterThan(10 * log10(255 * 255 / (squares / Double(edges))), 30, "字边上的颜色和原图差得太多（分贝）")
    }

    /// 每个像素的颜色，0...1，从左上角起一行行排。
    private static func colouredText(width: Int, height: Int) throws -> [SIMD3<Double>] {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)),
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(srgbRed: 0.12, green: 0.12, blue: 0.14, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        // 两倍屏上的 12 点等宽字。
        let colors: [(Double, Double, Double)] = [(0.99, 0.37, 0.64), (0.40, 0.72, 0.64), (0.99, 0.42, 0.36), (0.36, 0.85, 1), (0.82, 0.75, 0.41), (0.63, 0.57, 0.96)]
        for (line, color) in colors.enumerated() {
            let text = NSAttributedString(string: "func capture() -> 远程桌面 { 0123456789 }", attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: 24, weight: .regular), .foregroundColor: NSColor(srgbRed: color.0, green: color.1, blue: color.2, alpha: 1),
            ])
            context.textPosition = CGPoint(x: 8, y: line * 36 + 10)
            CTLineDraw(CTLineCreateWithAttributedString(text), context)
        }
        let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        return (0..<width * height).map { SIMD3(Double(bytes[$0 * 4]), Double(bytes[$0 * 4 + 1]), Double(bytes[$0 * 4 + 2])) / 255 }
    }
}

final class RendererLifetimeTests: XCTestCase {
    /// 关窗口时最后几张往往还在 GPU 上，读完了系统才在自己的线程上把纹理还回去。管纹理的缓存偏偏在那一刻没了，整个 app 当场崩溃。
    func testRendererCanGoAwayTheMomentTheGPUIsDone() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let picture = try CVPixelBuffer.painted(width: 640, height: 360, luma: { _, _ in 120 }, chroma: { _, _ in (128, 128) })
        for round in 0..<600 {
            let last = try autoreleasepool {
                let bench = try RenderBench(device: device), target = try bench.target(320, 200, .bgra8Unorm)
                let drawn = try (0..<4).map { _ in
                    let commands = try bench.renderer.draw(picture, into: target)
                    commands.commit()
                    return commands
                }
                // 放手要正好赶上还纹理的那几微秒，睡一下再放就错过了。
                while drawn[round % 4].status.rawValue < MTLCommandBufferStatus.completed.rawValue {}
                return drawn[3]
            }
            last.waitUntilCompleted()
        }
    }
}

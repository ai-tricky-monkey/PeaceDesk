import CoreGraphics
import CoreText
import CoreVideo
import PeaceDeskMedia
import Foundation

/// 合成的屏幕内容：一长页带颜色的代码，本机测试和基准用它代替录屏。
///
/// 左上角画着帧编号，压缩后仍能读回来，用来判断对面此刻显示的是哪一帧。
public final class SyntheticScreen: @unchecked Sendable {
    public let width: Int
    public let height: Int
    public let color: PictureColor
    /// 可以滚动到的最大行。
    public let maxOffset: Int

    // 建好之后只读，可以多线程同时取帧。
    private let luma: [UInt8]
    private let chroma: [UInt8]
    private let pool: CVPixelBufferPool

    private static let markerBits = 24, markerSize = 16

    /// - Parameter pages: 页面总长是屏幕高度的几倍。
    public init(width: Int, height: Int, pages: Int = 3, color: PictureColor = .standard) {
        self.width = width
        self.height = height
        self.color = color
        let total = height * max(1, pages)
        maxOffset = total - height
        (luma, chroma) = Self.drawPage(width: width, height: total)
        var created: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, nil, [
            kCVPixelBufferPixelFormatTypeKey: color.pixelFormat, kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary, kCVPixelBufferMetalCompatibilityKey: true,
        ] as CFDictionary, &created)
        pool = created!
    }

    /// - Parameters:
    ///   - offset: 页面向上滚动了多少行，取偶数。
    ///   - marker: 写进左上角的编号。
    public func frame(offset: Int, marker: Int, capturedAt: UInt64) -> VideoFrame {
        var created: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &created)
        let pixels = created!
        color.tag(pixels)
        CVPixelBufferLockBaseAddress(pixels, [])
        defer { CVPixelBufferUnlockBaseAddress(pixels, []) }
        let start = min(maxOffset, max(0, offset)) & ~1
        copy(luma, from: start, rows: height, toPlane: 0, of: pixels)
        copy(chroma, from: start / 2, rows: height / 2, toPlane: 1, of: pixels)
        drawMarker(marker, in: pixels)
        return VideoFrame(pixels: pixels, capturedAt: capturedAt)
    }

    /// 每帧滚动 12 行，到底后从头开始。
    public func scrolling(_ index: Int, capturedAt: UInt64) -> VideoFrame {
        frame(offset: (index * 12) % max(1, maxOffset), marker: index, capturedAt: capturedAt)
    }

    /// 读回左上角的编号。画面坏掉时多半读到不合理的值。
    public static func marker(in pixels: CVPixelBuffer) -> Int {
        CVPixelBufferLockBaseAddress(pixels, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        let base = CVPixelBufferGetBaseAddressOfPlane(pixels, 0)!, stride = CVPixelBufferGetBytesPerRowOfPlane(pixels, 0)
        let isTenBit = PictureColor(of: pixels) == .hdr
        return (0..<markerBits).reduce(0) { value, bit in
            let x = bit * markerSize + markerSize / 2, row = base + markerSize / 2 * stride
            let isSet = isTenBit ? row.load(fromByteOffset: x * 2, as: UInt16.self) > 0x8000 : row.load(fromByteOffset: x, as: UInt8.self) > 128
            return isSet ? value | 1 << bit : value
        }
    }

    private func copy(_ source: [UInt8], from first: Int, rows: Int, toPlane plane: Int, of pixels: CVPixelBuffer) {
        let base = CVPixelBufferGetBaseAddressOfPlane(pixels, plane)!, stride = CVPixelBufferGetBytesPerRowOfPlane(pixels, plane)
        source.withUnsafeBytes { source in
            for row in 0..<rows {
                let from = source.baseAddress! + (first + row) * width, to = base + row * stride
                if color == .hdr {
                    let wide = to.assumingMemoryBound(to: UInt16.self), narrow = from.assumingMemoryBound(to: UInt8.self)
                    for x in 0..<width { wide[x] = UInt16(narrow[x]) << 8 }
                } else {
                    to.copyMemory(from: from, byteCount: width)
                }
            }
        }
    }

    private func drawMarker(_ marker: Int, in pixels: CVPixelBuffer) {
        let base = CVPixelBufferGetBaseAddressOfPlane(pixels, 0)!, stride = CVPixelBufferGetBytesPerRowOfPlane(pixels, 0)
        for y in 0..<Self.markerSize {
            for x in 0..<Self.markerBits * Self.markerSize {
                let value: UInt8 = marker >> (x / Self.markerSize) & 1 == 1 ? 235 : 16
                if color == .hdr {
                    (base + y * stride).storeBytes(of: UInt16(value) << 8, toByteOffset: x * 2, as: UInt16.self)
                } else {
                    (base + y * stride).storeBytes(of: value, toByteOffset: x, as: UInt8.self)
                }
            }
        }
    }

    private static func drawPage(width: Int, height: Int) -> (luma: [UInt8], chroma: [UInt8]) {
        let stride = width * 4
        var bitmap = [UInt8](repeating: 0, count: stride * height)
        bitmap.withUnsafeMutableBytes { buffer in
            let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: stride,
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                    bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
            context.setFillColor(CGColor(srgbRed: 0.12, green: 0.13, blue: 0.16, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            let font = CTFontCreateWithName("Menlo" as CFString, 24, nil), lineHeight = 34
            let palette = [CGColor(srgbRed: 0.85, green: 0.87, blue: 0.9, alpha: 1), CGColor(srgbRed: 0.95, green: 0.45, blue: 0.45, alpha: 1),
                           CGColor(srgbRed: 0.5, green: 0.8, blue: 0.5, alpha: 1), CGColor(srgbRed: 0.45, green: 0.65, blue: 0.95, alpha: 1)]
            let words = ["func", "let", "return", "session", "encoder", "画面", "延迟", "packet", "if", "guard", "frame", "0x7F", "self", "async", "主控端", "nil"]
            var seed: UInt64 = 7
            func random(_ bound: Int) -> Int {
                seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                return Int(seed >> 33) % bound
            }
            for line in 0..<height / lineHeight {
                var x = CGFloat(40 + random(6) * 40)
                while x < CGFloat(width) * 0.9 {
                    let attributes = [kCTFontAttributeName: font, kCTForegroundColorAttributeName: palette[random(palette.count)]] as CFDictionary
                    let text = CFAttributedStringCreate(nil, words[random(words.count)] + "\(random(90)) " as CFString, attributes)!
                    let drawn = CTLineCreateWithAttributedString(text)
                    context.textPosition = CGPoint(x: x, y: CGFloat(height - (line + 1) * lineHeight + 8))
                    CTLineDraw(drawn, context)
                    x += CTLineGetTypographicBounds(drawn, nil, nil, nil)
                    if random(9) == 0 { break }
                }
            }
        }
        var luma = [UInt8](repeating: 0, count: width * height), chroma = [UInt8](repeating: 128, count: width * height / 2)
        // 整页有几千万个像素，按行分给各个核。
        nonisolated(unsafe) let source = bitmap.withUnsafeBufferPointer { $0 }, y = luma.withUnsafeMutableBufferPointer { $0 }, uv = chroma.withUnsafeMutableBufferPointer { $0 }
        withExtendedLifetime(bitmap) {
            DispatchQueue.concurrentPerform(iterations: height / 2) { pair in
                for row in [pair * 2, pair * 2 + 1] {
                    for x in 0..<width {
                        let p = row * stride + x * 4, b = Float(source[p]), g = Float(source[p + 1]), r = Float(source[p + 2])
                        y[row * width + x] = UInt8(16 + (0.2126 * r + 0.7152 * g + 0.0722 * b) * 219 / 255 + 0.5)
                    }
                }
                for x in Swift.stride(from: 0, to: width - 1, by: 2) {
                    let p = pair * 2 * stride + x * 4, q = p + stride
                    let b = (Float(source[p]) + Float(source[q])) / 2, g = (Float(source[p + 1]) + Float(source[q + 1])) / 2, r = (Float(source[p + 2]) + Float(source[q + 2])) / 2
                    let level = 0.2126 * r + 0.7152 * g + 0.0722 * b
                    uv[pair * width + x] = UInt8(128.5 + (b - level) / 1.8556 * 224 / 255)
                    uv[pair * width + x + 1] = UInt8(128.5 + (r - level) / 1.5748 * 224 / 255)
                }
            }
        }
        return (luma, chroma)
    }
}

/// 还原画面和原图有多接近。
public enum PictureQuality {
    /// 亮度的峰值信噪比，单位 dB，抽样计算。尺寸不同返回 nil。
    public static func luma(_ a: CVPixelBuffer, _ b: CVPixelBuffer) -> Double? {
        guard CVPixelBufferGetWidth(a) == CVPixelBufferGetWidth(b), CVPixelBufferGetHeight(a) == CVPixelBufferGetHeight(b),
              CVPixelBufferGetPixelFormatType(a) == CVPixelBufferGetPixelFormatType(b) else { return nil }
        CVPixelBufferLockBaseAddress(a, .readOnly)
        CVPixelBufferLockBaseAddress(b, .readOnly)
        defer {
            CVPixelBufferUnlockBaseAddress(a, .readOnly)
            CVPixelBufferUnlockBaseAddress(b, .readOnly)
        }
        let first = CVPixelBufferGetBaseAddressOfPlane(a, 0)!, second = CVPixelBufferGetBaseAddressOfPlane(b, 0)!
        let firstStride = CVPixelBufferGetBytesPerRowOfPlane(a, 0), secondStride = CVPixelBufferGetBytesPerRowOfPlane(b, 0)
        let isTenBit = PictureColor(of: a) == .hdr
        var sum = 0.0, count = 0
        for y in stride(from: 0, to: CVPixelBufferGetHeight(a), by: 5) {
            for x in stride(from: 0, to: CVPixelBufferGetWidth(a), by: 3) {
                let difference = isTenBit
                    ? (Double((first + y * firstStride).load(fromByteOffset: x * 2, as: UInt16.self)) - Double((second + y * secondStride).load(fromByteOffset: x * 2, as: UInt16.self))) / 257
                    : Double((first + y * firstStride).load(fromByteOffset: x, as: UInt8.self)) - Double((second + y * secondStride).load(fromByteOffset: x, as: UInt8.self))
                sum += difference * difference
                count += 1
            }
        }
        let mean = sum / Double(count)
        return mean < 0.0001 ? 99 : 10 * log10(255 * 255 / mean)
    }
}

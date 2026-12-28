import CoreGraphics
import CoreVideo
import PeaceDeskCore
import Foundation
import ImageIO
import Metal
import simd
import UniformTypeIdentifiers

/// 把一张画面存成图片，给人粘贴到别处。
public enum PictureSnapshot {
    /// 原来的大小，没有黑边，颜色是普通的 sRGB。一张 5K 的要几百毫秒，别在主线程上调。
    public static func png(of picture: CVPixelBuffer) throws -> Data {
        let renderer = try PictureRenderer(), size = PictureRenderer.visibleArea(of: picture).size, width = Int(size.width), height = Int(size.height), color = PictureColor(of: picture)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: color.textureFormat, width: width, height: height, mipmapped: false)
        descriptor.usage = .renderTarget
        descriptor.storageMode = .shared
        // 再大系统会直接让应用崩溃，不是返回 nil。
        guard max(width, height) <= 16_384, let target = renderer.device.makeTexture(descriptor: descriptor) else { throw VideoError(action: String(localized: "拷贝画面"), status: kCVReturnInvalidSize) }
        let commands = try renderer.draw(picture, into: target)
        commands.commit()
        commands.waitUntilCompleted()
        if let error = commands.error { throw error }
        var pixels = Data(count: width * height * 4)
        pixels.withUnsafeMutableBytes {
            target.getBytes($0.baseAddress!, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
            if color == .hdr { convertToStandard($0.bindMemory(to: UInt32.self)) }
        }
        return try png(pixels, width: width, height: height)
    }

    private static func png(_ pixels: Data, width: Int, height: Int) throws -> Data {
        let png = NSMutableData(), layout = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB), let provider = CGDataProvider(data: pixels as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: space, bitmapInfo: layout, provider: provider,
                                  decode: nil, shouldInterpolate: false, intent: .defaultIntent),
              let file = CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil) else { throw VideoError(action: String(localized: "拷贝画面"), status: kCVReturnError) }
        CGImageDestinationAddImage(file, image, nil)
        guard CGImageDestinationFinalize(file) else { throw VideoError(action: String(localized: "拷贝画面"), status: kCVReturnError) }
        return png as Data
    }

    /// 把 10 位的 BT.2020 加 PQ 就地换成 8 位的 sRGB。
    ///
    /// 桌面的白（100 尼特）正好是白，桌面上的颜色都不变，比它更亮的高光到白为止。交给系统换的话，它会为了留住高光把整个桌面压暗。
    private static func convertToStandard(_ pixels: UnsafeMutableBufferPointer<UInt32>) {
        let light = (0..<1_024).map { code -> Float in
            let power = pow(Double(code) / 1_023, 32 / 2_523)
            return Float(100 * pow(max(power - 3_424 / 4_096, 0) / (2_413 / 128 - 2_392 / 128 * power), 16_384 / 2_610))
        }
        let steps: Float = 16_383, encoded = (0...Int(steps)).map { step -> UInt32 in
            let level = Double(step) / Double(steps)
            return UInt32((255 * (level <= 0.003_130_8 ? 12.92 * level : 1.055 * pow(level, 1 / 2.4) - 0.055)).rounded())
        }
        let standard = simd_float3x3(columns: (SIMD3(1.660_491, -0.124_550, -0.018_151), SIMD3(-0.587_641, 1.132_900, -0.100_579), SIMD3(-0.072_850, -0.008_349, 1.118_730)))
        light.withUnsafeBufferPointer { light in
            encoded.withUnsafeBufferPointer { encoded in
                for index in pixels.indices {
                    let pixel = pixels[index], color = SIMD3(light[Int(pixel & 1_023)], light[Int(pixel >> 10 & 1_023)], light[Int(pixel >> 20 & 1_023)])
                    let level = SIMD3<Int>(simd_clamp(standard * color, .zero, .one) * steps + 0.5)
                    pixels[index] = encoded[level.x] << 16 | encoded[level.y] << 8 | encoded[level.z]
                }
            }
        }
    }
}

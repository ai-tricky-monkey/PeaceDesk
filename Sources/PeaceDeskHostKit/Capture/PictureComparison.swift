import Accelerate
import PeaceDeskMedia

/// 两张画面是不是大致一样。
///
/// 只比缩到很小之后的亮度：一张是流里的原图，一张是系统缩小过的截图，逐像素比总会有差别。
enum PictureComparison {
    private static let columns = 48, rows = 27
    /// 满量程 65535。按 4K 屏上满屏小字算过：系统用最差的办法缩小，误差是 6/255；新打六个字，那一格就差 12/255 以上；时钟走一个数字约 2/255。
    private static let obvious = 9 * 257

    /// 比不了（格式不同或认不出）时算一样：没有证据就不去打断画面。
    static func looksSame(_ first: CVPixelBuffer, _ second: CVPixelBuffer) -> Bool {
        guard CVPixelBufferGetPixelFormatType(first) == CVPixelBufferGetPixelFormatType(second), let first = shrink(first), let second = shrink(second) else { return true }
        return zip(first, second).allSatisfy { abs($0 - $1) < obvious }
    }

    private static func shrink(_ pixels: CVPixelBuffer) -> [Int]? {
        guard CVPixelBufferLockBaseAddress(pixels, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        var luma = vImage_Buffer(data: CVPixelBufferGetBaseAddressOfPlane(pixels, 0), height: vImagePixelCount(CVPixelBufferGetHeightOfPlane(pixels, 0)),
                                 width: vImagePixelCount(CVPixelBufferGetWidthOfPlane(pixels, 0)), rowBytes: CVPixelBufferGetBytesPerRowOfPlane(pixels, 0))
        guard luma.data != nil else { return nil }
        switch CVPixelBufferGetPixelFormatType(pixels) {
        case PictureColor.standard.pixelFormat: return shrink(&luma, as: UInt8.self, vImageScale_Planar8)?.map { Int($0) * 257 }
        case PictureColor.hdr.pixelFormat: return shrink(&luma, as: UInt16.self, vImageScale_Planar16U)?.map(Int.init)
        default: return nil
        }
    }

    private typealias Scale = (UnsafePointer<vImage_Buffer>, UnsafePointer<vImage_Buffer>, UnsafeMutableRawPointer?, vImage_Flags) -> vImage_Error

    private static func shrink<Sample: FixedWidthInteger>(_ luma: inout vImage_Buffer, as type: Sample.Type, _ scale: Scale) -> [Sample]? {
        var result = [Sample](repeating: 0, count: columns * rows)
        let error = result.withUnsafeMutableBytes {
            var small = vImage_Buffer(data: $0.baseAddress, height: vImagePixelCount(rows), width: vImagePixelCount(columns), rowBytes: columns * MemoryLayout<Sample>.stride)
            return scale(&luma, &small, nil, vImage_Flags(kvImageHighQualityResampling))
        }
        return error == kvImageNoError ? result : nil
    }
}

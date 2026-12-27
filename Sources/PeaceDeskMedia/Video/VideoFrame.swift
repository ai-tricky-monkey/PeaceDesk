import CoreMedia
import CoreVideo
import Foundation

/// 一帧画面。
///
/// 像素缓冲在采集、编码、解码、显示之间只读共享，谁都不再改写它，所以可以跨线程传。
public struct VideoFrame: @unchecked Sendable {
    public let pixels: CVPixelBuffer
    /// 被控端时钟，微秒。
    public let capturedAt: UInt64
    /// 和上一张相比变了多大一块，占整屏的比例。不知道就当全变了。
    public var changedShare: Double

    public init(pixels: CVPixelBuffer, capturedAt: UInt64, changedShare: Double = 1) {
        self.pixels = pixels
        self.capturedAt = capturedAt
        self.changedShare = changedShare
    }

    public var width: Int { CVPixelBufferGetWidth(pixels) }
    public var height: Int { CVPixelBufferGetHeight(pixels) }
}

/// 画面里的数值代表什么颜色。
///
/// 采集缓冲、编码会话、码流三处的标签必须完全一致，差一项系统就会逐帧悄悄转换一次，又慢又偏色。
public enum PictureColor: Sendable {
    /// 数值按 sRGB 编码，但标签写 BT.709：系统采集 sRGB 画面时就是这样标的，显示端再按 sRGB 解释回来。
    case standard
    /// HDR10：BT.2020 加 PQ，10 位。
    case hdr

    public var pixelFormat: OSType {
        switch self {
        case .standard: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        case .hdr: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        }
    }

    var primaries: CFString { self == .hdr ? kCVImageBufferColorPrimaries_ITU_R_2020 : kCVImageBufferColorPrimaries_ITU_R_709_2 }
    var transfer: CFString { self == .hdr ? kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ : kCVImageBufferTransferFunction_ITU_R_709_2 }
    var matrix: CFString { self == .hdr ? kCVImageBufferYCbCrMatrix_ITU_R_2020 : kCVImageBufferYCbCrMatrix_ITU_R_709_2 }

    public func tag(_ pixels: CVPixelBuffer) {
        CVBufferSetAttachment(pixels, kCVImageBufferColorPrimariesKey, primaries, .shouldPropagate)
        CVBufferSetAttachment(pixels, kCVImageBufferTransferFunctionKey, transfer, .shouldPropagate)
        CVBufferSetAttachment(pixels, kCVImageBufferYCbCrMatrixKey, matrix, .shouldPropagate)
    }

    public init(of pixels: CVPixelBuffer) {
        self = CVPixelBufferGetPixelFormatType(pixels) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ? .hdr : .standard
    }
}

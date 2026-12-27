import PeaceDeskCore
import PeaceDeskMedia
import ScreenCaptureKit

/// 一条画面流的参数。
struct CaptureSettings: Equatable, Sendable {
    var width: Int
    var height: Int
    /// 秒。
    var frameInterval: Double
    var color: PictureColor
    var drawsCursor: Bool

    /// 目标里的尺寸和帧率来自主控端，再离谱也要得到能用的参数。
    init(target: CaptureTarget, display: DisplayInfo, color: PictureColor) {
        self.color = color
        drawsCursor = target.drawsCursor
        let framesPerSecond = Double(min(max(target.framesPerSecond, 1), 240))
        let refreshRate = display.refreshRate > 0 ? display.refreshRate : 60
        // 正好等于刷新间隔时，稍微早到一点的帧会被系统丢掉，所以要一半。多出来的由发送端自己挑。
        frameInterval = 1 / max(framesPerSecond, refreshRate) / 2
        (width, height) = Self.fit(width: display.width, height: display.height, maxWidth: target.maxWidth)
    }

    /// 核对画面有没有停住时单独截的那张：除了小，和流里的一样。
    var thumbnail: CaptureSettings {
        var small = self
        (small.width, small.height) = Self.fit(width: width, height: height, maxWidth: 1_280)
        return small
    }

    /// 编码要求宽高都是偶数。
    private static func fit(width: Int, height: Int, maxWidth: Int?) -> (Int, Int) {
        let scale = min(1, Double(max(maxWidth ?? .max, 2)) / Double(max(width, 1)))
        func even(_ length: Int) -> Int { max(2, Int((Double(length) * scale / 2).rounded()) * 2) }
        return (even(width), even(height))
    }
}

extension SCStreamConfiguration {
    static func picture(_ settings: CaptureSettings) -> SCStreamConfiguration {
        let configuration: SCStreamConfiguration
        switch settings.color {
        case .standard:
            configuration = SCStreamConfiguration()
            configuration.pixelFormat = settings.color.pixelFormat
            // 这两个属性不持有字符串，只能给系统常量。
            configuration.colorSpaceName = CGColorSpace.sRGB
            configuration.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        case .hdr:
            // 10 位、BT.2020、PQ，和 `PictureColor.hdr` 一致。
            configuration = SCStreamConfiguration(preset: .captureHDRRecordingPreservedSDRHDR10)
        }
        configuration.width = settings.width
        configuration.height = settings.height
        // 凑成偶数后比例差一点点，保持比例会留出黑边。
        configuration.preservesAspectRatio = false
        configuration.captureResolution = .best
        configuration.minimumFrameInterval = CMTime(seconds: settings.frameInterval, preferredTimescale: 1_000_000)
        configuration.showsCursor = settings.drawsCursor
        // 采集、编码和补画质最多同时压着三四张，再少系统就没有地方写新的。
        configuration.queueDepth = 6
        return configuration
    }
}

extension VideoFrame {
    /// 只收带新画面的。画面没变时系统也会来通知，但没有图。
    init?(captured sample: CMSampleBuffer, at now: UInt64) {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let status = attachments.first?[.status] as? Int,
              // 流的第一张可能标成「开始」。屏幕静止时之后不会再来别的，漏掉它就一直以为没有画面。
              status == SCFrameStatus.complete.rawValue || status == SCFrameStatus.started.rawValue, let pixels = sample.imageBuffer else { return nil }
        PictureColor(of: pixels).tag(pixels)
        self.init(pixels: pixels, capturedAt: now, changedShare: Self.changedShare(attachments[0], of: pixels))
    }

    private static func changedShare(_ info: [SCStreamFrameInfo: Any], of pixels: CVPixelBuffer) -> Double {
        // 头文件说是 NSValue，别的几项给的却是字典，两种都认。
        let rects = (info[.dirtyRects] as? [Any] ?? []).map { ($0 as? NSValue)?.rectValue ?? ($0 as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) } }
        guard !rects.isEmpty, !rects.contains(nil) else { return 1 }
        let changed = rects.reduce(0) { $0 + ($1?.width ?? 0) * ($1?.height ?? 0) }
        return min(1, changed / Double(CVPixelBufferGetWidth(pixels) * CVPixelBufferGetHeight(pixels)))
    }
}

import PeaceDeskCore
import PeaceDeskMedia
import ScreenCaptureKit
import XCTest
@testable import PeaceDeskHostKit

/// 画一张亮度图，`luma` 的参数和返回值都是 0…1。
func makeCapturePixels(width: Int, height: Int, color: PictureColor = .standard, luma: (_ x: Double, _ y: Double) -> Double) -> CVPixelBuffer {
    var pixels: CVPixelBuffer?
    CVPixelBufferCreate(nil, width, height, color.pixelFormat, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pixels)
    let result = pixels!
    CVPixelBufferLockBaseAddress(result, [])
    defer { CVPixelBufferUnlockBaseAddress(result, []) }
    let base = CVPixelBufferGetBaseAddressOfPlane(result, 0)!, rowBytes = CVPixelBufferGetBytesPerRowOfPlane(result, 0)
    for y in 0..<height {
        let row = base + y * rowBytes
        for x in 0..<width {
            let value = luma(Double(x) / Double(width), Double(y) / Double(height))
            switch color {
            case .standard: row.storeBytes(of: UInt8(value * 255), toByteOffset: x, as: UInt8.self)
            case .hdr: row.storeBytes(of: UInt16(value * 1_023) << 6, toByteOffset: 2 * x, as: UInt16.self)
            }
        }
    }
    return result
}

final class CapturePictureTests: XCTestCase {
    private func display(width: Int = 3_840, height: Int = 2_160, refreshRate: Double = 60) -> DisplayInfo {
        DisplayInfo(id: 1, name: "屏", width: width, height: height, refreshRate: refreshRate, scale: 2, isMain: true, isVirtual: false, supportsHDR: false)
    }

    private func settings(maxWidth: Int? = nil, framesPerSecond: Int = 60, on display: DisplayInfo, color: PictureColor = .standard) -> CaptureSettings {
        CaptureSettings(target: CaptureTarget(display: 1, maxWidth: maxWidth, framesPerSecond: framesPerSecond), display: display, color: color)
    }

    // MARK: 尺寸和帧率

    func testCapturesNativePixelsUnlessLimited() {
        let native = settings(on: display())
        XCTAssertEqual([native.width, native.height], [3_840, 2_160])
        let limited = settings(maxWidth: 1_920, on: display())
        XCTAssertEqual([limited.width, limited.height], [1_920, 1_080])
        let small = settings(maxWidth: 1_920, on: display(width: 1_280, height: 800))
        XCTAssertEqual([small.width, small.height], [1_280, 800], "不放大")
    }

    func testSizesAreAlwaysEvenAndInRange() {
        for width in [2, 3, 1_511, 3_023, 5_120] {
            for limit in [nil, .min, -1, 0, 1, 333, 1_001, .max] as [Int?] {
                let size = settings(maxWidth: limit, on: display(width: width, height: width * 9 / 16 + 1))
                XCTAssertEqual([size.width % 2, size.height % 2], [0, 0])
                XCTAssertTrue((2...max(2, width + 1)).contains(size.width), "\(size.width)")
                XCTAssertGreaterThanOrEqual(size.height, 2)
            }
        }
        let empty = settings(on: display(width: 0, height: 0))
        XCTAssertEqual([empty.width, empty.height], [2, 2])
    }

    /// 间隔正好等于刷新间隔时，稍微早到一点的帧会被系统丢掉（实测 144 Hz 只剩 117–125 帧），所以取一半。
    func testAsksForTwiceTheFasterOfScreenAndTarget() {
        XCTAssertEqual(settings(framesPerSecond: 60, on: display(refreshRate: 60)).frameInterval, 1 / 120, accuracy: 1e-9)
        XCTAssertEqual(settings(framesPerSecond: 30, on: display(refreshRate: 120)).frameInterval, 1 / 240, accuracy: 1e-9)
        XCTAssertEqual(settings(framesPerSecond: 120, on: display(refreshRate: 60)).frameInterval, 1 / 240, accuracy: 1e-9)
        XCTAssertEqual(settings(framesPerSecond: 30, on: display(refreshRate: 0)).frameInterval, 1 / 120, accuracy: 1e-9, "刷新率读不到就按 60")
        // 帧率来自网络。
        for hostile in [.min, -1, 0, .max] { XCTAssertTrue((1.0 / 1_000...1).contains(settings(framesPerSecond: hostile, on: display()).frameInterval)) }
    }

    func testThumbnailDiffersOnlyInSize() {
        let full = settings(on: display(width: 3_024, height: 1_964)), small = full.thumbnail
        XCTAssertLessThanOrEqual(small.width, 1_280)
        XCTAssertEqual(Double(small.width) / Double(small.height), 3_024.0 / 1_964, accuracy: 0.01)
        XCTAssertEqual(settings(maxWidth: 640, on: display()).thumbnail.width, 640)
        var restored = small
        (restored.width, restored.height) = (full.width, full.height)
        XCTAssertEqual(restored, full)
    }

    // MARK: 交给系统的参数

    func testStandardPictureIs420vInSRGB() {
        let configuration = SCStreamConfiguration.picture(settings(maxWidth: 1_920, on: display()))
        XCTAssertEqual([configuration.width, configuration.height], [1_920, 1_080])
        XCTAssertEqual(configuration.pixelFormat, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        XCTAssertEqual(configuration.colorSpaceName, CGColorSpace.sRGB)
        XCTAssertEqual(configuration.colorMatrix, CGDisplayStream.yCbCrMatrix_ITU_R_709_2)
        XCTAssertEqual(configuration.captureDynamicRange, .SDR)
        XCTAssertEqual(configuration.minimumFrameInterval.seconds, 1 / 120, accuracy: 1e-5)
        XCTAssertFalse(configuration.showsCursor)
        XCTAssertFalse(configuration.preservesAspectRatio, "凑成偶数会让比例差一点，保持比例就会留黑边")
        XCTAssertFalse(configuration.capturesAudio)
        XCTAssertTrue((5...6).contains(configuration.queueDepth))
    }

    func testHDRPictureIsTenBitPQ() {
        var hdr = settings(on: display(), color: .hdr)
        hdr.drawsCursor = true
        let configuration = SCStreamConfiguration.picture(hdr)
        XCTAssertEqual(configuration.pixelFormat, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
        XCTAssertEqual(configuration.colorSpaceName, CGColorSpace.itur_2100_PQ)
        XCTAssertEqual(configuration.colorMatrix as String, kCVImageBufferYCbCrMatrix_ITU_R_2020 as String)
        XCTAssertEqual(configuration.captureDynamicRange, .hdrCanonicalDisplay)
        XCTAssertTrue(configuration.showsCursor)
        XCTAssertEqual([configuration.width, configuration.height], [3_840, 2_160])
    }

    // MARK: 从系统给的数据里取画面

    private func sample(_ pixels: CVPixelBuffer?, status: SCFrameStatus?, dirtyRects: [Any]? = nil) throws -> CMSampleBuffer {
        var sample: CMSampleBuffer?
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        if let pixels {
            var format: CMVideoFormatDescription?
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pixels, formatDescriptionOut: &format)
            CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pixels, formatDescription: try XCTUnwrap(format), sampleTiming: &timing, sampleBufferOut: &sample)
        } else {
            CMSampleBufferCreateReady(allocator: nil, dataBuffer: nil, formatDescription: nil, sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                      sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sample)
        }
        let result = try XCTUnwrap(sample)
        if let status {
            let attachments = try XCTUnwrap(CMSampleBufferGetSampleAttachmentsArray(result, createIfNecessary: true) as? [NSMutableDictionary])
            attachments.first?[SCStreamFrameInfo.status.rawValue] = status.rawValue
            attachments.first?[SCStreamFrameInfo.dirtyRects.rawValue] = dirtyRects
        }
        return result
    }

    /// 流的第一张可能标成「开始」。屏幕静止时它之后不会再来别的，漏掉它就会一直以为没有画面。
    func testTakesOnlyNewPictures() throws {
        let pixels = makeCapturePixels(width: 64, height: 36) { x, _ in x }
        for status in [.complete, .started] as [SCFrameStatus] {
            let frame = try XCTUnwrap(VideoFrame(captured: sample(pixels, status: status), at: 42))
            XCTAssertTrue(frame.pixels === pixels)
            XCTAssertEqual(frame.capturedAt, 42)
            XCTAssertNil(VideoFrame(captured: try sample(nil, status: status), at: 42))
        }
        for status in [.idle, .blank, .suspended, .stopped] as [SCFrameStatus] {
            XCTAssertNil(VideoFrame(captured: try sample(pixels, status: status), at: 42), "\(status.rawValue)")
        }
        XCTAssertNil(VideoFrame(captured: try sample(pixels, status: nil), at: 42))
    }

    /// 变化小的画面不压画质。系统没说或说得看不懂时，宁可当成全变了。
    func testKnowsHowMuchOfThePictureChanged() throws {
        let pixels = makeCapturePixels(width: 100, height: 50) { x, _ in x }
        func share(_ rects: [Any]?) throws -> Double { try XCTUnwrap(VideoFrame(captured: sample(pixels, status: .complete, dirtyRects: rects), at: 0)).changedShare }
        let small = CGRect(x: 10, y: 10, width: 20, height: 10), half = CGRect(x: 0, y: 0, width: 100, height: 25)
        XCTAssertEqual(try share([NSValue(rect: small)]), 0.04, accuracy: 0.001)
        XCTAssertEqual(try share([small.dictionaryRepresentation, half.dictionaryRepresentation]), 0.54, accuracy: 0.001)
        XCTAssertEqual(try share([NSValue(rect: half), NSValue(rect: half), NSValue(rect: half)]), 1, "重叠的部分算重了，也不能超过整屏")
        XCTAssertEqual(try share(nil), 1)
        XCTAssertEqual(try share([]), 1)
        XCTAssertEqual(try share(["看不懂"]), 1)
    }

    /// 和编码会话的标签差一项，系统就会逐帧悄悄转换。
    func testLabelsEveryPictureTheWayTheEncoderExpects() throws {
        func label(_ pixels: CVPixelBuffer, _ key: CFString) -> String? { CVBufferCopyAttachment(pixels, key, nil) as? String }
        let standard = makeCapturePixels(width: 64, height: 36) { x, _ in x }
        CVBufferSetAttachment(standard, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB, .shouldPropagate)
        _ = VideoFrame(captured: try sample(standard, status: .complete), at: 0)
        XCTAssertEqual(label(standard, kCVImageBufferColorPrimariesKey), kCVImageBufferColorPrimaries_ITU_R_709_2 as String)
        XCTAssertEqual(label(standard, kCVImageBufferTransferFunctionKey), kCVImageBufferTransferFunction_ITU_R_709_2 as String)
        XCTAssertEqual(label(standard, kCVImageBufferYCbCrMatrixKey), kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String)
        let hdr = makeCapturePixels(width: 64, height: 36, color: .hdr) { x, _ in x }
        _ = VideoFrame(captured: try sample(hdr, status: .complete), at: 0)
        XCTAssertEqual(label(hdr, kCVImageBufferTransferFunctionKey), kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String)
    }

    // MARK: 两张画面是不是明显不同

    /// 一个写满小字的窗口，菜单栏上有时钟。`digit` 是时钟最后一位的平均亮度，`word` 是空白处一个单词比周围亮多少，占的地方都和 4K 屏上的一样大。
    private func desktop(width: Int, height: Int, color: PictureColor = .standard, windowAt left: Double = 0.1, digit: Double = 0.3, word: Double = 0) -> CVPixelBuffer {
        makeCapturePixels(width: width, height: height, color: color) { x, y in
            if (0.97..<0.975).contains(x), (0.005..<0.017).contains(y) { return digit }
            if (0.622..<0.648).contains(x), (0.49..<0.505).contains(y) { return 0.3 + word }
            if (left..<left + 0.3).contains(x), (0.2..<0.7).contains(y) { return Int(x * 640) % 3 == 0 && Int(y * 180) % 2 == 0 ? 0.1 : 0.9 }
            return 0.2 + 0.2 * y
        }
    }

    func testScaledCopyLooksTheSame() {
        let full = desktop(width: 1_280, height: 720)
        XCTAssertTrue(PictureComparison.looksSame(full, full))
        XCTAssertTrue(PictureComparison.looksSame(full, desktop(width: 640, height: 360)))
        XCTAssertTrue(PictureComparison.looksSame(desktop(width: 1_280, height: 720, color: .hdr), desktop(width: 640, height: 360, color: .hdr)))
    }

    func testClockTickingIsNotAnObviousDifference() {
        XCTAssertTrue(PictureComparison.looksSame(desktop(width: 1_280, height: 720), desktop(width: 640, height: 360, digit: 0.6)))
    }

    /// 停住的流最容易露馅的地方：整屏没动，只多了刚打的几个字。笔画占四分之一，和背景差 0.8，平均就差 0.2。
    func testNewlyTypedWordIsAnObviousDifference() {
        XCTAssertFalse(PictureComparison.looksSame(desktop(width: 1_280, height: 720), desktop(width: 640, height: 360, word: 0.2)))
    }

    func testMovedWindowIsAnObviousDifference() {
        for color in [.standard, .hdr] as [PictureColor] {
            XCTAssertFalse(PictureComparison.looksSame(desktop(width: 1_280, height: 720, color: color), desktop(width: 640, height: 360, color: color, windowAt: 0.2)))
        }
        let black = makeCapturePixels(width: 640, height: 360) { _, _ in 0 }
        XCTAssertFalse(PictureComparison.looksSame(desktop(width: 1_280, height: 720), black), "锁屏后常见的样子")
    }

    /// 比不了的时候没有证据说它停住了。
    func testIncomparablePicturesCountAsTheSame() {
        let standard = desktop(width: 640, height: 360), hdr = desktop(width: 640, height: 360, color: .hdr, windowAt: 0.5)
        XCTAssertTrue(PictureComparison.looksSame(standard, hdr))
        var bgra: CVPixelBuffer?
        CVPixelBufferCreate(nil, 64, 36, kCVPixelFormatType_32BGRA, nil, &bgra)
        XCTAssertTrue(PictureComparison.looksSame(standard, bgra!))
        XCTAssertTrue(PictureComparison.looksSame(bgra!, bgra!))
        let tiny = makeCapturePixels(width: 2, height: 2) { _, _ in 0.5 }
        XCTAssertTrue(PictureComparison.looksSame(tiny, tiny))
        XCTAssertFalse(PictureComparison.looksSame(standard, tiny))
    }
}

import CoreVideo
import PeaceDeskCore
@testable import PeaceDeskMedia
import PeaceDeskTestKit
import Synchronization
import XCTest

final class VideoCodecTests: XCTestCase {
    private static let screen = SyntheticScreen(width: 1_920, height: 1_200, pages: 4)

    /// 同步编一帧，让测试读起来是一步一步的。
    private func encode(_ frame: VideoFrame, with encoder: VideoEncoder, _ request: VideoEncoder.Request = .init()) -> VideoEncoder.Output? {
        let done = expectation(description: "编码"), output = Mutex<VideoEncoder.Output?>(nil)
        encoder.encode(frame, request: request) { result in
            output.withLock { $0 = result }
            done.fulfill()
        }
        wait(for: [done], timeout: 3)
        return output.withLock { $0 }
    }

    private func encoded(_ frame: VideoFrame, with encoder: VideoEncoder, _ request: VideoEncoder.Request = .init(), line: UInt = #line) throws -> EncodedVideo {
        let output = encode(frame, with: encoder, request)
        guard case .frame(let video)? = output else {
            XCTFail("编码器没有产出：\(String(describing: output))", line: line)
            throw VideoError(action: "编码", status: 0)
        }
        return video
    }

    private static func settings(_ control: EncoderSettings.RateControl) -> EncoderSettings {
        EncoderSettings(width: 1_920, height: 1_200, framesPerSecond: 60, rateControl: control)
    }

    private func frame(_ index: Int) -> VideoFrame { Self.screen.scrolling(index, capturedAt: UInt64(index) * 16_667) }

    func testPictureSurvivesEncodingInBothModes() throws {
        for (control, rate, minimum) in [(EncoderSettings.RateControl.fast, 40_000_000, 40.0), (.lossTolerant, 15_000_000, 36.0)] {
            let encoder = try VideoEncoder(settings: Self.settings(control), bitsPerSecond: rate)
            let decoder = VideoDecoder()
            for index in 0..<30 {
                let source = frame(index), video = try encoded(source, with: encoder)
                XCTAssertEqual(video.isKeyFrame, index == 0, "只有第一帧是关键帧")
                let image = try decoder.decode(video.bytes)
                XCTAssertEqual(SyntheticScreen.marker(in: image), index)
                if index >= 10 { XCTAssertGreaterThan(try XCTUnwrap(PictureQuality.luma(source.pixels, image)), minimum, "\(control) 第 \(index) 帧") }
            }
        }
    }

    /// 申报的帧率很大时，码率仍要按真实帧率分配，否则画面会糊成一片。
    func testDeclaredFrameRateDoesNotStarveThePicture() throws {
        let encoder = try VideoEncoder(settings: Self.settings(.fast), bitsPerSecond: 30_000_000)
        var bytes = 0
        // 每帧跳到完全不同的位置，编码器没有东西可以参考。
        for index in 0..<60 {
            let source = Self.screen.frame(offset: (index * 1_010) % Self.screen.maxOffset, marker: index, capturedAt: UInt64(index) * 16_667)
            bytes += try encoded(source, with: encoder).bytes.count
        }
        let rate = Double(bytes) * 8 / 1.0
        XCTAssertGreaterThan(rate, 15_000_000, "实际只用了 \(rate / 1e6) Mbps")
        XCTAssertLessThan(rate, 60_000_000, "实际用了 \(rate / 1e6) Mbps")
    }

    /// 申报的帧率也不能太大：乘以画面的 16×16 块数超过 2^31 时，系统的编码器第一帧就卡死两分钟。连上 5K 屏的 Mac 会一直黑着，什么提示都没有。
    func testEveryCommonScreenGetsItsFirstPictureAtOnce() throws {
        // MacBook Pro 16 和它选「更多空间」时、4K 屏、iMac 24、5K 带鱼屏、Studio Display（4K 屏选「看起来像 2560×1440」也是这么大）、Pro Display XDR。
        let screens = [(3_456, 2_234), (4_112, 2_658), (3_840, 2_160), (4_480, 2_520), (5_120, 2_160), (5_120, 2_880), (6_016, 3_384)].map { ($0.0, $0.1, PictureColor.standard) }
        for (width, height, color) in screens + [(5_120, 2_880, .hdr)] {
            let encoder = try VideoEncoder(settings: .init(width: width, height: height, framesPerSecond: 60, rateControl: .fast, color: color), bitsPerSecond: 50_000_000)
            let frame = SyntheticScreen(width: width, height: height, pages: 1, color: color).frame(offset: 0, marker: 1, capturedAt: 1)
            let isBack = expectation(description: "\(width)×\(height) \(color) 的第一张")
            // 卡住时这一句两分钟都不返回，不能让测试跟着等。
            DispatchQueue(label: "encode").async { encoder.encode(frame) { if case .frame = $0 { isBack.fulfill() } } }
            wait(for: [isBack], timeout: 3)
        }
    }

    /// 单帧耗时翻倍的那个点跟着申报值走。屏越大申报得越小，会话也要换得越早。
    func testLargeScreensReplaceTheSessionSooner() {
        func settings(_ width: Int, _ height: Int) -> EncoderSettings { EncoderSettings(width: width, height: height, framesPerSecond: 60, rateControl: .fast) }
        XCTAssertEqual(settings(3_456, 2_234).maxFramesPerSession, 150_000)
        let large = settings(5_120, 2_880)
        XCTAssertLessThan(large.maxFramesPerSession, large.declaredFrameRate * 3)
        XCTAssertGreaterThan(large.maxFramesPerSession, 60 * 60 * 10, "十分钟就换一次，画面会老是顿一下")
    }

    func testRefreshFrameRestoresThePictureAfterLoss() throws {
        let encoder = try VideoEncoder(settings: Self.settings(.lossTolerant), bitsPerSecond: 20_000_000)
        let decoder = VideoDecoder()
        var ledger = ReferenceLedger(), decoded: DecodedFrames?, sizes: [Int] = []
        for index in 0..<40 {
            let source = frame(index)
            var request = VideoEncoder.Request()
            if let decoded { request.confirmedReferences = ledger.confirm(decoded) }
            if index == 30 { request.recovery = .refreshReference }
            let video = try encoded(source, with: encoder, request)
            if let token = video.referenceToken { ledger.record(token: token, for: FrameID(UInt32(index))) }
            sizes.append(video.bytes.count)
            // 25–27 丢在路上，28、29 因为断档被扣住。
            if (25..<30).contains(index) { continue }
            if index == 30 {
                XCTAssertTrue(video.isRecoveryPoint)
                XCTAssertFalse(video.isKeyFrame, "对方确认过参考帧，不该动用关键帧")
            }
            let image = try decoder.decode(video.bytes)
            if decoded == nil { decoded = DecodedFrames(latest: FrameID(UInt32(index))) } else { decoded?.insert(FrameID(UInt32(index))) }
            if index >= 30 { XCTAssertGreaterThan(try XCTUnwrap(PictureQuality.luma(source.pixels, image)), 36, "第 \(index) 帧") }
        }
        XCTAssertLessThan(sizes[30], sizes[0], "刷新帧应该比首个关键帧小")
    }

    func testRefreshWithoutConfirmedReferenceStillRecovers() throws {
        let encoder = try VideoEncoder(settings: Self.settings(.lossTolerant), bitsPerSecond: 20_000_000)
        for index in 0..<5 { _ = try encoded(frame(index), with: encoder) }
        let video = try encoded(frame(5), with: encoder, .init(recovery: .refreshReference))
        let fresh = VideoDecoder()
        let image = try fresh.decode(video.bytes)
        XCTAssertEqual(SyntheticScreen.marker(in: image), 5, "没有可引用的帧时，编码器应改发关键帧")
        XCTAssertTrue(video.isKeyFrame)
    }

    /// 默认码控不认识参考帧刷新，问它要也只会照常出一个普通帧。标成可恢复发过去，对方解不开（-12909），白等一个来回才换来关键帧。
    func testFastModeAnswersARefreshRequestWithAKeyFrame() throws {
        let encoder = try VideoEncoder(settings: Self.settings(.fast), bitsPerSecond: 40_000_000), decoder = VideoDecoder()
        for index in 0..<30 {
            let video = try encoded(frame(index), with: encoder, .init(recovery: index == 25 ? .refreshReference : .none))
            XCTAssertEqual(video.isRecoveryPoint, index == 0 || index == 25)
            // 22–24 丢在路上。
            if (22..<25).contains(index) { continue }
            XCTAssertEqual(SyntheticScreen.marker(in: try decoder.decode(video.bytes)), index)
        }
    }

    func testDamagedDataIsReportedAndAKeyFrameRecovers() throws {
        let encoder = try VideoEncoder(settings: Self.settings(.fast), bitsPerSecond: 20_000_000)
        let decoder = VideoDecoder()
        XCTAssertThrowsError(try decoder.decode([])) { _ in }
        XCTAssertThrowsError(try decoder.decode([0, 1, 2, 3])) { _ in }
        XCTAssertThrowsError(try decoder.decode([3, 255, 255, 1])) { _ in }
        XCTAssertThrowsError(try decoder.decode([1, 2, 0, 0x40, 1, 9, 9, 9])) { _ in }
        _ = try decoder.decode(encoded(frame(0), with: encoder).bytes)
        var broken = try encoded(frame(1), with: encoder).bytes
        for index in stride(from: 1, to: broken.count, by: 3) { broken[index] ^= 0xA5 }
        XCTAssertThrowsError(try decoder.decode(broken)) { _ in }
        let key = try encoded(frame(2), with: encoder, .init(recovery: .keyFrame))
        XCTAssertTrue(key.isKeyFrame)
        XCTAssertEqual(SyntheticScreen.marker(in: try decoder.decode(key.bytes)), 2)
    }

    func testBitRateChangeTakesEffect() throws {
        let encoder = try VideoEncoder(settings: Self.settings(.fast), bitsPerSecond: 40_000_000)
        func bytes(_ range: Range<Int>) throws -> Int {
            try range.reduce(0) { total, index in
                let source = Self.screen.frame(offset: (index * 1_010) % Self.screen.maxOffset, marker: index, capturedAt: UInt64(index) * 16_667)
                return total + (try encoded(source, with: encoder).bytes.count)
            }
        }
        _ = try bytes(0..<30)
        let before = try bytes(30..<60)
        try encoder.setBitRate(10_000_000)
        _ = try bytes(60..<90)
        let after = try bytes(90..<120)
        XCTAssertLessThan(Double(after), Double(before) * 0.5, "降码率前 \(before)，之后 \(after)")
    }

    func testTenBitPictureKeepsItsColorTags() throws {
        let screen = SyntheticScreen(width: 1_280, height: 800, color: .hdr)
        let encoder = try VideoEncoder(settings: EncoderSettings(width: 1_280, height: 800, framesPerSecond: 60, rateControl: .fast, color: .hdr), bitsPerSecond: 30_000_000)
        let decoder = VideoDecoder()
        for index in 0..<20 {
            let source = screen.scrolling(index, capturedAt: UInt64(index) * 16_667)
            let image = try decoder.decode(encoded(source, with: encoder).bytes)
            XCTAssertEqual(CVPixelBufferGetPixelFormatType(image), kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
            XCTAssertEqual(CVBufferCopyAttachment(image, kCVImageBufferTransferFunctionKey, nil) as? String, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String)
            XCTAssertEqual(CVBufferCopyAttachment(image, kCVImageBufferColorPrimariesKey, nil) as? String, kCVImageBufferColorPrimaries_ITU_R_2020 as String)
            XCTAssertEqual(SyntheticScreen.marker(in: image), index)
            if index >= 10 { XCTAssertGreaterThan(try XCTUnwrap(PictureQuality.luma(source.pixels, image)), 36, "第 \(index) 帧") }
        }
    }

    /// 低延迟码控不理会单帧上限，整屏换内容时只有画质下限压得住它；放开以后静止的画面还要能补清楚。
    func testCoarseFramesAreSmallAndGetSharpAfterwards() throws {
        func change(minQuantizer: Int?) throws -> (bytes: Int, quality: Double, later: Double) {
            let encoder = try VideoEncoder(settings: Self.settings(.lossTolerant), bitsPerSecond: 10_000_000), decoder = VideoDecoder()
            for index in 0..<30 { _ = try decoder.decode(encoded(frame(index), with: encoder).bytes) }
            let source = Self.screen.frame(offset: 2_400, marker: 30, capturedAt: 30 * 16_667)
            let video = try encoded(source, with: encoder, .init(minQuantizer: minQuantizer))
            let quality = try XCTUnwrap(PictureQuality.luma(source.pixels, decoder.decode(video.bytes)))
            var later = quality
            for index in 31..<76 {
                guard case .frame(let more)? = encode(VideoFrame(pixels: source.pixels, capturedAt: UInt64(index) * 16_667), with: encoder) else { continue }
                later = try XCTUnwrap(PictureQuality.luma(source.pixels, decoder.decode(more.bytes)))
            }
            return (video.bytes.count, quality, later)
        }
        let free = try change(minQuantizer: nil), coarse = try change(minQuantizer: 36)
        XCTAssertLessThan(coarse.bytes * 2, free.bytes)
        XCTAssertGreaterThan(coarse.quality, 30, "糊归糊，字要认得出来")
        XCTAssertGreaterThan(coarse.later, 41)
    }

    /// 会话开头的画面偏糊。桌面静止时系统不再给新帧，要靠反复送同一帧补清楚。
    func testRepeatingAStillPictureMakesItSharp() throws {
        for control in [EncoderSettings.RateControl.fast, .lossTolerant] {
            let encoder = try VideoEncoder(settings: Self.settings(control), bitsPerSecond: 10_000_000)
            let decoder = VideoDecoder(), source = frame(0)
            var quality = 0.0
            for index in 0..<30 {
                let again = VideoFrame(pixels: source.pixels, capturedAt: UInt64(index) * 16_667)
                quality = try XCTUnwrap(PictureQuality.luma(source.pixels, decoder.decode(encoded(again, with: encoder).bytes)))
            }
            XCTAssertGreaterThan(quality, 41, "\(control)")
        }
    }
}

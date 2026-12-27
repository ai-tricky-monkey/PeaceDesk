import CoreMedia
import PeaceDeskMedia
import Foundation
import VideoToolbox

/// 编码器的替身：软件编码，不碰硬件。
///
/// 测连接流程要开关上百个编码会话。硬件编码器的驱动一旦出错，整台 Mac 都会重启，测试不该冒这个险。
/// 画质、码率和快慢都和硬件的不一样，量画面不能用它。它也不会出刷新帧，要的话给关键帧。
final class SoftwareVideoEncoder: VideoEncoding, @unchecked Sendable {
    let settings: EncoderSettings
    private let session: VTCompressionSession
    private let isStuck: @Sendable () -> Bool
    private var lastTime: Int64 = 0

    /// - Parameter isStuck: 为真时交画面和收尾都一去不回，和系统的编码器卡死时一样。
    init(settings: EncoderSettings, bitsPerSecond: Int, isStuck: @escaping @Sendable () -> Bool) throws {
        self.settings = settings
        self.isStuck = isStuck
        var created: VTCompressionSession?
        let specification: [CFString: Any] = [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: false,
                                              kVTVideoEncoderSpecification_EncoderID: "com.apple.videotoolbox.videoencoder.hevc.vcp"]
        let status = VTCompressionSessionCreate(
            allocator: nil, width: Int32(settings.width), height: Int32(settings.height), codecType: kCMVideoCodecType_HEVC,
            encoderSpecification: specification as CFDictionary, imageBufferAttributes: nil,
            compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &created)
        guard status == noErr, let created else { throw VideoError(action: "创建软件编码器", status: status) }
        session = created
        let properties: [(CFString, CFTypeRef)] = [
            (kVTCompressionPropertyKey_RealTime, kCFBooleanTrue), (kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse),
            (kVTCompressionPropertyKey_ExpectedFrameRate, settings.framesPerSecond as CFNumber), (kVTCompressionPropertyKey_MaxKeyFrameInterval, Int32.max as CFNumber),
            (kVTCompressionPropertyKey_ProfileLevel, settings.color == .hdr ? kVTProfileLevel_HEVC_Main10_AutoLevel : kVTProfileLevel_HEVC_Main_AutoLevel),
        ]
        for (key, value) in properties { VTSessionSetProperty(created, key: key, value: value) }
        setBitRate(bitsPerSecond)
    }

    deinit { VTCompressionSessionInvalidate(session) }

    func setBitRate(_ bitsPerSecond: Int) { VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: bitsPerSecond as CFNumber) }

    func encode(_ frame: VideoFrame, request: VideoEncoder.Request, completion: @escaping @Sendable (VideoEncoder.Output) -> Void) {
        if isStuck() {
            waitWhileStuck()
            // 真的卡死时，两分钟后报的就是这个错。
            return completion(.failed(VideoError(action: "编码", status: -17_691)))
        }
        lastTime = max(lastTime + 1, Int64(clamping: frame.capturedAt))
        let options: [CFString: Any]? = request.recovery == .none ? nil : [kVTEncodeFrameOptionKey_ForceKeyFrame: true]
        let status = VTCompressionSessionEncodeFrame(
            session, imageBuffer: frame.pixels, presentationTimeStamp: CMTime(value: lastTime, timescale: 1_000_000), duration: .invalid,
            frameProperties: options as CFDictionary?, infoFlagsOut: nil
        ) { status, _, sample in
            guard let video = sample.flatMap({ VideoEncoder.encodedVideo(from: $0, isRefresh: false) }) else {
                return completion(.failed(VideoError(action: "编码", status: status)))
            }
            completion(.frame(video))
        }
        if status != noErr { completion(.failed(VideoError(action: "编码", status: status))) }
    }

    func finish() {
        waitWhileStuck()
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
    }

    private func waitWhileStuck() { while isStuck() { usleep(10_000) } }
}

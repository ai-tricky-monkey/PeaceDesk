import CoreMedia
import CoreVideo
import PeaceDeskCore
import Foundation
import VideoToolbox

public struct VideoError: Error, Equatable, LocalizedError {
    public var action: String
    public var status: OSStatus

    public init(action: String, status: OSStatus) {
        self.action = action
        self.status = status
    }

    public var errorDescription: String? { String(localized: "\(action)失败（\(status)）") }
}

/// 建编码会话时就定死的参数，任何一项变化都要换一个新会话。
public struct EncoderSettings: Equatable, Sendable {
    public enum RateControl: Sendable {
        /// 默认码控，速度优先。快，但丢帧后只能靠重发或关键帧。
        case fast
        /// 低延迟码控。慢约一半，但能用一张小的刷新帧救回画面。
        case lossTolerant
    }

    public var width: Int
    public var height: Int
    public var framesPerSecond: Int
    public var rateControl: RateControl
    public var color: PictureColor

    public init(width: Int, height: Int, framesPerSecond: Int, rateControl: RateControl, color: PictureColor = .standard) {
        self.width = width
        self.height = height
        self.framesPerSecond = framesPerSecond
        self.rateControl = rateControl
        self.color = color
    }

    /// 默认码控按真实帧率申报时，编满约 3 倍申报值的帧之后单帧耗时会永久翻倍；申报得很大，那个点就推到十几万帧以后。代价是会话开头约 10 帧偏糊；码率按时间戳算，不受影响。
    /// 也不能只管往大了报：它乘以画面的 16×16 块数超过 2^31 时，第一帧交进去就卡死两分钟，一张都不出。5K 屏报 60000 就会这样。
    /// 低延迟码控没有变慢的毛病，申报得很大反而一帧都不出。
    var declaredFrameRate: Int {
        let blocks = ((width + 15) / 16) * ((height + 15) / 16)
        return rateControl == .fast ? min(60_000, 2_000_000_000 / max(1, blocks)) : framesPerSecond
    }

    /// 编满这么多帧就该换一个会话，赶在它变慢之前。
    public var maxFramesPerSession: Int { rateControl == .fast ? declaredFrameRate * 5 / 2 : 150_000 }
}

/// 编出来的一帧，`bytes` 可以直接切包发送。
public struct EncodedVideo: Sendable {
    public var bytes: [UInt8]
    public var isKeyFrame: Bool
    /// 不依赖任何可能丢失的帧。
    public var isRecoveryPoint: Bool
    /// 对方解码成功后要拿它来确认，之后的刷新帧才能引用这一帧。
    public var referenceToken: Int64?
}

/// 一个编码会话。正式的是 `VideoEncoder`，测连接流程时换成软件的，不碰硬件。
public protocol VideoEncoding: Sendable {
    var settings: EncoderSettings { get }
    func setBitRate(_ bitsPerSecond: Int) throws
    /// `completion` 每帧恰好调用一次，按提交顺序，在编码器自己的线程上。
    func encode(_ frame: VideoFrame, request: VideoEncoder.Request, completion: @escaping @Sendable (VideoEncoder.Output) -> Void)
    /// 等已提交的帧都出来。换会话前调用。
    func finish()
}

/// 一个硬件编码会话。
///
/// 会话自身可以跨线程调用；`encode` 由同一条队列依次调用，保证时间戳递增。
public final class VideoEncoder: VideoEncoding, @unchecked Sendable {
    public enum Output: Sendable {
        case frame(EncodedVideo)
        /// 码率不够时低延迟码控会主动不出这一帧，属于正常情况。
        case skipped
        case failed(VideoError)
    }

    public struct Request: Equatable, Sendable {
        public enum Recovery: Sendable { case none, refreshReference, keyFrame }
        public var recovery: Recovery
        public var confirmedReferences: [Int64]
        /// 量化参数至少多大，越大越糊、帧越小。nil 表示不限。只对低延迟码控有效：默认码控自己管得住单帧大小，限制过一次就不会再变清楚。
        public var minQuantizer: Int?
        public init(recovery: Recovery = .none, confirmedReferences: [Int64] = [], minQuantizer: Int? = nil) {
            self.recovery = recovery
            self.confirmedReferences = confirmedReferences
            self.minQuantizer = minQuantizer
        }
    }

    public let settings: EncoderSettings
    private let session: VTCompressionSession
    private var lastTime: Int64 = 0
    private var minQuantizer: Int?

    public init(settings: EncoderSettings, bitsPerSecond: Int) throws {
        self.settings = settings
        // 不强制硬件的话，编码引擎被占用时系统会不声不响地换成软件编码，慢十几倍。
        var specification: [CFString: Any] = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true]
        if settings.rateControl == .lossTolerant { specification[kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = true }
        var created: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: nil, width: Int32(settings.width), height: Int32(settings.height), codecType: kCMVideoCodecType_HEVC,
            encoderSpecification: specification as CFDictionary,
            imageBufferAttributes: [kCVPixelBufferPixelFormatTypeKey: settings.color.pixelFormat] as CFDictionary,
            compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &created)
        guard status == noErr, let created else { throw VideoError(action: String(localized: "创建编码器"), status: status) }
        session = created
        do { try configure(bitsPerSecond: bitsPerSecond) } catch {
            VTCompressionSessionInvalidate(created)
            throw error
        }
    }

    deinit { VTCompressionSessionInvalidate(session) }

    private func configure(bitsPerSecond: Int) throws {
        try set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
        try set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
        try set(kVTCompressionPropertyKey_ExpectedFrameRate, settings.declaredFrameRate as CFNumber)
        try set(kVTCompressionPropertyKey_ProfileLevel, settings.color == .hdr ? kVTProfileLevel_HEVC_Main10_AutoLevel : kVTProfileLevel_HEVC_Main_AutoLevel)
        // 画面要靠对方请求才发关键帧。设成 0 反而会每 120 帧左右自动插一个。
        try set(kVTCompressionPropertyKey_MaxKeyFrameInterval, Int32.max as CFNumber)
        try set(kVTCompressionPropertyKey_ColorPrimaries, settings.color.primaries)
        try set(kVTCompressionPropertyKey_TransferFunction, settings.color.transfer)
        try set(kVTCompressionPropertyKey_YCbCrMatrix, settings.color.matrix)
        switch settings.rateControl {
        case .fast: try set(kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, kCFBooleanTrue)
        case .lossTolerant: try set(kVTCompressionPropertyKey_EnableLTR, kCFBooleanTrue)
        }
        try setBitRate(bitsPerSecond)
        VTCompressionSessionPrepareToEncodeFrames(session)
    }

    public func setBitRate(_ bitsPerSecond: Int) throws {
        try set(kVTCompressionPropertyKey_AverageBitRate, bitsPerSecond as CFNumber)
        // 低延迟码控收下这项却不照做，单帧大小要靠 `minQuantizer`。
        guard settings.rateControl == .fast else { return }
        // 只给平均值时，画面突变那几帧可以远超平均，把发送队列堵住。
        let window = 0.5, bytes = Double(bitsPerSecond) / 8 * window * 1.35
        try set(kVTCompressionPropertyKey_DataRateLimits, [bytes, window] as CFArray)
    }

    private func set(_ key: CFString, _ value: CFTypeRef?) throws {
        let status = VTSessionSetProperty(session, key: key, value: value)
        guard status == noErr else { throw VideoError(action: String(localized: "设置编码器 \(String(describing: key))"), status: status) }
    }

    public func encode(_ frame: VideoFrame, request: Request = Request(), completion: @escaping @Sendable (Output) -> Void) {
        var options: [CFString: Any] = [:]
        // 默认码控不认识参考帧刷新，问它要也只会照常出一个普通帧，断了档的对方解不开。
        let recovery = settings.rateControl == .fast && request.recovery == .refreshReference ? .keyFrame : request.recovery
        switch recovery {
        case .none: break
        case .refreshReference: options[kVTEncodeFrameOptionKey_ForceLTRRefresh] = true
        case .keyFrame: options[kVTEncodeFrameOptionKey_ForceKeyFrame] = true
        }
        if !request.confirmedReferences.isEmpty { options[kVTEncodeFrameOptionKey_AcknowledgedLTRTokens] = request.confirmedReferences.map { $0 as NSNumber } }
        if settings.rateControl == .lossTolerant, request.minQuantizer != minQuantizer {
            minQuantizer = request.minQuantizer
            // 不支持的机型照旧编，只是大帧会大一些。
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MinAllowedFrameQP, value: (minQuantizer ?? 0) as CFNumber)
        }
        // 静止时会反复送同一帧，时间戳仍要递增。
        lastTime = max(lastTime + 1, Int64(clamping: frame.capturedAt))
        let isRefresh = recovery == .refreshReference
        let status = VTCompressionSessionEncodeFrame(
            session, imageBuffer: frame.pixels, presentationTimeStamp: CMTime(value: lastTime, timescale: 1_000_000), duration: .invalid,
            frameProperties: options.isEmpty ? nil : options as CFDictionary, infoFlagsOut: nil
        ) { status, flags, sample in
            if status != noErr { return completion(.failed(VideoError(action: String(localized: "编码"), status: status))) }
            guard !flags.contains(.frameDropped), let sample else { return completion(.skipped) }
            guard let encoded = Self.encodedVideo(from: sample, isRefresh: isRefresh) else {
                return completion(.failed(VideoError(action: String(localized: "读取编码结果"), status: kVTInvalidSessionErr)))
            }
            completion(.frame(encoded))
        }
        if status != noErr { completion(.failed(VideoError(action: String(localized: "编码"), status: status))) }
    }

    public func finish() { VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid) }

    package static func encodedVideo(from sample: CMSampleBuffer, isRefresh: Bool) -> EncodedVideo? {
        guard let data = CMSampleBufferGetDataBuffer(sample) else { return nil }
        let attachments = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]])?.first ?? [:]
        let isKeyFrame = !(attachments[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)
        var sets: [[UInt8]] = []
        if isKeyFrame {
            guard let format = CMSampleBufferGetFormatDescription(sample), let found = FramedVideo.parameterSets(of: format) else { return nil }
            sets = found
        }
        let header = FramedVideo.header(parameterSets: sets), size = CMBlockBufferGetDataLength(data)
        var copied = false
        let bytes = [UInt8](unsafeUninitializedCapacity: header.count + size) { buffer, count in
            _ = buffer.initialize(from: header)
            copied = CMBlockBufferCopyDataBytes(data, atOffset: 0, dataLength: size, destination: buffer.baseAddress! + header.count) == noErr
            count = header.count + size
        }
        guard copied else { return nil }
        let token = (attachments[kVTSampleAttachmentKey_RequireLTRAcknowledgementToken] as? NSNumber)?.int64Value
        return EncodedVideo(bytes: bytes, isKeyFrame: isKeyFrame, isRecoveryPoint: isKeyFrame || isRefresh, referenceToken: token)
    }
}

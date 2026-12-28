import CoreMedia
import CoreVideo
import PeaceDeskCore
import Foundation
import VideoToolbox

/// 一个硬件解码会话，由同一条队列依次调用。
///
/// 只能喂解得开的帧，顺序由 `RecoveryGate` 保证。抛错之后要等下一个关键帧。
public final class VideoDecoder {
    private var session: VTDecompressionSession?
    private var format: CMFormatDescription?

    public init() {}

    deinit { close() }

    public func close() {
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
        format = nil
    }

    public func decode(_ bytes: [UInt8]) throws -> CVPixelBuffer {
        guard let (sets, start) = FramedVideo.parse(bytes) else { throw VideoError(action: String(localized: "读取画面数据"), status: kVTVideoDecoderBadDataErr) }
        if !sets.isEmpty { try prepare(sets) }
        guard let session, let format else { throw VideoError(action: String(localized: "等待关键帧"), status: kVTInvalidSessionErr) }

        let sample = try Self.sample(bytes, from: start, format: format)
        // 不带异步标志时，回调在这次调用返回之前执行完，不会并发访问。
        nonisolated(unsafe) var result: (status: OSStatus, image: CVPixelBuffer?) = (kVTVideoDecoderMalfunctionErr, nil)
        let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { status, _, image, _, _ in
            result = (status, image)
        }
        guard status == noErr, result.status == noErr, let image = result.image else {
            // 解错一次之后会话可能一直报错，留着没有用。
            close()
            throw VideoError(action: String(localized: "解码"), status: status != noErr ? status : result.status)
        }
        return image
    }

    private func prepare(_ sets: [ArraySlice<UInt8>]) throws {
        guard let new = FramedVideo.formatDescription(from: sets) else { throw VideoError(action: String(localized: "读取画面参数"), status: kVTVideoDecoderBadDataErr) }
        if let session, let format, CMFormatDescriptionEqual(new, otherFormatDescription: format) || VTDecompressionSessionCanAcceptFormatDescription(session, formatDescription: new) {
            self.format = new
            return
        }
        close()
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: Self.color(of: new).pixelFormat,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        var created: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(allocator: nil, formatDescription: new, decoderSpecification: nil,
                                                  imageBufferAttributes: attributes as CFDictionary, outputCallback: nil, decompressionSessionOut: &created)
        guard status == noErr, let created else { throw VideoError(action: String(localized: "创建解码器"), status: status) }
        VTSessionSetProperty(created, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        session = created
        format = new
    }

    private static func color(of format: CMFormatDescription) -> PictureColor {
        let transfer = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String
        return transfer == kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String ? .hdr : .standard
    }

    private static func sample(_ bytes: [UInt8], from start: Int, format: CMFormatDescription) throws -> CMSampleBuffer {
        var block: CMBlockBuffer?, sample: CMSampleBuffer?
        var size = bytes.count - start
        var status = CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: size, blockAllocator: nil, customBlockSource: nil,
                                                        offsetToData: 0, dataLength: size, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
        if status == noErr, let block {
            status = bytes.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress! + start, blockBuffer: block, offsetIntoDestination: 0, dataLength: size) }
        }
        if status == noErr {
            status = CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil,
                                               sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample)
        }
        guard status == noErr, let sample else { throw VideoError(action: String(localized: "组装画面数据"), status: status) }
        return sample
    }
}

import CoreMedia
import Foundation

/// 合成的声音：一个纯音，48 kHz 立体声，和系统采集给的格式一样。
public enum SyntheticSound {
    /// - Parameter start: 从第几个采样点起，接着上一段的结尾写，才不会有「咔哒」声。
    public static func tone(frequency: Double = 440, loudness: Float = 0.5, start: Int = 0, frames: Int = 480) -> CMSampleBuffer {
        let samples = (0..<frames).flatMap { index -> [Float] in
            let value = loudness * Float(sin(2 * .pi * frequency * Double(start + index) / 48_000))
            return [value, value]
        }
        var format = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                                                 mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
        var description: CMAudioFormatDescription?, block: CMBlockBuffer?, sample: CMSampleBuffer?
        let size = samples.count * MemoryLayout<Float>.size
        CMAudioFormatDescriptionCreate(allocator: nil, asbd: &format, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &description)
        CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: size, blockAllocator: nil, customBlockSource: nil, offsetToData: 0,
                                           dataLength: size, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
        CMBlockBufferReplaceDataBytes(with: samples, blockBuffer: block!, offsetIntoDestination: 0, dataLength: size)
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block!, formatDescription: description!, sampleCount: frames,
                                                             presentationTimeStamp: CMTime(value: CMTimeValue(start), timescale: 48_000), packetDescriptions: nil, sampleBufferOut: &sample)
        return sample!
    }
}

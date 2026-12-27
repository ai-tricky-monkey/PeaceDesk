import Accelerate
import AudioToolbox
import PeaceDeskCore

public enum AudioStreamError: Error, Equatable {
    case unsupportedBitRate(Int)
    case malformedFrame
    /// 系统的编解码器不接受，附上它的错误码。
    case codec(OSStatus)
    /// 声音设备打不开，常见的是一个输出设备都没有。
    case speaker(OSStatus)
}

extension AudioStreamBasicDescription {
    /// 模块内统一用的格式：48 kHz 立体声 Float32，左右交错。
    static let interleavedStereo = AudioStreamBasicDescription(
        mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagsNativeFloatPacked, mBytesPerPacket: 8,
        mFramesPerPacket: 1, mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
    fileprivate static let opus = AudioStreamBasicDescription(
        mSampleRate: 48_000, mFormatID: kAudioFormatOpus, mFormatFlags: 0, mBytesPerPacket: 0,
        mFramesPerPacket: UInt32(AudioPacket.samplesPerFrame), mBytesPerFrame: 0, mChannelsPerFrame: 2, mBitsPerChannel: 0, mReserved: 0)
}

/// 系统自带的 Opus 编码器，每包 10 ms。不能同时从两个线程用，由持有者加锁。
final class OpusEncoder {
    private let converter: PacketConverter

    init(bitRate: Int) throws {
        // Opus 规定的范围。超出时系统照收，编出来的却不能听。
        guard (6_000...510_000).contains(bitRate) else { throw AudioStreamError.unsupportedBitRate(bitRate) }
        converter = try PacketConverter(from: .interleavedStereo, to: .opus)
        try converter.setBitRate(UInt32(bitRate))
    }

    /// 480 个采样点，左右交错。
    func encode(_ frame: [Float]) throws -> [UInt8] {
        // 缓冲就给到允许的最大长度，这样绝不会得到一个发不出去的包。
        var packet = [UInt8](repeating: 0, count: AudioPacket.maxFrameSize)
        let output = try frame.withUnsafeBytes { input in
            try packet.withUnsafeMutableBytes { try converter.convert(input, packets: AudioPacket.samplesPerFrame, into: $0, atMost: 1) }
        }
        guard output.packets == 1 else { throw AudioStreamError.malformedFrame }
        return Array(packet[..<output.bytes])
    }
}

/// 系统自带的 Opus 解码器。不能同时从两个线程用，由持有者加锁。
final class OpusDecoder {
    /// 包的第一个字节高 5 位说明一帧多长，这些是 10 ms 的。
    private static let tenMillisecondKinds: Set<UInt8> = [0, 4, 8, 12, 14, 18, 22, 26, 30]
    /// 实测报到 10 帧，解码器就完全安静下来了，再多没有区别。
    private static let maxReportedLoss = 10

    private let converter: PacketConverter

    init() throws { converter = try PacketConverter(from: .opus, to: .interleavedStereo) }

    /// 解出 480 个采样点，左右交错。`missing` 是这一帧前面丢了几帧，不说的话接上的那一下可能比原来响得多。
    func decode(_ packet: [UInt8], missing: Int) throws -> [Float] {
        // 最低两位不是 0 说明一包里不止一帧。
        guard let first = packet.first, Self.tenMillisecondKinds.contains(first >> 3), first & 3 == 0 else { throw AudioStreamError.malformedFrame }
        // 空包表示丢了一帧。
        for _ in 0..<min(missing, Self.maxReportedLoss) { _ = try? convert([]) }
        let samples = try convert(packet)
        guard !samples.isEmpty else { throw AudioStreamError.malformedFrame }
        // 刚开始的第一帧会少开头几毫秒，补在前面才接得上后面的。坏数据解出来可能响得吓人，所以要限幅。
        return [Float](repeating: 0, count: 2 * AudioPacket.samplesPerFrame - samples.count) + vDSP.clip(samples, to: -1...1)
    }

    private func convert(_ packet: [UInt8]) throws -> [Float] {
        var samples = [Float](repeating: 0, count: 2 * AudioPacket.samplesPerFrame)
        let output = try packet.withUnsafeBytes { input in
            try samples.withUnsafeMutableBytes { try converter.convert(input, packets: 1, into: $0, atMost: AudioPacket.samplesPerFrame) }
        }
        return Array(samples[..<(2 * output.packets)])
    }
}

/// AudioConverter 的薄封装：给一份输入，取走一份输出。
private final class PacketConverter {
    private static let capacity = 2 * AudioPacket.samplesPerFrame * MemoryLayout<Float>.stride
    /// 这次没有输入了，以后还有。返回「成功、0 个包」会被当成整条流结束。
    private static let noMoreInput: OSStatus = 0x6E6F_6E65

    private let converter: AudioConverterRef
    // 系统可能到下次来要输入时才放手，所以输入放在固定的内存里。
    private let input = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 16)
    private let description = UnsafeMutablePointer<AudioStreamPacketDescription>.allocate(capacity: 1)
    private var waitingPackets: UInt32 = 0

    init(from source: AudioStreamBasicDescription, to destination: AudioStreamBasicDescription) throws {
        var source = source, destination = destination, converter: AudioConverterRef?
        let status = AudioConverterNew(&source, &destination, &converter)
        guard status == noErr, let converter else { throw AudioStreamError.codec(status) }
        self.converter = converter
        description.initialize(to: AudioStreamPacketDescription())
    }

    deinit {
        AudioConverterDispose(converter)
        input.deallocate()
        description.deallocate()
    }

    func setBitRate(_ bitRate: UInt32) throws {
        var bitRate = bitRate
        let status = AudioConverterSetProperty(converter, kAudioConverterEncodeBitRate, UInt32(MemoryLayout<UInt32>.size), &bitRate)
        guard status == noErr else { throw AudioStreamError.codec(status) }
    }

    func convert(_ data: UnsafeRawBufferPointer, packets: Int, into output: UnsafeMutableRawBufferPointer, atMost maxPackets: Int) throws -> (packets: Int, bytes: Int) {
        guard data.count <= Self.capacity else { throw AudioStreamError.malformedFrame }
        if let bytes = data.baseAddress { input.copyMemory(from: bytes, byteCount: data.count) }
        description.pointee.mDataByteSize = UInt32(data.count)
        waitingPackets = UInt32(packets)
        var count = UInt32(maxPackets), produced = AudioStreamPacketDescription()
        var buffers = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(output.count), mData: output.baseAddress))
        let status = AudioConverterFillComplexBuffer(converter, Self.giveInput, Unmanaged.passUnretained(self).toOpaque(), &count, &buffers, &produced)
        guard status == noErr || status == Self.noMoreInput else { throw AudioStreamError.codec(status) }
        return (Int(count), Int(buffers.mBuffers.mDataByteSize))
    }

    private static let giveInput: AudioConverterComplexInputDataProc = { _, packets, buffers, descriptions, context in
        guard let context else { return kAudio_ParamError }
        let source = Unmanaged<PacketConverter>.fromOpaque(context).takeUnretainedValue()
        packets.pointee = source.waitingPackets
        buffers.pointee.mBuffers.mData = source.input
        buffers.pointee.mBuffers.mDataByteSize = source.waitingPackets > 0 ? source.description.pointee.mDataByteSize : 0
        guard source.waitingPackets > 0 else { return PacketConverter.noMoreInput }
        source.waitingPackets = 0
        descriptions?.pointee = source.description
        return noErr
    }
}

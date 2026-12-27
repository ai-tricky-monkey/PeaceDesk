import AudioToolbox

/// 系统默认输出设备的薄封装，造好就开始来取声音，释放就停。
///
/// 用户换输出设备（插拔耳机）时系统自己会跟过去，设备的采样率不是 48 kHz 也由系统转换。
final class DefaultSpeaker {
    typealias Play = @Sendable (_ samples: UnsafeMutableBufferPointer<Float>) -> Void

    private final class Source {
        let play: Play
        init(play: @escaping Play) { self.play = play }
    }

    let unit: AudioUnit
    /// 声音设备那边拿着它的指针，要等设备关好才能放手。
    private let source: Unmanaged<Source>

    static func open(play: @escaping Play) throws -> DefaultSpeaker {
        let speaker = try DefaultSpeaker(kind: kAudioUnitSubType_DefaultOutput, play: play)
        try check(AudioOutputUnitStart(speaker.unit))
        return speaker
    }

    init(kind: OSType, play: @escaping Play) throws {
        var description = AudioComponentDescription(
            componentType: kAudioUnitType_Output, componentSubType: kind, componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &description) else { throw AudioStreamError.speaker(kAudioUnitErr_FailedInitialization) }
        var unit: AudioUnit?
        let status = AudioComponentInstanceNew(component, &unit)
        guard status == noErr, let unit else { throw AudioStreamError.speaker(status) }
        self.unit = unit
        source = .passRetained(Source(play: play))

        try set(kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, to: AudioStreamBasicDescription.interleavedStereo)
        // 系统省电时一次会要很多，默认的上限不够就会一直没声音。
        try set(kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, to: UInt32(4_096))
        try set(kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, to: AURenderCallbackStruct(inputProc: Self.fill, inputProcRefCon: source.toOpaque()))
        try Self.check(AudioUnitInitialize(unit))
    }

    deinit {
        AudioOutputUnitStop(unit)
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
        source.release()
    }

    private static let fill: AURenderCallback = { context, _, _, _, frames, buffers in
        guard let samples = buffers?.pointee.mBuffers.mData else { return noErr }
        Unmanaged<Source>.fromOpaque(context).takeUnretainedValue().play(
            UnsafeMutableBufferPointer(start: samples.assumingMemoryBound(to: Float.self), count: 2 * Int(frames)))
        return noErr
    }

    private func set<Value: BitwiseCopyable>(_ property: AudioUnitPropertyID, _ scope: AudioUnitScope, to value: Value) throws {
        var value = value
        try Self.check(AudioUnitSetProperty(unit, property, scope, 0, &value, UInt32(MemoryLayout<Value>.size)))
    }

    private static func check(_ status: OSStatus) throws { if status != noErr { throw AudioStreamError.speaker(status) } }
}

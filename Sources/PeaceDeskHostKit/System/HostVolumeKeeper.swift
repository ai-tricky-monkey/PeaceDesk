import AudioToolbox
import CoreAudio
import PeaceDeskLink
import Foundation
import Synchronization

/// 会话期间让被控机不出声，结束后恢复原样。
///
/// 改的是默认输出设备自己的静音或音量。另选了输出设备的应用（比如会议软件）不受它管，仍会外放。
public final class HostVolumeKeeper: Sendable {
    public enum Effect: Equatable, Sendable {
        case notRequested
        case silent(device: String)
        /// 还在外放：设备既不能静音也调不了音量，或者会话中有人按了音量键。
        case audible(device: String)
        case noOutput
    }

    struct Output: Equatable, Sendable {
        var id: String
        var name: String
    }

    struct System: Sendable {
        var defaultOutput: @Sendable () -> Output?
        var isConnected: @Sendable (_ id: String) -> Bool
        /// 设备不支持，或者这会儿读不出来，都是 nil。音量也一样。
        var isMuted: @Sendable (_ id: String) -> Bool?
        var setMuted: @Sendable (Bool, _ id: String) -> Bool
        var volume: @Sendable (_ id: String) -> Float?
        var setVolume: @Sendable (Float, _ id: String) -> Bool
        /// 返回用来停止的闭包。
        var observeDefaultOutput: @Sendable (DispatchQueue, _ onChange: @escaping @Sendable () -> Void) -> @Sendable () -> Void
    }

    /// 我们动过的那几项原来是什么样。
    private struct Original: Codable {
        var wasUnmuted = false
        var volume: Float?
    }

    private struct State {
        var isRequested = false
        var originals: [String: Original]
        var stopObserving: (@Sendable () -> Void)?
    }

    private let system: System
    private let recordURL: URL
    private let onEffectChange: @Sendable (Effect) -> Void
    /// 声音服务卡住时这些调用会一直等，不能在主线程上做。
    private let queue = DispatchQueue(label: "peacedesk.host-volume", qos: .userInitiated)
    private let state: Mutex<State>

    /// 创建时就会把上次异常退出留下的静音恢复掉，所以被控端一启动就要建，不管这次用不用。
    ///
    /// `onEffectChange` 只在会话中换了输出设备时调，不在主线程上。
    public convenience init(recordURL: URL, onEffectChange: @escaping @Sendable (Effect) -> Void = { _ in }) {
        self.init(system: .live, recordURL: recordURL, onEffectChange: onEffectChange)
    }

    init(system: System, recordURL: URL, onEffectChange: @escaping @Sendable (Effect) -> Void = { _ in }) {
        self.system = system
        self.recordURL = recordURL
        self.onEffectChange = onEffectChange
        let saved = (try? Data(contentsOf: recordURL)).flatMap { try? JSONDecoder().decode([String: Original].self, from: $0) }
        state = Mutex(State(originals: saved ?? [:]))
        queue.async { [weak self] in self?.start() }
    }

    deinit { state.withLock { $0.stopObserving?() } }

    /// 会话开始时调。中途换了输出设备，会静音新的那台、恢复原来那台。
    @discardableResult
    public func silence() async -> Effect { await request(true) }

    /// 会话结束、应用退出之前调。没来得及调就退出的，下次启动补上。
    @discardableResult
    public func restore() async -> Effect { await request(false) }

    /// 现在到底出不出声，每次都现读。界面要显示这个，不能只显示开关开着。
    public func effect() async -> Effect {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: self.state.withLock { self.effect($0) }) }
        }
    }

    private func start() {
        let stopObserving = system.observeDefaultOutput(queue) { [weak self] in self?.defaultOutputChanged() }
        state.withLock {
            $0.stopObserving = stopObserving
            reconcile(&$0)
        }
    }

    private func request(_ isRequested: Bool) async -> Effect {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: self.state.withLock {
                    $0.isRequested = isRequested
                    self.reconcile(&$0)
                    return self.effect($0)
                })
            }
        }
    }

    private func defaultOutputChanged() {
        let effect = state.withLock {
            reconcile(&$0)
            return $0.isRequested ? effect($0) : nil
        }
        if let effect { onEffectChange(effect) }
    }

    private func effect(_ state: State) -> Effect {
        guard state.isRequested else { return .notRequested }
        guard let output = system.defaultOutput() else { return .noOutput }
        return isSilent(output.id) ? .silent(device: output.name) : .audible(device: output.name)
    }

    /// 该静音的只有会话中的默认输出，其余我们动过的都恢复。没连着的先留着记录，等它回来。
    private func reconcile(_ state: inout State) {
        let current = state.isRequested ? system.defaultOutput()?.id : nil
        if let current { silence(current, &state) }
        for (id, original) in state.originals where id != current && system.isConnected(id) && undo(original, on: id) {
            state.originals[id] = nil
            try? save(state.originals)
        }
    }

    private func silence(_ id: String, _ state: inout State) {
        // 本来就没声音的不动。也可能是上次崩溃前我们静的，记着的原样不能被现在的样子盖掉。
        guard !isSilent(id) else { return }
        var original = Original()
        if system.isMuted(id) == false {
            original.wasUnmuted = true
            guard remember(original, for: id, &state) else { return }
            _ = system.setMuted(true, id)
            if isSilent(id) { return }
        }
        if let volume = system.volume(id) {
            original.volume = volume
            guard remember(original, for: id, &state) else { return }
            _ = system.setVolume(0, id)
        }
    }

    /// 只撤销还保持着我们改成的样子的，会话中你自己动过的以你的为准。读不出来或没改成就返回 false，下次再试。
    private func undo(_ original: Original, on id: String) -> Bool {
        if let volume = original.volume {
            guard let current = system.volume(id), current > 0 || system.setVolume(min(1, max(0, volume)), id) else { return false }
        }
        if original.wasUnmuted {
            guard let isMuted = system.isMuted(id), !isMuted || system.setMuted(false, id) else { return false }
        }
        return true
    }

    private func isSilent(_ id: String) -> Bool { system.isMuted(id) == true || system.volume(id) == 0 }

    /// 先落盘再动设备。存不下来就不动它：崩溃之后没人记得原来是什么样。
    private func remember(_ original: Original, for id: String, _ state: inout State) -> Bool {
        var originals = state.originals
        originals[id] = original
        guard (try? save(originals)) != nil else { return false }
        state.originals = originals
        return true
    }

    private func save(_ originals: [String: Original]) throws {
        if originals.isEmpty {
            unlink(recordURL.path)
        } else {
            try PrivateFile.write(JSONEncoder().encode(originals), to: recordURL)
        }
    }
}

extension HostVolumeKeeper.System {
    static let live = Self(
        defaultOutput: {
            guard let device: AudioDeviceID = read(kAudioHardwarePropertyDefaultOutputDevice, of: hardware, initial: 0), device != kAudioObjectUnknown,
                  let id = text(kAudioDevicePropertyDeviceUID, of: device) else { return nil }
            return .init(id: id, name: text(kAudioObjectPropertyName, of: device) ?? id)
        },
        isConnected: { device($0) != nil },
        isMuted: { id in writable(kAudioDevicePropertyMute, id).flatMap { read(kAudioDevicePropertyMute, of: $0, scope: output, initial: UInt32(0)) }.map { $0 != 0 } },
        setMuted: { muted, id in write(kAudioDevicePropertyMute, id, UInt32(muted ? 1 : 0)) },
        volume: { id in writable(mainVolume, id).flatMap { read(mainVolume, of: $0, scope: output, initial: Float32(0)) } },
        setVolume: { volume, id in write(mainVolume, id, volume) },
        observeDefaultOutput: { queue, onChange in
            var address = address(kAudioHardwarePropertyDefaultOutputDevice)
            // 系统按 block 的指针认监听者，注销时要把同一个原样交回去。注册之后没人再改它。
            nonisolated(unsafe) let listener: AudioObjectPropertyListenerBlock = { _, _ in onChange() }
            AudioObjectAddPropertyListenerBlock(hardware, &address, queue, listener)
            return { [address] in
                var address = address
                AudioObjectRemovePropertyListenerBlock(hardware, &address, queue, listener)
            }
        }
    )

    private static let hardware = AudioObjectID(kAudioObjectSystemObject)
    private static let output = kAudioDevicePropertyScopeOutput
    /// 菜单栏音量滑块用的那个：设备没有总音量、只有分声道音量时也管用。
    private static let mainVolume = kAudioHardwareServiceDeviceProperty_VirtualMainVolume

    private static func address(_ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func read<Value: BitwiseCopyable>(_ selector: AudioObjectPropertySelector, of object: AudioObjectID,
                                                     scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, initial: Value) -> Value? {
        var value = initial, address = address(selector, scope), size = UInt32(MemoryLayout<Value>.size)
        return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr ? value : nil
    }

    private static func text(_ selector: AudioObjectPropertySelector, of object: AudioObjectID) -> String? {
        var value: Unmanaged<CFString>?, address = address(selector), size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }

    /// 编号每次重新接上都会变，所以平时记的是 UID。
    private static func device(_ id: String) -> AudioDeviceID? {
        var device = AudioDeviceID(kAudioObjectUnknown), size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = address(kAudioHardwarePropertyTranslateUIDToDevice)
        let status = withUnsafePointer(to: id as CFString) {
            AudioObjectGetPropertyData(hardware, &address, UInt32(MemoryLayout<CFString>.size), $0, &size, &device)
        }
        return status == noErr && device != kAudioObjectUnknown ? device : nil
    }

    /// 设备在、有这一项、而且改得动。
    private static func writable(_ selector: AudioObjectPropertySelector, _ id: String) -> AudioDeviceID? {
        guard let device = device(id) else { return nil }
        var address = address(selector, output), isSettable = DarwinBoolean(false)
        guard AudioObjectHasProperty(device, &address), AudioObjectIsPropertySettable(device, &address, &isSettable) == noErr else { return nil }
        return isSettable.boolValue ? device : nil
    }

    private static func write<Value: BitwiseCopyable>(_ selector: AudioObjectPropertySelector, _ id: String, _ value: Value) -> Bool {
        guard let device = writable(selector, id) else { return false }
        var value = value, address = address(selector, output)
        return AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<Value>.size), &value) == noErr
    }
}

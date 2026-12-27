import Carbon
import IOKit.hidsystem

/// 本机的大写锁定和输入法。
///
/// 大写锁定键是送给被控机的，可是截获只能吞掉这个键，键盘系统在那之前就可能翻转了锁定和指示灯；
/// 没有截获时，事件一到应用，系统还会切本机的输入法。两样都只能事后改回去。
struct LocalKeyboard: Equatable {
    var isCapsLockOn: Bool
    /// 输入法的标识，读不到时是 nil。
    var inputSource: String?
}

/// 输入法接口只能在主线程上用。
@MainActor extension LocalKeyboard {
    static func current() -> LocalKeyboard {
        let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue()
        let id = source.flatMap { TISGetInputSourceProperty($0, kTISPropertyInputSourceID) }
        return LocalKeyboard(isCapsLockOn: withKeyboardSystem { connection in
            var isOn = false
            return IOHIDGetModifierLockState(connection, Int32(kIOHIDCapsLockState), &isOn) == KERN_SUCCESS && isOn
        } ?? false, inputSource: id.map { Unmanaged<CFString>.fromOpaque($0).takeUnretainedValue() as String })
    }

    func restore() {
        let now = Self.current()
        if now.isCapsLockOn != isCapsLockOn {
            _ = Self.withKeyboardSystem { IOHIDSetModifierLockState($0, Int32(kIOHIDCapsLockState), isCapsLockOn) }
        }
        if let inputSource, now.inputSource != inputSource {
            let matches = TISCreateInputSourceList([kTISPropertyInputSourceID: inputSource] as CFDictionary, false)?.takeRetainedValue() as? [TISInputSource]
            if let source = matches?.first { TISSelectInputSource(source) }
        }
    }

    private static func withKeyboardSystem<Result>(_ body: (io_connect_t) -> Result) -> Result? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching(kIOHIDSystemClass))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        var connection: io_connect_t = 0
        guard IOServiceOpen(service, mach_task_self_, UInt32(kIOHIDParamConnectType), &connection) == KERN_SUCCESS else { return nil }
        defer { IOServiceClose(connection) }
        return body(connection)
    }
}

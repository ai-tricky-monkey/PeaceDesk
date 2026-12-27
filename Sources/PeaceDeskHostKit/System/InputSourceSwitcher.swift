import AppKit
@preconcurrency import Carbon
import PeaceDeskCore
import IOKit.hidsystem
import Synchronization

/// 切换被控机的输入法，另外管大写锁定键。
///
/// 切换优先按用户自己设的系统快捷键。后台程序直接选输入法时，从英文布局切到拼音常常只换了图标，
/// 字母还按英文上屏，而系统的查询也说切成了。所以也不拿「当前输入法」判断成败。
public final class InputSourceSwitcher: Sendable {
    public enum Outcome: Equatable, Sendable {
        /// 按了系统快捷键，交给系统去切。
        case pressedShortcut
        /// 两个快捷键都被关掉了，直接选中了这一个。
        case selected(String)
        case refused
        /// 只启用了一个输入法。
        case nothingToSwitchTo
    }

    struct Source: Equatable, Sendable {
        enum Kind: Equatable, Sendable { case romanLayout, otherLayout, inputMethod }
        var id: String
        var name: String
        var kind: Kind
        var isCurrent: Bool
    }

    struct System: Sendable {
        /// com.apple.symbolichotkeys 里的 AppleSymbolicHotKeys。
        var readHotKeys: @Sendable () -> [String: Any]
        var sources: @MainActor @Sendable () -> [Source]
        var select: @MainActor @Sendable (_ id: String) -> Bool
        var bounceFocus: @MainActor @Sendable () async -> Void
        var isCapsLockSwitching: @MainActor @Sendable () -> Bool
        var toggleCapsLock: @Sendable () -> Void
        /// 返回用来停止的闭包。
        var observeChanges: @Sendable (_ onChange: @escaping @Sendable () -> Void) -> @Sendable () -> Void
    }

    private enum CapsLockRoute { case system, toggle }
    private struct CapsLock {
        var isSwitching = false
        /// 按下时走的哪条路，抬起要走同一条。
        var held: CapsLockRoute?
    }

    private let system: System
    private let press: @Sendable (InputEvent) -> Void
    private let post: @Sendable (CGEvent) -> Void
    private let capsLock = Mutex(CapsLock())

    /// - Parameters:
    ///   - press: 投递一次按键。
    ///   - post: 原样投递一个系统事件，用 `{ $0.post(tap: .cghidEventTap) }`。
    public convenience init(press: @escaping @Sendable (InputEvent) -> Void, post: @escaping @Sendable (CGEvent) -> Void) {
        self.init(system: .live, press: press, post: post)
    }

    init(system: System, press: @escaping @Sendable (InputEvent) -> Void, post: @escaping @Sendable (CGEvent) -> Void) {
        self.system = system
        self.press = press
        self.post = post
    }

    // MARK: 切换

    /// 当前输入法的名字，只供显示。
    @MainActor
    public var currentName: String? { system.sources().first(where: \.isCurrent)?.name }

    /// 先给现在的名字，之后每换一次给一次，不管是谁换的。
    public func names() -> AsyncStream<String> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let report: @Sendable () -> Void = { [self] in
                Task { @MainActor in if let currentName { continuation.yield(currentName) } }
            }
            let stopObserving = system.observeChanges(report)
            continuation.onTermination = { _ in stopObserving() }
            report()
        }
    }

    /// 调用前先抬起主控端按住的键，否则会和快捷键混在一起。返回之前先别投递别的按键：直接选中输入法时，焦点要离开前台窗口一下。
    @MainActor
    public func switchToNext() async -> Outcome {
        let sources = system.sources()
        // 只有一个输入法时系统不拦快捷键，按下去会落进前台应用。
        guard sources.count > 1 else { return .nothingToSwitchTo }
        if let shortcut = Self.shortcut(in: system.readHotKeys()) {
            shortcut.events.forEach(press)
            return .pressedShortcut
        }
        let next = sources[((sources.firstIndex(where: \.isCurrent) ?? -1) + 1) % sources.count]
        guard system.select(next.id) else { return .refused }
        if next.kind == .inputMethod { await system.bounceFocus() }
        return .selected(next.name)
    }

    /// 60 号是「选择上一个输入法」，61 号是「选择“输入法”菜单中的下一个输入法」。
    static func shortcut(in hotKeys: [String: Any]) -> SystemShortcut? {
        for (id, systemDefault) in [("60", SystemShortcut(code: 49, flags: .control)), ("61", SystemShortcut(code: 49, flags: [.control, .option]))] {
            // 没动过这项设置时，偏好里没有它，用的是系统默认。
            guard let entry = hotKeys[id] as? [String: Any] else { return systemDefault }
            guard entry["enabled"] as? Bool ?? true else { continue }
            guard let value = entry["value"] as? [String: Any] else { return systemDefault }
            // 依次是字符、键码、修饰键；键码 65535 表示没有设。
            guard let parameters = value["parameters"] as? [Int], parameters.count == 3,
                  let code = UInt16(exactly: parameters[1]), code != .max, let flags = UInt32(exactly: parameters[2]) else { continue }
            return SystemShortcut(code: code, flags: ModifierFlags(rawValue: flags))
        }
        return nil
    }

    // MARK: 大写锁定

    /// 会话开始时调一次。按键来的时候不在主线程上，那时不能再去问系统。
    @MainActor
    public func refreshCapsLockSetting() {
        let isSwitching = system.isCapsLockSwitching()
        capsLock.withLock { $0.isSwitching = isSwitching }
    }

    /// 主控端的大写锁定键按下和抬起都要按真实时刻传进来，短按切换、长按锁定由系统看间隔决定。它不进按键台账。
    ///
    /// 多余的抬起会被忽略，断线时可以放心补一次。
    public func pressCapsLock(isDown: Bool, isScreenLocked: Bool) {
        capsLock.withLock { state in
            if isDown {
                guard state.held == nil else { return }
                // 锁屏界面不认登录用户的输入法设置。
                let route: CapsLockRoute = state.isSwitching && !isScreenLocked ? .system : .toggle
                state.held = route
                switch route {
                case .system: Self.capsLockEvent(isDown: true).map(post)
                case .toggle: system.toggleCapsLock()
                }
            } else {
                if state.held == .system { Self.capsLockEvent(isDown: false).map(post) }
                state.held = nil
            }
        }
    }

    /// 键盘上大写锁定键的系统事件。合成普通按键既不切换输入法，也不改变锁定状态。
    ///
    /// CGEvent 没有公开字段写这几项，用的是私有字段号。别把它转成 NSEvent 去看，AppKit 一转换就会自己处理大写锁定。
    static func capsLockEvent(isDown: Bool) -> CGEvent? {
        guard let event = CGEvent(source: nil), let type = CGEventType(rawValue: UInt32(NX_SYSDEFINED)) else { return nil }
        let phase = Int64(isDown ? NX_KEYDOWN : NX_KEYUP) << 8
        event.type = type
        event.flags = CGEventFlags(rawValue: UInt64(phase))
        // 依次是 subtype、data1、data2。
        for (field, value) in [(83, Int64(NX_SUBTYPE_AUX_CONTROL_BUTTONS)), (149, Int64(NX_KEYTYPE_CAPS_LOCK) << 16 | phase), (150, -1)] as [(UInt32, Int64)] {
            guard let field = CGEventField(rawValue: field) else { return nil }
            event.setIntegerValueField(field, value: value)
        }
        return event
    }

    /// 系统会不会用大写锁定键切换输入法。前两项是 HIToolbox 的私有查询，找不到时是 nil。
    static func capsLockSwitchesInputSource(isAllowed: Bool?, isEnabled: Bool?, preference: Bool?, sources: [Source]) -> Bool {
        isAllowed != false && (isEnabled ?? preference ?? false) && sources.contains { $0.kind != .romanLayout }
    }
}

extension InputSourceSwitcher.System {
    static let live = Self(
        readHotKeys: {
            CFPreferencesCopyAppValue("AppleSymbolicHotKeys" as CFString, "com.apple.symbolichotkeys" as CFString) as? [String: Any] ?? [:]
        },
        sources: { keyboardSources().map(\.source) },
        select: { id in
            guard let match = keyboardSources().first(where: { $0.source.id == id }) else { return false }
            return TISSelectInputSource(match.reference) == noErr
        },
        bounceFocus: bounceFocus,
        isCapsLockSwitching: {
            InputSourceSwitcher.capsLockSwitchesInputSource(
                isAllowed: romanSwitchQuery("TISIsRomanSwitchAllowed"), isEnabled: romanSwitchQuery("TISIsRomanSwitchEnabled"),
                preference: UserDefaults.standard.object(forKey: "TISRomanSwitchState") as? Bool, sources: keyboardSources().map(\.source))
        },
        toggleCapsLock: toggleCapsLock,
        observeChanges: { ScreenLock.System.observeDistributed([Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String)], $0) }
    )

    /// 已启用、能选中的键盘布局和输入法。表情面板之类不算。
    @MainActor
    private static func keyboardSources() -> [(reference: TISInputSource, source: InputSourceSwitcher.Source)] {
        let filter = [kTISPropertyInputSourceCategory: kTISCategoryKeyboardInputSource as Any, kTISPropertyInputSourceIsSelectCapable: true] as CFDictionary
        let references = TISCreateInputSourceList(filter, false)?.takeRetainedValue() as? [TISInputSource] ?? []
        let currentID = (TISCopyCurrentKeyboardInputSource()?.takeRetainedValue()).flatMap { property($0, kTISPropertyInputSourceID) as? String }
        return references.compactMap { reference in
            guard let id = property(reference, kTISPropertyInputSourceID) as? String,
                  let name = property(reference, kTISPropertyLocalizedName) as? String else { return nil }
            let isLayout = property(reference, kTISPropertyInputSourceType) as? String == kTISTypeKeyboardLayout as String
            let isRoman = property(reference, kTISPropertyInputSourceIsASCIICapable) as? Bool ?? false
            let kind: InputSourceSwitcher.Source.Kind = !isLayout ? .inputMethod : isRoman ? .romanLayout : .otherLayout
            return (reference, InputSourceSwitcher.Source(id: id, name: name, kind: kind, isCurrent: id == currentID))
        }
    }

    @MainActor
    private static func property(_ source: TISInputSource, _ key: CFString) -> AnyObject? {
        TISGetInputSourceProperty(source, key).map { Unmanaged<AnyObject>.fromOpaque($0).takeUnretainedValue() }
    }

    @MainActor
    private static func romanSwitchQuery(_ name: String) -> Bool? {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), name) else { return nil }
        return unsafeBitCast(symbol, to: (@convention(c) () -> DarwinBoolean).self)().boolValue
    }

    private final class FocusPanel: NSPanel {
        override var canBecomeKey: Bool { true }
    }

    /// 让键盘焦点离开前台窗口再回来，系统才会真正把输入法接上。只借键盘焦点，不切换前台应用。
    @MainActor
    private static func bounceFocus() async {
        let panel = FocusPanel(contentRect: NSRect(x: 0, y: 0, width: 1, height: 1), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.alphaValue = 0
        panel.makeKeyAndOrderFront(nil)
        // macism 的说明里，150 毫秒以上才稳定。
        try? await Task.sleep(for: .milliseconds(150))
        panel.close()
    }

    /// 直接改键盘系统里的锁定状态，指示灯也跟着变。
    private static let toggleCapsLock: @Sendable () -> Void = {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching(kIOHIDSystemClass))
        guard service != 0 else { return }
        defer { IOObjectRelease(service) }
        var connection: io_connect_t = 0, isOn = false
        guard IOServiceOpen(service, mach_task_self_, UInt32(kIOHIDParamConnectType), &connection) == KERN_SUCCESS else { return }
        defer { IOServiceClose(connection) }
        guard IOHIDGetModifierLockState(connection, Int32(kIOHIDCapsLockState), &isOn) == KERN_SUCCESS else { return }
        IOHIDSetModifierLockState(connection, Int32(kIOHIDCapsLockState), !isOn)
    }
}

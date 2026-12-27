import CoreGraphics
import PeaceDeskLink
import Foundation
import Synchronization

/// 挡住这台 Mac 自己的键盘鼠标，远程的照常放行。
///
/// 和黑窗口在同一个小进程里：进程一没，系统马上撤掉拦截，键鼠就还给人了。
///
/// `@unchecked Sendable`：`tap` 和 `onTakeBack` 在 `prepare` 返回之前写好，之后不变。
final class LocalInputBlock: @unchecked Sendable {
    private struct State {
        var isOn = false
        var filter = LocalInputFilter()
    }

    private let state = Mutex(State())
    private var tap: CFMachPort?
    private var onTakeBack: @Sendable () -> Void = {}

    /// 先建好，还不挡。系统不让建就返回 false。
    /// - Parameter onTakeBack: 有人比划着要收回，在拦截用的线程上调用。
    func prepare(onTakeBack: @escaping @Sendable () -> Void) -> Bool {
        self.onTakeBack = onTakeBack
        let ready = DispatchSemaphore(value: 0)
        let thread = Thread { [self] in
            let me = Unmanaged.passUnretained(self).toOpaque()
            // 前一处更早，桌面自己的快捷键和手势也拦得住；苹果说只有 root 能建，建不成就退到后一处。
            for location in [CGEventTapLocation.cghidEventTap, .cgSessionEventTap] where tap == nil {
                tap = CGEvent.tapCreate(tap: location, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: ~0, callback: { _, type, event, me in
                    guard let me else { return Unmanaged.passUnretained(event) }
                    return Unmanaged<LocalInputBlock>.fromOpaque(me).takeUnretainedValue().passes(type, event) ? Unmanaged.passUnretained(event) : nil
                }, userInfo: me)
            }
            if let tap {
                CGEvent.tapEnable(tap: tap, enable: false)
                CFRunLoopAddSource(CFRunLoopGetCurrent(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
            }
            ready.signal()
            if tap != nil { CFRunLoopRun() }
        }
        // 每个键鼠事件都要等它答复。
        thread.qualityOfService = .userInteractive
        thread.start()
        ready.wait()
        return tap != nil
    }

    func set(_ isOn: Bool) {
        guard let tap else { return }
        state.withLock { $0 = State(isOn: isOn, filter: LocalInputFilter(held: isOn ? CGEventSource.flagsState(.hidSystemState) : [])) }
        CGEvent.tapEnable(tap: tap, enable: isOn)
    }

    /// 该挡的时候真的在挡。系统嫌答复得慢会把它停掉，停了就再开。
    var isWorking: Bool {
        guard let tap else { return false }
        if !CGEvent.tapIsEnabled(tap: tap) { CGEvent.tapEnable(tap: tap, enable: true) }
        return CGEvent.tapIsEnabled(tap: tap)
    }

    private func passes(_ type: CGEventType, _ event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            // 锁屏时是我们自己停的，不能又开起来，那样就没人输得了密码了。
            if let tap, state.withLock(\.isOn) { CGEvent.tapEnable(tap: tap, enable: true) }
            return true
        }
        // 真的键盘鼠标是 0。我们注入的带着被控端的进程号，别的软件合成的带它自己的，远程都可能用得着。
        guard event.getIntegerValueField(.eventSourceUnixProcessID) == 0 else { return true }
        let verdict = state.withLock { $0.isOn ? $0.filter.judge(LocalInputFilter.Event(type, event), at: LinkClock.now()) : .pass }
        if verdict == .takeBack { onTakeBack() }
        return verdict == .pass
    }
}

extension LocalInputFilter.Event {
    init(_ type: CGEventType, _ event: CGEvent) {
        let key = event.getIntegerValueField(.keyboardEventKeycode), button = event.getIntegerValueField(.mouseEventButtonNumber)
        self = switch type {
        case .keyDown: .keyDown(key, isRepeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0)
        case .keyUp: .keyUp(key)
        case .leftMouseDown, .rightMouseDown, .otherMouseDown: .buttonDown(button)
        case .leftMouseUp, .rightMouseUp, .otherMouseUp: .buttonUp(button)
        case .flagsChanged: .modifiers(event.flags)
        default: .other
        }
    }
}

import CoreGraphics
import PeaceDeskCore
import Foundation
import IOKit.hidsystem
import Synchronization

/// ⌘Tab 这类系统快捷键在送到应用之前就被系统用掉了，只能在更早的地方截下来。
/// 控制期间所有按键都从这里走：交给主线程送往被控机，本机不再收到。
///
/// 原子量两边都用；`port`、`reenable`、`now` 在线程开始之前设好，之后不变；`taken` 只在截获线程上读写。
final class KeyboardCapture: @unchecked Sendable {
    /// 主线程多久没来取按键就算卡死。
    private static let patience: UInt64 = 1_500_000_000

    private let receive: @MainActor (KeySignal) -> Void
    private let isStopped = Atomic(false)
    /// 没调 `stop` 自己就断了，要重新建一个。
    let hasFailed = Atomic(false)
    /// 主线程还没取走的按键里，最早的那个是什么时候放进去的。0 表示都取走了。
    private let waitingSince = Atomic<UInt64>(0)
    /// 已经截下、还没抬起的键。
    private var taken: Set<UInt16> = []
    private var port: CFMachPort?
    var reenable: () -> Void = {}
    var now: () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }

    init(receive: @escaping @MainActor (KeySignal) -> Void) { self.receive = receive }

    /// 不再截新按下的键。已经截下的，它们的重复和抬起仍然不交给本机。
    func stop() { isStopped.store(true, ordering: .relaxed) }

    /// 返回 true 就吞掉这个事件。整台机器的键盘都在等这里返回，所以只读字段和入队。
    func takes(_ event: CGEvent, type: CGEventType) -> Bool {
        // 回调慢了系统就会停用截获，不重新打开就再也收不到。
        guard type != .tapDisabledByTimeout, type != .tapDisabledByUserInput else {
            reenable()
            return false
        }
        guard let signal = KeySignal(event) else { return false }
        let wasTaken = taken.contains(signal.code), isDown: Bool, isNew: Bool
        switch signal.kind {
        case .press(let isRepeat): (isDown, isNew) = (true, !isRepeat)
        case .release: (isDown, isNew) = (false, false)
        case .modifier:
            guard let key = ModifierKey.named(signal.code) else { return false }
            isDown = key.isDown(in: signal.flags) ?? !wasTaken
            isNew = isDown
        case .capsLock(let isKeyDown): (isDown, isNew) = (isKeyDown, isKeyDown)
        case .capsLockFlip: (isDown, isNew) = (wasTaken, !wasTaken)
        }
        // 从按下到抬起归同一方：新按下的看现在截不截，重复和抬起看当初截没截。
        // 主线程卡死时都还给本机，否则整台机器打不了字，连强制退出都按不出来。
        let now = now(), since = waitingSince.load(ordering: .relaxed), isMainThreadStuck = since != 0 && now > since && now - since > Self.patience
        let takes = (isNew ? !isStopped.load(ordering: .relaxed) : wasTaken) && !isMainThreadStuck
        if takes, isDown { taken.insert(signal.code) } else { taken.remove(signal.code) }
        guard takes else { return false }
        _ = waitingSince.compareExchange(expected: 0, desired: now, ordering: .relaxed)
        DispatchQueue.main.async { [self] in
            waitingSince.store(0, ordering: .relaxed)
            receive(signal)
        }
        return true
    }
}

// MARK: 系统调用

extension KeyboardCapture {
    /// 开始截获。没有授权时返回 false；调用前先确认有授权，否则系统可能弹提示。
    func start() -> Bool {
        let mask = [CGEventType.keyDown, .keyUp, .flagsChanged].reduce(CGEventMask(1) << NX_SYSDEFINED) { $0 | 1 << $1.rawValue }
        port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask, callback: { _, type, event, info in
            guard let info else { return Unmanaged.passUnretained(event) }
            return Unmanaged<KeyboardCapture>.fromOpaque(info).takeUnretainedValue().takes(event, type: type) ? nil : Unmanaged.passUnretained(event)
        }, userInfo: Unmanaged.passUnretained(self).toOpaque())
        guard let port else { return false }
        reenable = { CGEvent.tapEnable(tap: port, enable: true) }
        // 线程一直拿着 self，直到不会再有回调。
        let thread = Thread { [self] in run() }
        thread.name = "peacedesk.input.capture"
        thread.qualityOfService = .userInteractive
        thread.start()
        return true
    }

    private func run() {
        guard let port else { return }
        CFRunLoopAddSource(CFRunLoopGetCurrent(), CFMachPortCreateRunLoopSource(nil, port, 0), .defaultMode)
        // 停止之后，还有截下的键没抬起就再等几秒。
        var secondsLeft = 3
        while secondsLeft > 0 {
            // 端口自己失效了，例如授权被收回。
            guard CFRunLoopRunInMode(.defaultMode, 1, false) != .finished else { break }
            if isStopped.load(ordering: .relaxed) {
                secondsLeft = taken.isEmpty ? 0 : secondsLeft - 1
            } else if !CGEvent.tapIsEnabled(tap: port) {
                // 停用的通知也可能收不到。
                reenable()
                guard CGEvent.tapIsEnabled(tap: port) else { break }
            }
        }
        CFMachPortInvalidate(port)
        hasFailed.store(!isStopped.load(ordering: .relaxed), ordering: .relaxed)
    }
}

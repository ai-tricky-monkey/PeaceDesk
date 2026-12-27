import Foundation

/// 到点叫一次，只在自己的队列上用。
///
/// 每来一帧，该醒的时刻都会往后挪。这里只认更早的，早醒了看一眼再定下一次，比每帧重设定时器省。
///
/// `@unchecked Sendable`：`at` 只在那个队列上读写。
final class CaptureAlarm: @unchecked Sendable {
    private let timer: any DispatchSourceTimer
    private let onFire: @Sendable () -> Void
    private(set) var at: UInt64?

    init(queue: DispatchQueue, onFire: @escaping @Sendable () -> Void) {
        timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        self.onFire = onFire
        timer.setEventHandler { [weak self] in self?.fire() }
        timer.activate()
    }

    deinit { timer.cancel() }

    func fire() {
        at = nil
        onFire()
    }

    /// - Parameters:
    ///   - time: `LinkClock` 的时刻，nil 表示没有事要等。
    func set(_ time: UInt64?, now: UInt64) {
        guard let time, time < at ?? .max else { return }
        at = time
        timer.schedule(deadline: .now() + .microseconds(Int(time > now ? time - now : 0)), leeway: .milliseconds(5))
    }
}

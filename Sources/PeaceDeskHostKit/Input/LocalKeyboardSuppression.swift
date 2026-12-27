@preconcurrency import CoreGraphics
import Foundation

/// 压住这台 Mac 自己的键盘，在一个事件源上做。它在的时候压着，没了就放开。
///
/// 有应用打开了安全输入时，拦截用的事件截获收不到键盘，本地敲的字会打进远程正在用的密码框。
/// 系统给了一条路：从这个源每投递一个事件，接下来一小段时间里就丢掉本地键盘的事件。到点它自己恢复，所以我们崩了也不会把键盘锁死。
///
/// 建好、用、放掉都在 `queue` 上。
final class LocalKeyboardSuppression {
    private let source: CGEventSource
    private let post: @Sendable (CGEvent) -> Void
    private let originalFilter: CGEventFilterMask
    private let renewal: any DispatchSourceTimer

    init(on source: CGEventSource, queue: DispatchQueue, post: @escaping @Sendable (CGEvent) -> Void) {
        self.source = source
        self.post = post
        originalFilter = source.getLocalEventsFilterDuringSuppressionState(.eventSuppressionStateSuppressionInterval)
        // 鼠标归事件截获挡，它不受安全输入影响，而且还要数那三下点击。
        source.setLocalEventsFilterDuringSuppressionState([.permitLocalMouseEvents, .permitSystemDefinedEvents], state: .eventSuppressionStateSuppressionInterval)
        source.localEventsSuppressionInterval = 2
        // 远程没有动作的时候也要续上。没人用这台 Mac 时普通的定时器会被拉长好几倍，这里不行。
        renewal = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        renewal.setEventHandler { CGEvent(source: source).map(post) }
        renewal.schedule(deadline: .now(), repeating: 1, leeway: .milliseconds(50))
        renewal.activate()
    }

    deinit {
        renewal.cancel()
        source.setLocalEventsFilterDuringSuppressionState(originalFilter, state: .eventSuppressionStateSuppressionInterval)
        source.localEventsSuppressionInterval = 0
        // 间隔是 0 的事件一投递，还没到点的也马上放开。
        CGEvent(source: source).map(post)
    }
}

import CoreGraphics
import Dispatch
import ScreenCaptureKit
import Synchronization

/// 画面里不要出现的窗口：遮住这台 Mac 的屏幕时，盖在最上面的那几块黑的。
///
/// 整个被控端共用一份，每条画面流开的时候都照它来，后开的、断了重开的都不会漏。
public final class CaptureExclusion: Sendable {
    private struct Weak { weak var capture: ScreenCapture? }

    private struct State {
        var windows: Set<CGWindowID> = []
        var captures: [Weak] = []
        var onLost: @Sendable () -> Void = {}
    }

    private let state = Mutex(State())

    public init() {}

    /// 重开一条流时找不到这些窗口，去不掉，调一次。
    func onLost(_ onLost: @escaping @Sendable () -> Void) { state.withLock { $0.onLost = onLost } }

    var windows: Set<CGWindowID> { state.withLock(\.windows) }

    func join(_ capture: ScreenCapture) {
        state.withLock {
            $0.captures.removeAll { $0.capture == nil }
            $0.captures.append(Weak(capture: capture))
        }
    }

    func lost() { state.withLock(\.onLost)() }

    /// 正在采的几条都换好了才算成。没有在采的不用管，开的时候会照着来。
    func exclude(_ windows: Set<CGWindowID>, _ completion: @escaping @Sendable (_ isDone: Bool) -> Void) {
        let captures = state.withLock {
            $0.windows = windows
            return $0.captures.compactMap(\.capture)
        }
        let group = DispatchGroup(), hasFailed = Mutex(false)
        for capture in captures {
            group.enter()
            capture.applyExclusion { isDone in
                if !isDone { hasFailed.withLock { $0 = true } }
                group.leave()
            }
        }
        group.notify(queue: .global(qos: .userInitiated)) { completion(!hasFailed.withLock(\.self)) }
    }
}

extension SCContentFilter {
    /// 不要的窗口一个都不能少找到：漏掉一块黑的，远程看到的就是一片黑。
    ///
    /// 锁着屏的时候例外：那时名单里可能没有它们，而它们在锁屏界面底下，本来也看不到。一解锁，采集会重新开始。
    convenience init?(_ display: SCDisplay, of content: SCShareableContent, without windows: Set<CGWindowID>) {
        let found = content.windows.filter { windows.contains($0.windowID) }
        guard found.count == windows.count || ScreenLock.System.live.readConsole().isLocked == true else { return nil }
        self.init(display: display, excludingWindows: found)
    }
}

import Foundation

/// 主线程上的任务不能重入：在任务里直接弹模态框或退出应用，别的任务（包括收尾的那些）就一直轮不到。
/// 这类事一律排到事件循环里做。
public enum MainRunLoop {
    public static func perform(_ work: @escaping @MainActor () -> Void) {
        RunLoop.main.perform(inModes: [.common]) { MainActor.assumeIsolated(work) }
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }
}

import AppKit

extension NSPasteboard {
    /// 系统可能在里面回头来叫占位的一方，所以同一个线程要能重入。
    private static let lock = NSRecursiveLock()

    /// 本应用用到 NSPasteboard 的地方都经过这里，一次只有一个线程在用。
    ///
    /// 同名的它在进程里是同一个实例，看一眼变化计数也会动到里面记着的占位：主线程放占位的时候，别的线程正好在看，几百次里会崩溃一次
    /// （2026-12-27 实测，排上队以后四十秒一千四百次没有再崩）。每次只占一瞬间，写 20 MB 的图片也只有几十毫秒，主线程等得起。
    static func withExclusiveUse<Value>(of name: Name, _ body: (NSPasteboard) throws -> Value) rethrows -> Value {
        try lock.withLock { try body(NSPasteboard(name: name)) }
    }

    /// 任何线程都可以看。
    public static func changeCount(of name: Name) -> Int { withExclusiveUse(of: name) { $0.changeCount } }
}

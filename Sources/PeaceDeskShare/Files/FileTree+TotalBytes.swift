import Foundation
import Synchronization

extension FileTree {
    /// 这几项一共多大。
    ///
    /// 文件夹要打开来数。里面太多、盘太慢，或者系统正弹着窗问能不能看，都不等下去，返回 nil。单个文件只看属性，不会弹窗。
    /// - Parameter opensFolders: 不让打开的话，有文件夹就返回 nil。
    static func totalBytes(of items: [URL], opensFolders: Bool = true, within patience: DispatchTimeInterval = .milliseconds(500)) -> Int64? {
        // 整个启动盘不会真的去传。
        guard !items.contains(where: { $0.path == "/" }) else { return nil }
        let total = Mutex<Int64?>(nil), isDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            let sum = try? items.reduce(into: Int64(0)) { sum, item in
                var status = stat()
                // 没有的、看不了的不算，取的时候自然会说。
                guard lstat(item.path, &status) == 0 else { return }
                guard status.isFolder else { return sum = sum.addingClamped(max(0, status.st_size)) }
                guard opensFolders else { throw FileProblem(.unsupported) }
                for inner in try survey(OpenedFile(sending: item.path), limit: 20_000) { sum = sum.addingClamped(inner.version?.size ?? 0) }
            }
            total.withLock { $0 = sum }
            isDone.signal()
        }
        guard isDone.wait(timeout: .now() + patience) == .success else { return nil }
        return total.withLock { $0 }
    }
}

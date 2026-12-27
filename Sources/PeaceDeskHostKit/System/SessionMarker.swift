import PeaceDeskLink
import Foundation

/// 远程会话进行中的标记。被控端崩溃或断电时它会留在盘上，下次启动据此补锁。
///
/// 断线后等主控端回来的 30 秒里会话还没结束，等锁上了再报结束；启动时补锁也一样，锁上了才删。
public struct SessionMarker: Sendable {
    private let url: URL

    public init(url: URL) { self.url = url }

    public var hasUnfinishedSession: Bool { access(url.path, F_OK) == 0 }

    public func sessionStarted() throws { try PrivateFile.write(Data(), to: url) }

    /// 删不掉也不报错：代价只是下次启动多锁一次。
    public func sessionEnded() { unlink(url.path) }
}

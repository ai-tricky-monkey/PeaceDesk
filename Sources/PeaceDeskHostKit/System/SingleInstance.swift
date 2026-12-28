import PeaceDeskCore
import PeaceDeskLink
import Foundation
import Synchronization

/// 保证只有一份被控端在跑，否则两份都会去监听端口、采集屏幕。
///
/// 用文件锁而不是记进程号：进程崩溃或被杀时系统自己放锁，没有残留。
public final class SingleInstance: Sendable {
    private let descriptor: Mutex<Int32?>

    private init(descriptor: Int32) { self.descriptor = Mutex(descriptor) }

    deinit { release() }

    /// 返回 nil 表示已经有一份在跑。拿到的对象要一直留着，它消失就等于放锁。
    public static func acquire(at url: URL) throws -> SingleInstance? {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // 不让子进程继承：远程终端的 shell 可能活得比被控端久，锁会跟着它留下来。
        let descriptor = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw LinkError.socket(String(localized: "打开 \(url.lastPathComponent)"), errno) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            close(descriptor)
            guard code == EWOULDBLOCK else { throw LinkError.socket(String(localized: "锁定 \(url.lastPathComponent)"), code) }
            return nil
        }
        return SingleInstance(descriptor: descriptor)
    }

    /// launchd 拉起的那一份用这个：手动打开的那份可能还没退出，马上放弃的话就一份都不剩了。
    public static func acquire(at url: URL, waitingUpTo patience: Duration) async throws -> SingleInstance? {
        let deadline = ContinuousClock.now + patience
        while true {
            if let instance = try acquire(at: url) { return instance }
            guard ContinuousClock.now < deadline else { return nil }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    /// 不删锁文件：删了的话，有人还锁着没有名字的旧文件，有人锁住新文件，又变成两份。
    public func release() {
        descriptor.withLock {
            if let held = $0 { close(held) }
            $0 = nil
        }
    }
}

import PeaceDeskCore
import PeaceDeskLink
import Foundation
import Synchronization

/// 只有一把钥匙的 SSH 代理，只应答自己启动的 ssh。
///
/// 只会「列出身份」和「签名」，其他请求一律回失败。用系统的 ssh-agent 或公开的套接字，等于把钥匙借给同一账号下的所有程序。
public final class SSHAgent: Sendable {
    /// 只有本用户能进。套接字之外，主机指纹和日志这些只给 ssh 看的文件也放这里。
    let folder: URL
    let socketPath: String
    /// 只有公钥。ssh 开着 `IdentitiesOnly` 时，要先在 `IdentityFile` 里看到公钥，才肯用代理里的那一把。
    let publicKeyPath: String

    private struct State {
        var clients: Set<pid_t> = []
        /// 正在等应答的，几乎总是在等用户按指纹。
        var waiting: Set<pid_t> = []
        var connections: Set<Int32> = []
        var isStopped = false
    }

    private let key: TerminalKey
    private let listener: Int32
    private let source: DispatchSourceRead
    private let state = Mutex(State())
    private let queue = DispatchQueue(label: "peacedesk.ssh-agent", attributes: .concurrent)

    /// - Parameter parent: 放在应用自己的数据目录里，例如 `~/Library/Application Support/PeaceDesk/ssh`。
    ///   不要用临时目录：系统每天清掉 3 天没动过的普通文件，应用一直开着的话，公钥文件会凭空消失，之后就登录不上了。
    public init(key: TerminalKey, in parent: URL) throws {
        Self.removeLeftovers(in: parent)
        let folder = parent.appendingPathComponent("\(getpid())-\(UUID().uuidString.prefix(8))"), socketPath = folder.appendingPathComponent("agent").path
        self.key = key
        self.folder = folder
        self.socketPath = socketPath
        publicKeyPath = folder.appendingPathComponent("key.pub").path
        do {
            try PrivateFile.write(Data("\(key.publicKeyLine) PeaceDesk\n".utf8), to: URL(fileURLWithPath: publicKeyPath))
            listener = try Self.listen(at: socketPath)
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        source = DispatchSource.makeReadSource(fileDescriptor: listener, queue: queue)
        let listener = listener
        source.setCancelHandler { close(listener) }
        source.setEventHandler { [weak self] in self?.acceptClient() }
        source.resume()
    }

    deinit { stop() }

    /// 退出应用前调用；忘了调用的话，下次启动会清理。
    public func stop() {
        let wasStopped = state.withLock { state in
            for connection in state.connections { shutdown(connection, SHUT_RDWR) }
            defer { state.isStopped = true }
            return state.isStopped
        }
        guard !wasStopped else { return }
        source.cancel()
        try? FileManager.default.removeItem(at: folder)
    }

    /// 启动一个 ssh 并登记它的进程号。启动期间一直持锁：它可能在登记之前就连进来。
    /// - Parameter start: 不能回头调用这个类的方法，否则会死锁。
    @discardableResult
    func startClient(_ start: () throws -> pid_t) rethrows -> pid_t {
        try state.withLock { state in
            let pid = try start()
            if pid > 0 { state.clients.insert(pid) }
            return pid
        }
    }

    /// 除名。返回它是不是没等到应答就结束了。
    @discardableResult
    func endClient(_ pid: pid_t) -> Bool {
        state.withLock { state in
            state.clients.remove(pid)
            return state.waiting.contains(pid)
        }
    }

    // MARK: 应答

    /// 消息编号见 SSH 代理协议（draft-ietf-sshm-ssh-agent §3）：11 问 12 答是列身份，13 问 14 答是签名，5 是失败。
    func reply(to request: Data) -> Data {
        let failure = Data([5])
        var reader = SSHReader(request), writer = SSHWriter()
        switch try? reader.byte() {
        case 11 where reader.isAtEnd:
            writer.byte(12)
            writer.number(1)
            writer.string(key.publicKeyBlob)
            writer.string(Data("PeaceDesk".utf8))
        case 13:
            guard let blob = try? reader.string(), let data = try? reader.string(), (try? reader.number()) != nil, reader.isAtEnd,
                  blob == key.publicKeyBlob, let signature = try? key.sign(data) else { return failure }
            writer.byte(14)
            writer.string(signature)
        default:
            return failure
        }
        return writer.data
    }

    // MARK: 连接

    /// 一次事件接一个连接，还有没接的系统会再通知。
    private func acceptClient() {
        let admitted: (connection: Int32, pid: pid_t)? = state.withLock { state in
            let connection = accept(listener, nil, nil)
            guard connection >= 0 else { return nil }
            var on: Int32 = 1
            // 不能漏给之后启动的 ssh；对方先走时要得到错误，而不是让 SIGPIPE 杀掉整个应用；非阻塞是从监听套接字继承来的。
            guard !state.isStopped, let pid = Self.peerProcess(of: connection), state.clients.contains(pid), Self.isOurChild(pid),
                  fcntl(connection, F_SETFD, FD_CLOEXEC) == 0, fcntl(connection, F_SETFL, 0) == 0,
                  setsockopt(connection, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
                close(connection)
                return nil
            }
            state.connections.insert(connection)
            return (connection, pid)
        }
        // 每个连接单独一条线程：等用户按指纹时会停在签名那里，不能拖住别的标签页。
        if let admitted { queue.async { [self] in serve(admitted.connection, of: admitted.pid) } }
    }

    private func serve(_ connection: Int32, of pid: pid_t) {
        let largestRequest: UInt32 = 65_536
        while let header = Self.receive(4, from: connection) {
            var reader = SSHReader(header)
            guard let size = try? reader.number(), (1...largestRequest).contains(size), let request = Self.receive(Int(size), from: connection) else { break }
            state.withLock { _ = $0.waiting.insert(pid) }
            var frame = SSHWriter()
            frame.string(reply(to: request))
            state.withLock { _ = $0.waiting.remove(pid) }
            guard Self.send(frame.data, to: connection) else { break }
        }
        // 关闭要持锁，否则 `stop` 可能对着已经换了主人的描述符下手。
        state.withLock { state in
            state.connections.remove(connection)
            close(connection)
        }
    }

    private static func receive(_ count: Int, from connection: Int32) -> Data? {
        var data = Data(count: count), filled = 0
        while filled < count {
            let result = data.withUnsafeMutableBytes { read(connection, $0.baseAddress! + filled, count - filled) }
            if result < 0, errno == EINTR { continue }
            guard result > 0 else { return nil }
            filled += result
        }
        return data
    }

    private static func send(_ data: Data, to connection: Int32) -> Bool {
        var sent = 0
        while sent < data.count {
            let result = data.withUnsafeBytes { write(connection, $0.baseAddress! + sent, data.count - sent) }
            if result < 0, errno == EINTR { continue }
            guard result > 0 else { return false }
            sent += result
        }
        return true
    }

    // MARK: 系统调用

    private static func peerProcess(of connection: Int32) -> pid_t? {
        var pid: pid_t = 0, size = socklen_t(MemoryLayout<pid_t>.size)
        return getsockopt(connection, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0 ? pid : nil
    }

    /// 进程号会重复使用。除名之前号码已经换了主人的话，父进程不会是我们。
    private static func isOurChild(_ pid: pid_t) -> Bool {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size && info.pbi_ppid == UInt32(getpid())
    }

    private static func listen(at path: String) throws -> Int32 {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        // 路径放不下时要报错。截断的话会绑到另一个文件名上，ssh 找不到。
        let fits = withUnsafeMutableBytes(of: &address.sun_path) { target in
            guard path.utf8.count < target.count else { return false }
            target.copyBytes(from: path.utf8)
            return true
        }
        guard fits else { throw LinkError.socket(String(localized: "创建终端代理 \(path)"), ENAMETOOLONG) }
        // 路径要写进 ssh 的选项。这些字符在那里会展开成别的内容，或者截断引号。
        guard path.rangeOfCharacter(from: CharacterSet(charactersIn: "%$\"\\").union(.controlCharacters)) == nil else {
            throw LinkError.socket(String(localized: "创建终端代理 \(path)"), EINVAL)
        }
        let listener = socket(AF_UNIX, SOCK_STREAM, 0)
        guard listener >= 0 else { throw LinkError.socket(String(localized: "创建终端代理"), errno) }
        let bound = withUnsafePointer(to: address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, chmod(path, 0o600) == 0, fcntl(listener, F_SETFD, FD_CLOEXEC) == 0, fcntl(listener, F_SETFL, O_NONBLOCK) == 0,
              Darwin.listen(listener, 16) == 0 else {
            let code = errno
            close(listener)
            throw LinkError.socket(String(localized: "创建终端代理"), code)
        }
        return listener
    }

    /// 上次崩溃或被强制退出时留下的目录，名字以当时的进程号开头。
    private static func removeLeftovers(in parent: URL) {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: parent.path)) ?? [] {
            guard let pid = name.split(separator: "-").first.flatMap({ pid_t($0) }), pid > 0, kill(pid, 0) != 0, errno == ESRCH else { continue }
            try? FileManager.default.removeItem(at: parent.appendingPathComponent(name))
        }
    }
}

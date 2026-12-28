import PeaceDeskCore
import Foundation

/// 打开着的文件或文件夹。没人引用时自动关闭，锁也随之放开。
final class OpenedFile: Sendable {
    let descriptor: Int32

    init(_ action: String, _ open: () -> Int32) throws { descriptor = try Self.check(action, open) }

    deinit { close(descriptor) }

    /// 系统调用返回负数就报错，被信号打断时重来。
    @discardableResult
    static func check<Result: SignedInteger>(_ action: String, _ call: () -> Result) throws -> Result {
        while true {
            let result = call()
            guard result < 0 else { return result }
            let code = errno
            guard code == EINTR else { throw FileProblem(code: code, action) }
        }
    }

    var status: stat {
        get throws {
            var status = stat()
            try Self.check(String(localized: "查看文件")) { fstat(descriptor, &status) }
            return status
        }
    }

    /// 里面某一项的情况，符号链接按链接本身算。不存在时返回 nil。
    func status(of name: String) throws -> stat? {
        var status = stat()
        guard fstatat(descriptor, name, &status, AT_SYMLINK_NOFOLLOW) != 0 else { return status }
        let code = errno
        guard code == ENOENT else { throw FileProblem(code: code, String(localized: "查看文件")) }
        return nil
    }

    /// 现在的完整路径，不含符号链接。
    var path: String {
        get throws {
            try withUnsafeTemporaryAllocation(of: CChar.self, capacity: Int(MAXPATHLEN)) { buffer in
                try Self.check(String(localized: "查看路径")) { fcntl(descriptor, F_GETPATH, buffer.baseAddress!) }
                return String(cString: buffer.baseAddress!)
            }
        }
    }

    /// 文件夹里的名字，不含「.」和「..」。
    func names() throws -> [String] {
        // fdopendir 会接管描述符，所以另开一个；用 dup 的话两者共享读取位置，读第二遍是空的。
        let copy = try Self.check(String(localized: "打开文件夹")) { openat(descriptor, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC) }
        guard let stream = fdopendir(copy) else {
            let code = errno
            close(copy)
            throw FileProblem(code: code, String(localized: "打开文件夹"))
        }
        defer { closedir(stream) }
        var names: [String] = []
        let nameOffset = MemoryLayout<dirent>.offset(of: \.d_name)!
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                let code = errno
                guard code == 0 else { throw FileProblem(code: code, String(localized: "读取文件夹")) }
                return names
            }
            // 每条记录只有实际用到的长度，按整个结构复制会读过界。
            let name = String(cString: (UnsafeRawPointer(entry) + nameOffset).assumingMemoryBound(to: CChar.self))
            if name != ".", name != ".." { names.append(name) }
        }
    }

    /// 删掉里面的一个文件。
    func remove(_ name: String) { unlinkat(descriptor, name, 0) }

    /// 独占，直到关闭。已被占用时最多等到 `deadline`，任务取消就不等了。
    func lock(until deadline: ContinuousClock.Instant) -> Bool {
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            // 网络盘可能不支持加锁，那就不加。
            guard errno == EWOULDBLOCK || errno == EINTR else { return true }
            guard ContinuousClock.now < deadline, !Task.isCancelled else { return false }
            usleep(10_000)
        }
        return true
    }

    // MARK: 附加属性

    func attribute(_ name: String) -> Data? {
        var value = Data(count: 1_024)
        let count = value.withUnsafeMutableBytes { fgetxattr(descriptor, name, $0.baseAddress, $0.count, 0, 0) }
        return count >= 0 ? value.prefix(count) : nil
    }

    func setAttribute(_ name: String, _ value: Data) throws {
        try Self.check(String(localized: "写附加属性")) { value.withUnsafeBytes { fsetxattr(descriptor, name, $0.baseAddress, $0.count, 0, 0) } }
    }

    func removeAttribute(_ name: String) { fremovexattr(descriptor, name, 0) }
}

extension stat {
    var isFolder: Bool { st_mode & S_IFMT == S_IFDIR }
    var isRegularFile: Bool { st_mode & S_IFMT == S_IFREG }
    var isSymbolicLink: Bool { st_mode & S_IFMT == S_IFLNK }
    /// 除去文件类型和 setuid、setgid、粘滞位，只剩读写和执行。
    var permissions: UInt16 { st_mode & 0o777 }
    /// 最后一次有任何改动的时间。和修改时间不同，程序不能随意设它。
    var changed: Date { Date(timeIntervalSince1970: Double(st_ctimespec.tv_sec) + Double(st_ctimespec.tv_nsec) / 1e9) }
}

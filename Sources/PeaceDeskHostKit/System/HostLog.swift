import PeaceDeskCore
import Foundation
import Synchronization

/// 被控端的本地日志：时间、动作、设备名、来源地址，别的都记不进来。
///
/// 动作只收写死在代码里的文字，按键、剪贴板和文件内容没有入口。
public final class HostLog: Sendable {
    public let url: URL
    private let maxBytes: Int
    private let refusalWindow: Duration
    private let queue = DispatchQueue(label: "peacedesk.host-log", qos: .utility)
    /// 这一分钟里每个来源失败了几次。
    private let refusals = Mutex<[String: Int]>([:])
    private let isFinished = Mutex(false)

    /// 换个来源地址不费事。单写的多了，日志很快就满，真正连过的跟着旧的那一份丢掉。
    private static let maxSources = 10
    static let otherSources = "其他来源"

    /// 满了就改名成 `.1` 保留一份，再旧的丢掉。
    public convenience init(url: URL, maxBytes: Int = 20 << 20) { self.init(url: url, maxBytes: maxBytes, refusalWindow: .seconds(60)) }

    init(url: URL, maxBytes: Int = 20 << 20, refusalWindow: Duration) {
        self.url = url
        self.maxBytes = maxBytes
        self.refusalWindow = refusalWindow
    }

    /// 立即返回，不等写盘。`code` 是系统错误码。补写先前的事时才给 `time`。
    public func record(_ action: StaticString, device: String? = nil, address: String? = nil, code: Int? = nil, at time: Date = .now) {
        write(action.description, device: device, address: address, detail: code.map { " 代码 \($0)" }, at: time)
    }

    /// 没通过认证的连接。每个来源一分钟只留一条汇总，免得有人靠反复连接把日志刷掉。
    public func recordRefusedConnection(from address: String?) {
        let source = address.map(Self.printable) ?? "未知"
        let isFirst = refusals.withLock {
            let isFirst = $0.isEmpty
            $0[$0[source] == nil && $0.count >= Self.maxSources ? Self.otherSources : source, default: 0] += 1
            return isFirst
        }
        if isFirst { queue.asyncAfter(deadline: .now() + refusalWindow / .seconds(1)) { self.writeRefusals() } }
    }

    /// 写完再返回，没到时间的汇总也一起写掉。退出前调。
    public func flush() {
        writeRefusals()
        queue.sync {}
    }

    /// 写完已经记下的，从此不再写。卸载时先停笔再删：之后随便谁记一行，文件夹就又回来了。
    func finish() { queue.sync { isFinished.withLock { $0 = true } } }

    /// 没到时间的汇总先写掉，不然刚来过的看不到。
    func connectionHistory() async -> ConnectionHistory {
        writeRefusals()
        let lines = await withCheckedContinuation { done in queue.async { done.resume(returning: self.linesAboutConnections()) } }
        return ConnectionHistory(lines)
    }

    /// 正在控制的那一次，上面可能压着几十万行敲门的，所以两份都从头读起，它们自己有上限。敲门的只留最近的，够记满一天，不然一行行认要好几秒。
    private func linesAboutConnections() -> [String] {
        let lines = LogTail.lines(of: url, maxBytes: 2 * maxBytes), recent = lines.suffix(20_000)
        return lines.dropLast(recent.count).filter { !$0.contains("未通过认证的连接 来源「") } + recent
    }

    /// 连改了名的那一份一起删掉，从头记起。
    func clear() async throws {
        writeRefusals()
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in
            queue.async {
                done.resume(with: Result {
                    for file in [self.url.appendingPathExtension("1"), self.url] where FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
                    self.append(Self.line("清空记录"))
                })
            }
        }
    }

    private func writeRefusals() {
        let counts = refusals.withLock {
            let counts = $0
            $0 = [:]
            return counts
        }
        for (source, count) in counts.sorted(by: { $0.key < $1.key }) { write("未通过认证的连接", device: nil, address: source, detail: " 次数 \(count)") }
    }

    private func write(_ action: String, device: String?, address: String?, detail: String?, at time: Date = .now) {
        let line = Self.line(action, device: device, address: address, detail: detail, at: time)
        queue.async { self.append(line) }
    }

    private static func line(_ action: String, device: String? = nil, address: String? = nil, detail: String? = nil, at time: Date = .now) -> [UInt8] {
        let time = time.formatted(Date.ISO8601FormatStyle(timeZone: .current))
        return Array(("\(time) \(action)" + (device.map { " 设备「\(printable($0))」" } ?? "") + (address.map { " 来源「\(printable($0))」" } ?? "") + (detail ?? "") + "\n").utf8)
    }

    /// 设备名和地址来自对方：不能换行伪造出另一条，也不能无限长。
    private static func printable(_ text: String) -> String {
        let kept = text.unicodeScalars.lazy.filter { scalar in
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .privateUse, .unassigned: false
            default: scalar != "「" && scalar != "」"
            }
        }
        return String(String.UnicodeScalarView(kept.prefix(64)))
    }

    /// 每行打开一次文件：量很小，而且文件被人挪走或删掉也不影响。
    private func append(_ line: [UInt8]) {
        guard !isFinished.withLock({ $0 }) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var descriptor = open(url.path, O_RDWR | O_APPEND | O_CREAT | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return }
        defer { close(descriptor) }
        let size = lseek(descriptor, 0, SEEK_END)
        // 上一行只写进去一半（磁盘满了、断了电）的，先换行。接在它后面的话，这一行也认不出来了。
        var line = line, last = UInt8(ascii: "\n")
        if size > 0, pread(descriptor, &last, 1, size - 1) == 1, last != UInt8(ascii: "\n") { line.insert(UInt8(ascii: "\n"), at: 0) }
        if size > 0, Int(size) + line.count > maxBytes {
            fchmod(descriptor, 0o600)
            if rename(url.path, url.appendingPathExtension("1").path) == 0 {
                let fresh = open(url.path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o600)
                guard fresh >= 0 else { return }
                close(descriptor)
                descriptor = fresh
            } else {
                ftruncate(descriptor, 0)
            }
        }
        fchmod(descriptor, 0o600)
        _ = Darwin.write(descriptor, line, line.count)
    }
}

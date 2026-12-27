import Foundation

/// 读日志的最后一段。
public enum LogTail {
    /// 旧的在前。正在写的那份不到 `maxBytes`，就接着读写满以后改名成 `.1` 的那份。
    ///
    /// 写到一半断了电的、从中间读起只剩后半截的、不是文字的，整行都不要。
    public static func lines(of url: URL, maxBytes: Int) -> [String] {
        let latest = tail(of: url, maxBytes)
        guard latest.bytes < maxBytes else { return latest.lines }
        return tail(of: url.appendingPathExtension("1"), maxBytes - latest.bytes).lines + latest.lines
    }

    private static func tail(of url: URL, _ maxBytes: Int) -> (lines: [String], bytes: Int) {
        guard let file = try? FileHandle(forReadingFrom: url) else { return ([], 0) }
        defer { try? file.close() }
        guard let size = try? file.seekToEnd() else { return ([], 0) }
        let start = size > UInt64(maxBytes) ? size - UInt64(maxBytes) : 0
        guard (try? file.seek(toOffset: start)) != nil, let data = try? file.read(upToCount: maxBytes) else { return ([], 0) }
        // 每一行都以换行收尾，最后一个换行后面的不是完整的一行。
        var lines = data.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false).dropLast()
        if start > 0 { lines = lines.dropFirst() }
        return (lines.compactMap { String(validating: $0, as: UTF8.self) }, data.count)
    }
}

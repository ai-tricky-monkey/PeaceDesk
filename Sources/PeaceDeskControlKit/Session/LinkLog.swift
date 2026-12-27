import Foundation

/// 一次连接的情况，只有几个数字。
struct LinkTally {
    var route: ConnectionRoute.Kind?
    /// 从开始连到看见第一张画面，不算人按指纹的时间。
    var untilPicture: Duration?
    var ending: LinkEnding?
    private var outages = 0
    private var longestOutage: Duration?
    private var lostAt: ContinuousClock.Instant?
    /// 每个往返时间出现过几次，单位是十分之一毫秒。可能一连就是好几天，不逐个存。
    private var roundTrips: [Int: Int] = [:]

    mutating func lost(at now: ContinuousClock.Instant = .now) {
        guard lostAt == nil else { return }
        outages += 1
        lostAt = now
    }

    mutating func recovered(at now: ContinuousClock.Instant = .now) {
        guard let lostAt else { return }
        longestOutage = max(longestOutage ?? .zero, now - lostAt)
        self.lostAt = nil
    }

    mutating func add(roundTripMilliseconds milliseconds: Double) {
        guard milliseconds > 0 else { return }
        roundTrips[Int((milliseconds * 10).rounded()), default: 0] += 1
    }

    /// 日志里的一行。不写地址和名字，没有的写「-」。
    func line(at time: Date = .now) -> String {
        let route = switch route {
        case .localNetwork: "局域网"
        case .privateNetwork: "私有网络"
        case nil: "-"
        }
        func milliseconds(_ share: Double) -> String { roundTrip(coveringShare: share).map { String(format: "%.1f 毫秒", $0) } ?? "-" }
        return [time.formatted(Date.ISO8601FormatStyle(timeZone: .current)), route, "首帧 " + (untilPicture.map { "\(Int(($0 / .milliseconds(1)).rounded())) 毫秒" } ?? "-"), "断线 \(outages) 次",
                "最长 " + (longestOutage.map { String(format: "%.1f 秒", $0 / .seconds(1)) } ?? "-"), "往返中位数 " + milliseconds(0.5), "P95 " + milliseconds(0.95), "结束 " + (ending?.rawValue ?? "-")].joined(separator: "  ")
    }

    /// 有这么大比例的往返不超过多少毫秒。
    private func roundTrip(coveringShare share: Double) -> Double? {
        var left = Int((Double(roundTrips.values.reduce(0, +)) * share).rounded(.up))
        for (tenths, count) in roundTrips.sorted(by: { $0.key < $1.key }) {
            left -= count
            if left <= 0 { return Double(tenths) / 10 }
        }
        return nil
    }
}

/// `~/Library/Logs/PeaceDesk/link.log`，每次连接一行。人说「刚才很卡」的时候，有东西可看。
struct LinkLog {
    static var file: URL { FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Logs/PeaceDesk/link.log") }

    var url: URL
    /// 满了就改名成 `.1`，只留这一份旧的。
    var maxBytes = 1 << 20

    func append(_ line: String) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var status = stat()
        if stat(url.path, &status) == 0, status.st_size > maxBytes { rename(url.path, url.path + ".1") }
        let descriptor = open(url.path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o600), bytes = Array((line + "\n").utf8)
        guard descriptor >= 0 else { return }
        _ = write(descriptor, bytes, bytes.count)
        close(descriptor)
    }
}

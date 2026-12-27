/// 锁屏以后多久要密码，是「系统设置 → 锁定屏幕」里的一项。不是马上要的话，断开时锁了也等于没锁。
enum PasswordAfterLock: Equatable, Sendable {
    case immediately
    /// 过一阵才要，或者根本不要。
    case later
    case unknown

    static func read(run: SystemCommand.Runner = { await SystemCommand.run($0, $1, timeout: .seconds(3)) }) async -> Self {
        Self(status: await run("/usr/sbin/sysadminctl", ["-screenLock", "status"]).output)
    }

    /// 例如「screenLock delay is immediate」「screenLock delay is 300 seconds」「screenLock is off」，前面还有时间和进程号。
    init(status: String) {
        guard let said = status.lowercased().firstMatch(of: /screenlock (?:is off|delay is (\S+))/) else {
            self = .unknown
            return
        }
        self = switch said.1 {
        case nil: .later
        case "immediate": .immediately
        case let seconds?: Double(seconds).map { $0 > 0 ? .later : .immediately } ?? .unknown
        }
    }
}

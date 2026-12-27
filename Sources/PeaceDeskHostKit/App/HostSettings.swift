import PeaceDeskLink
import Foundation

/// 被控端重启后也要记得的几件事。
///
/// 除了最早的三项，都要写成可以没有：读旧文件时少一项，整份就读不出来，「已停止接受连接」也会跟着丢掉。
struct HostSettings: Codable, Equatable {
    /// 人点过「停止接受连接」之后是 false，重启也不会自己恢复。
    var isAccepting = true
    var locksWhenDisconnected = true
    var lastConnectedAt: [DeviceID: Date] = [:]
    /// 上次真的把画面送出去。录屏授权过期时系统不会通知，只有它不再往前走。
    var lastPictureAt: Date?
    var recordingApproval: RecordingApproval?
    /// 录屏授权没给过，或者被收回过。给了以后要真的取到一帧才算数。
    var awaitsFirstPicture: Bool?
    /// 配对成功过。之后把名单删空了，也不再从头引导。
    var hasPaired: Bool?
    var startsAtLogin: Bool?
    /// 锁屏以后，从外面看不看得到画面。实测过，或者有人连过来的时候顺手看到了，才知道。
    var isBlankWhenLocked: Bool?
    /// 上一次锁着却一直没有画面的，是什么时候连上的那一次。再来一次才下结论。
    var lastBlankSessionAt: Date?
    /// 知道锁屏后看不到画面，仍然选了锁屏。
    var keepsLockingAnyway: Bool?
    /// 上次为了读对控制键鼠的授权，自己重新打开的时候。
    var reopenedToReadControlAt: Date?

    static func load(from url: URL) -> HostSettings { (try? JSONDecoder().decode(HostSettings.self, from: Data(contentsOf: url))) ?? HostSettings() }
    /// 返回有没有真的存下来。
    @discardableResult func save(to url: URL) -> Bool { (try? PrivateFile.write(JSONEncoder().encode(self), to: url)) != nil }
}

/// 录屏授权隔一阵要重新确认：先隔 30 天，以后隔 90 天。
///
/// 系统不说上次是什么时候确认的，只能从取到画面的时间推算。拿不准就往早了算。
struct RecordingApproval: Codable, Equatable {
    var confirmedAt: Date
    var isRenewed = false

    private static let day: TimeInterval = 86_400

    /// 系统多半在这一天前后再问一次。
    var expiresAt: Date { confirmedAt + (isRenewed ? 90 : 30) * Self.day }

    func isExpiringSoon(at now: Date) -> Bool { expiresAt.timeIntervalSince(now) < 7 * Self.day }

    /// 这时开始的采集取到了画面。已经过了日子的话，说明当中又确认过；哪天确认的不知道，按到期那天算。
    mutating func pictureTaken(at time: Date) {
        while time >= expiresAt { (confirmedAt, isRenewed) = (expiresAt, true) }
    }
}

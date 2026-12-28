import PeaceDeskCore
import Foundation

/// 「反馈问题…」要拷的文字。人会把它贴到网上，谁都看得到：只写固定的几句话和数字，名字、地址、用户名一样都不碰。
@MainActor enum ProblemReport {
    static func text(on thisMac: ReportedMac, about model: ControllerModel, recent links: [LoggedLink]) -> String {
        // 开着窗口的都写。一个都没开着，多半说的是最近连过的那台。
        let open = model.hosts.filter { model.sessions[$0.id] != nil }, latest = model.hosts.max { ($0.lastConnectedAt ?? .distantPast) < ($1.lastConnectedAt ?? .distantPast) }
        let hosts = open.isEmpty ? [latest].compactMap(\.self) : open
        let others = hosts.enumerated().map { index, host in
            let session = model.sessions[host.id], mac = ReportedMac(version: session?.hostVersion ?? host.hostVersion, system: session?.hostSystem, model: session?.macModel ?? host.macModel)
            let said = ([mac.described(running: "PeaceDeskHost")] + (session.map(standing) ?? [])).joined(separator: String(localized: "，"))
            return hosts.count > 1 ? String(localized: "那台 Mac \(index + 1)：\(said)") : String(localized: "那台 Mac：\(said)")
        }
        let recent = links.isEmpty ? [String(localized: "还没有连接的记录。")] : [String(localized: "最近的连接，最新的在最上面：")] + links.map(\.text)
        return ([String(localized: "这台 Mac：\(thisMac.described(running: "PeaceDesk"))")] + others + [""] + recent).joined(separator: "\n") + "\n"
    }

    /// 没连上过的不进日志，开着的窗口停在哪里要在这里说。
    private static func standing(of session: RemoteSessionModel) -> [String] {
        let phase = switch session.phase {
        case .connecting: String(localized: "正在连（句子中间）", defaultValue: "正在连")
        case .connected: String(localized: "连着")
        case .reconnecting: String(localized: "断了，正在重连")
        case .ended(let end): LinkEnding(end).explanation
        }
        guard session.phase != .connected else { return [phase] }
        let reason: String? = switch session.unreachableReason {
        case .offline: String(localized: "这台 Mac 没有连上网络（句子中间）", defaultValue: "这台 Mac 没有连上网络")
        case .noPrivateNetwork: String(localized: "这台 Mac 没有连着私有网络（句子中间）", defaultValue: "这台 Mac 没有连着私有网络")
        case .privateAddressUnknown: String(localized: "不知道它在私有网络里的地址")
        case .hostNotRunning: String(localized: "它开着，PeaceDeskHost 没接受连接")
        case .portBlocked: String(localized: "它开着，但不让 PeaceDesk 连")
        case .silent: String(localized: "它没有回音")
        case nil: nil
        }
        return [phase] + [reason].compactMap(\.self)
    }
}

/// 日志里的一次连接。按写的时候的格式去认，认不出的整行不要：日志谁都改得了，里面混进了什么说不准。
struct LoggedLink: Equatable {
    let text: String

    init?(_ line: String) {
        guard let found = line.wholeMatch(of: /\d{4}-(\d{2})-(\d{2})T(\d{2}:\d{2}):\d{2}(?:Z|[+-]\d{2}:?\d{2})  (?:(局域网)|私有网络)  首帧 (?:(\d{1,9}) 毫秒|-)  断线 (\d{1,9}) 次  最长 (?:(\d{1,9}\.\d) 秒|-)  往返中位数 (?:(\d{1,9}\.\d) 毫秒|-)  P95 (?:(\d{1,9}\.\d) 毫秒|-)(?:  结束 (.+))?/),
              let month = Int(found.1), let day = Int(found.2) else { return nil }
        // 时区看得出人大概在哪里，不要。
        func milliseconds(_ number: Substring?) -> String { number.map { String(localized: "\(String($0)) 毫秒") } ?? "-" }
        let figures = [found.4 == nil ? String(localized: "私有网络（句子中间）", defaultValue: "私有网络") : String(localized: "局域网"), String(localized: "首帧 \(milliseconds(found.5))"), String(localized: "断线 \(Int(found.6) ?? 0) 次"), String(localized: "最长 \(found.7.map { String(localized: "\(String($0)) 秒") } ?? "-")"), String(localized: "往返中位数 \(milliseconds(found.8))"), "P95 \(milliseconds(found.9))"]
        var parts = [String(localized: "\(month) 月 \(day) 日 \(String(found.3))"), figures.joined(separator: "  ")]
        // 新版没有写是怎么断的。
        if let written = found.10 {
            guard let ending = LinkEnding(rawValue: String(written)) else { return nil }
            // 一行放不下，要折成两行。最要紧的放在前面。
            parts.insert(ending.explanation, at: 1)
        }
        text = parts.joined(separator: "  ")
    }
}

extension LinkLog {
    /// 最近的几次连接，最新的在前。
    func recentLinks() -> [LoggedLink] { LogTail.lines(of: url, maxBytes: 16 << 10).suffix(40).reversed().compactMap(LoggedLink.init) }
}

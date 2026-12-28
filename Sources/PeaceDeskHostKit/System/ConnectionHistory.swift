import PeaceDeskCore
import Foundation
import Network

/// 谁连过这台 Mac，从 host.log 里认出来的。只在这台 Mac 上给人看，不往别处送。
struct ConnectionHistory: Equatable, Sendable {
    struct Entry: Equatable, Identifiable, Sendable {
        let id: Int
        var time: Date
        /// 不知道是哪台的是 nil。
        var name: String?
        var address: String?
        var outcome: Outcome
    }

    enum Outcome: Equatable, Sendable {
        /// 连上了，还没写下是什么时候结束的。
        case open
        /// 断电、崩溃的没写下来，不知道连了多久。
        case ended(after: TimeInterval?)
        case refused(Refusal, times: Int)
    }

    enum Refusal: Hashable, Sendable {
        /// 没配对过的，和取消过配对的，来的时候一个样，分不出是哪一种。
        case unrecognized
        /// 不是从家里的网或私有网络来的。家里有公网 IPv6 时，旁边那台用的也可能是这种地址，所以也说不死。
        case fromPublicAddress
        /// 上次从这个地址连过来的那台，后来取消了配对。
        case unpaired
        case versionMismatch
        /// 人在这台 Mac 上断开过它，它又自己来了。
        case disconnectedHere
        case anotherInControl
        case failedToStart
    }

    /// 连上过的和没让连的各留这么多条。敲门谁都会，不能让它把真正连过的挤掉。
    static let limit = 200
    /// 没配对过的，一天单列这么多个地址，剩下的合成一条：换个来源地址不费事，几分钟就是几百个。
    private static let strangersADay = 10
    /// 最近的在前。
    let entries: [Entry]
    /// 人清空过，之前的都没有了。
    let isCleared: Bool

    /// - Parameter lines: host.log 里的，旧的在前。认不出的跳过。
    init(_ lines: [String], calendar: Calendar = Calendar(identifier: .gregorian)) {
        struct Attempt: Hashable {
            let day: Date, name: String?, address: String?, refusal: Refusal
        }
        // 按标量认。按字认的话，名字开头是音调、肤色这类记号时，会和前面的「并成一个字，整行就认不出来了。
        let format = /(\S+) (\S+)(?: 设备「([^「」]*)」)?(?: 来源「([^「」]*)」)?(?: 代码 -?\d+| 次数 (\d{1,9}))?/.matchingSemantics(.unicodeScalar)
        var entries: [Entry] = [], isCleared = false
        // 正在控制的那一次。刚被接替的也先留着：断了线自己连回来的，日志里是一次「被接替」加一次「开始控制」，在人看来一直没断过。
        var current: Int?, replacedAt: Date?
        var attempts: [Attempt: Int] = [:]
        // 每天已经单列了几个没配对过的地址，两种原因分开数：外面的人来得再多，家里那台试过也还看得到。
        var strangers: [Attempt: Int] = [:]
        // 每个地址上次来的是哪台，和后来取消了配对的有哪些。
        var names: [String: String] = [:], unpaired: Set<String> = []

        for line in lines {
            guard let found = line.wholeMatch(of: format), let time = try? Date(String(found.1), strategy: .iso8601) else { continue }
            let name = found.3.map(String.init), address = found.4.flatMap { $0 == "未知" ? nil : String($0) }

            /// 同一天里反复来的合成一条，不然一台不停地试的会把别的都挤掉。
            func refuse(_ refusal: Refusal, name: String?, times: Int = 1) {
                var attempt = Attempt(day: calendar.startOfDay(for: time), name: name, address: address, refusal: refusal)
                if name == nil, attempts[attempt] == nil {
                    let kind = Attempt(day: attempt.day, name: nil, address: nil, refusal: refusal), listed = strangers[kind, default: 0]
                    if address == HostLog.otherSources || listed >= Self.strangersADay {
                        // 合在一起的两种都有，用说得宽的那一种。
                        attempt = Attempt(day: attempt.day, name: nil, address: HostLog.otherSources, refusal: .fromPublicAddress)
                    } else { strangers[kind] = listed + 1 }
                }
                if let index = attempts[attempt], case .refused(_, let earlier) = entries[index].outcome {
                    (entries[index].time, entries[index].outcome) = (time, .refused(attempt.refusal, times: earlier + times))
                } else {
                    attempts[attempt] = entries.count
                    entries.append(Entry(id: entries.count, time: time, name: name, address: attempt.address, outcome: .refused(attempt.refusal, times: times)))
                }
            }
            /// 不知道连了多久的，就空着。
            func close(at end: Date?) {
                if let current { entries[current].outcome = .ended(after: end.map { max(0, $0.timeIntervalSince(entries[current].time)) }) }
            }

            switch found.2 {
            case "开始控制":
                if let current, entries[current].name == name, entries[current].address == address, replacedAt.map({ time.timeIntervalSince($0) < 30 }) ?? true {
                    entries[current].outcome = .open
                } else {
                    if replacedAt == nil { close(at: nil) }
                    current = entries.count
                    entries.append(Entry(id: entries.count, time: time, name: name, address: address, outcome: .open))
                }
                replacedAt = nil
                if let name {
                    unpaired.remove(name)
                    if let address { names[address] = name }
                }
            case "被接替":
                close(at: time)
                replacedAt = time
            case "主控端断开", "连接中断", "本机结束会话":
                close(at: time)
                (current, replacedAt) = (nil, nil)
            case "启动", "上次会话没有正常结束":
                if replacedAt == nil { close(at: nil) }
                (current, replacedAt) = (nil, nil)
            case "取消配对": if let name { unpaired.insert(name) }
            case "清空记录": (entries, isCleared, current, replacedAt, attempts, names, unpaired) = ([], true, nil, nil, [:], [:], [])
            case "未通过认证的连接":
                let known = address.flatMap { names[$0] }.flatMap { unpaired.contains($0) ? $0 : nil }
                refuse(known != nil ? .unpaired : address.map(Self.isPublic) ?? false ? .fromPublicAddress : .unrecognized, name: known, times: found.5.flatMap { Int($0) } ?? 1)
            case "版本对不上": refuse(.versionMismatch, name: name)
            case "在这边断开过，没让它自己连回来": refuse(.disconnectedHere, name: name)
            case "另一台正在控制，没让它自己连回来": refuse(.anotherInControl, name: name)
            case "会话没能开始": refuse(.failedToStart, name: name)
            default: break
            }
        }
        var visits = 0, refusals = 0
        self.entries = entries.sorted { ($0.time, $0.id) > ($1.time, $1.id) }.filter {
            if case .refused = $0.outcome {
                refusals += 1
                return refusals <= Self.limit
            }
            visits += 1
            return visits <= Self.limit
        }
        self.isCleared = isCleared
    }

    private static func isPublic(_ address: String) -> Bool {
        (IPv4Address(address)?.rawValue ?? IPv6Address(address)?.rawValue).map { !PeerAddress.isPrivate(Array($0)) } ?? false
    }

    // MARK: 按天分组

    struct Day: Equatable, Identifiable {
        let id: Date
        let title: String
        let entries: [Entry]
    }

    func days(now: Date = .now, calendar: Calendar = Calendar(identifier: .gregorian)) -> [Day] {
        Dictionary(grouping: entries) { calendar.startOfDay(for: $0.time) }.sorted { $0.key > $1.key }.map { Day(id: $0.key, title: Self.title(of: $0.key, now: now, calendar), entries: $0.value) }
    }

    /// 「今天」「昨天」「12 月 3 日」「2025 年 12 月 3 日」。
    private static func title(of day: Date, now: Date, _ calendar: Calendar) -> String {
        if calendar.isDate(day, inSameDayAs: now) { return String(localized: "今天") }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(day, inSameDayAs: yesterday) { return String(localized: "昨天") }
        let year = calendar.component(.year, from: day), isThisYear = year == calendar.component(.year, from: now)
        guard Locale.interface.language.languageCode == .chinese else {
            let format = Date.FormatStyle(locale: .interface, calendar: calendar, timeZone: calendar.timeZone).month(.wide).day()
            return day.formatted(isThisYear ? format : format.year())
        }
        let monthAndDay = "\(calendar.component(.month, from: day)) 月 \(calendar.component(.day, from: day)) 日"
        return isThisYear ? monthAndDay : "\(year) 年 \(monthAndDay)"
    }
}

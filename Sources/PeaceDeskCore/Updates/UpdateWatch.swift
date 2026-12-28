import Foundation
import Observation

/// 有没有新版。只查、只告诉、只带人去下载页：不自己下载，也不替换应用。
@MainActor @Observable public final class UpdateWatch {
    public enum Status: Equatable, Sendable { case checking, upToDate, newer(PublishedRelease), failed(UpdateProblem) }
    public enum DailyChecks: Sendable { case notAsked, on, off }
    /// 在哪个应用里。
    public enum App: Sendable { case controller, host }

    /// 退出应用以后也要记着的。
    struct Memory: Codable, Equatable {
        /// nil 是还没问过。
        var checksDaily: Bool?
        /// GitHub 上一次给出回答的时候。
        var answeredAt: Date?
        var latest: PublishedRelease?
        var hasOpened = false
    }

    struct System {
        var now: @MainActor () -> Date
        /// 电脑睡着的时间不能算在里面：不然一醒来就到点，那时网络多半还没连上。
        var sleep: @MainActor (Duration) async throws -> Void
        var latestRelease: @MainActor () async -> Result<PublishedRelease, UpdateProblem>
        var load: @MainActor () -> Memory
        var save: @MainActor (Memory) -> Void
        var open: @MainActor (URL) -> Void
        /// 弹出提示框，等人点完。点了「去下载」是 true。
        var show: @MainActor (UpdateNotice) async -> Bool
    }

    /// 最近一次查得怎么样。这次打开应用以后还没查过，就是 nil。
    public private(set) var status: Status?
    private var memory: Memory
    private var isFirstOpening = true
    private let current: AppVersion
    private let app: App
    private let system: System
    @ObservationIgnored private var asking: Task<Status, Never>?
    @ObservationIgnored private var looking: Task<Void, Never>?
    @ObservationIgnored private var isTelling = false

    init(current: AppVersion, in app: App, system: System) {
        (self.current, self.app, self.system) = (current, app, system)
        memory = system.load()
    }

    /// 应用打开时调一次。
    public func start() {
        isFirstOpening = !memory.hasOpened
        if isFirstOpening { remember { $0.hasOpened = true } }
        lookDaily()
    }

    /// 已经知道的新版。后来没查成，也不会忘。
    public var newer: PublishedRelease? { memory.latest.flatMap { current < $0.version ? $0 : nil } }

    /// 那台 Mac 上的比已经知道的最新版旧。没查过，或者读不懂它的版本，就不说。
    public func isOutdated(_ version: String?) -> Bool {
        guard let version = version.flatMap(AppVersion.init), let latest = memory.latest?.version else { return false }
        return version < latest
    }

    public var dailyChecks: DailyChecks {
        switch memory.checksDaily {
        case nil: .notAsked
        case true?: .on
        case false?: .off
        }
    }

    /// 要不要问一句「每天看一次吗」。头一次打开时人正忙着配对，先不问。
    public var asksAboutDailyChecks: Bool { dailyChecks == .notAsked && !isFirstOpening }

    public func setChecksDaily(_ isOn: Bool) {
        remember { $0.checksDaily = isOn }
        lookDaily()
    }

    /// 主菜单里的那一项。只连一台 Mac 的人，打开应用就直接连上了，「我的 Mac」底下那一行多半看不到。
    public var menuTitle: String { newer.map { String(localized: "有新版 \(String(describing: $0.version))…") } ?? String(localized: "检查更新…") }

    /// 人点了菜单里的那一项：现在就问，问没问到都说一声。没问到，但早就知道有新版，就说知道的那一版。
    public func checkAndTell() {
        tell {
            let status = await self.check()
            guard case .failed = status, let newer = self.newer else { return status }
            return .newer(newer)
        }
    }

    /// 人点了「有新版 …」：说已经知道的，不用再问一次。
    public func tellAboutNewer() { tell { self.newer.map(Status.newer) } }

    public func openDownloadPage() {
        if let newer { system.open(newer.page) }
    }

    /// 提示框一次只开一个。
    private func tell(_ find: @escaping @MainActor () async -> Status?) {
        guard !isTelling else { return }
        isTelling = true
        Task {
            defer { isTelling = false }
            guard let status = await find(), let notice = UpdateNotice(about: status, current: current, app: app) else { return }
            if await system.show(notice), let page = notice.page { system.open(page) }
        }
    }

    /// 每小时看一眼满没满一天，满了就问一次。没问到就等下一个小时，不出声。
    private func lookDaily() {
        looking?.cancel()
        guard dailyChecks == .on else { return }
        looking = Task { [weak self, system] in
            // 刚醒来就被关掉的话，也不能再问这一次。
            while !Task.isCancelled, let isDue = self?.isDue {
                if isDue { await self?.check() }
                do { try await system.sleep(.seconds(3_600)) } catch { return }
            }
        }
    }

    private var isDue: Bool {
        guard let last = memory.answeredAt else { return true }
        // 时钟往回拨过的话，上一次会在将来。当成到点，不然要等到那一天才会再查。
        return !(0..<86_400).contains(system.now().timeIntervalSince(last))
    }

    /// 问一次 GitHub。正在问的时候又来问，等的是同一次。
    @discardableResult private func check() async -> Status {
        if let asking { return await asking.value }
        let asking = Task {
            let answer = learn(await system.latestRelease())
            (self.asking, status) = (nil, answer)
            return answer
        }
        (self.asking, status) = (asking, .checking)
        return await asking.value
    }

    private func learn(_ answer: Result<PublishedRelease, UpdateProblem>) -> Status {
        switch answer {
        case .success(let release):
            remember { ($0.latest, $0.answeredAt) = (release, system.now()) }
            return current < release.version ? .newer(release) : .upToDate
        case .failure(let problem):
            // 说「还没有发布过」也是回答：不用每小时再问，以前说的那一版多半是撤掉了，也别再提。
            if problem == .nothingPublished { remember { ($0.latest, $0.answeredAt) = (nil, system.now()) } }
            return .failed(problem)
        }
    }

    private func remember(_ change: (inout Memory) -> Void) {
        change(&memory)
        system.save(memory)
    }
}

import AppKit

extension UpdateWatch {
    /// 正式运行时用的那一套。直接编出来就跑的没有版本号，没法比，也就没有这项功能。
    public static func live(in app: App) -> UpdateWatch? {
        guard let current = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String).flatMap(AppVersion.init) else { return nil }
        let key = "updates"
        return UpdateWatch(current: current, in: app, system: System(
            now: { .now },
            sleep: { try await Task.sleep(for: $0, tolerance: .seconds(60), clock: .suspending) },
            latestRelease: { await PublishedRelease.latest() },
            load: { UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(Memory.self, from: $0) } ?? Memory() },
            save: { UserDefaults.standard.set(try? JSONEncoder().encode($0), forKey: key) },
            open: { NSWorkspace.shared.open($0) },
            show: { notice in await withCheckedContinuation { answered in MainRunLoop.perform { answered.resume(returning: notice.ask()) } } }))
    }
}

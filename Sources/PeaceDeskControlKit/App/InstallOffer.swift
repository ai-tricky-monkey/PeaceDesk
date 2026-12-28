import AppKit
import PeaceDeskCore

/// 打开的是下载来的那一份时，先问要不要放进「应用程序」。
///
/// 留在磁盘映像里，推出以后就没了，聚焦搜索也找不到它。问完之前什么都不启动：不去找局域网里的 Mac，系统就不会替这一份来问「本地网络」。
struct InstallOffer {
    enum Plan: Equatable {
        /// 已经装好的，或者人自己放在别处用的。
        case start
        /// 「应用程序」里已经有同一版，或者更新的。
        case openInstalled
        /// 带着「应用程序」里现在那一份的版本。
        case ask(installed: String?)
    }

    var plan: Plan
    var mover: AppMover
    var version: String?
    /// 「应用程序」里的那一份是不是正开着。
    var isInstalledOpen: @MainActor () -> Bool = { false }
    /// 标题、说明、按钮，返回点了第几个。
    var ask: @MainActor (_ title: String, _ detail: String, _ buttons: [String]) async -> Int

    /// - Parameter isInstalledIntact: 要把整个应用读一遍，用得着才查。
    static func plan(bundlePath: String, isOnReadOnlyVolume: Bool, version: String?, installedVersion: String?, isInstalledIntact: () -> Bool) -> Plan {
        // 下载以后没在访达里挪过地方的，系统会换到一个临时位置运行，看不出原来在哪。
        guard isOnReadOnlyVolume || bundlePath.contains("/AppTranslocation/") else { return .start }
        if let own = version.flatMap(AppVersion.init), let installed = installedVersion.flatMap(AppVersion.init), installed >= own, isInstalledIntact() { return .openInstalled }
        return .ask(installed: installedVersion)
    }

    /// 「应用程序」里的那一份不肯退出。
    struct StillOpen: LocalizedError {
        var errorDescription: String? { String(localized: "「应用程序」里的 PeaceDesk 还开着。先退出它，再打开新的这一份。") }
    }

    /// 问完、办完，返回这一份要不要照常启动。不用的话，「应用程序」里的那一份已经开着，这一份该退出了。
    @MainActor func startsThisCopy() async -> Bool {
        switch plan {
        case .start: return true
        case .openInstalled: return (try? await mover.openInstalled()) == nil
        case .ask(let old):
            let title = old == nil ? String(localized: "把 PeaceDesk 放进「应用程序」吗？") : String(localized: "换成新的 PeaceDesk 吗？")
            let detail = old.map { AppMover.replacement(of: $0, with: version) } ?? String(localized: "放好以后，用聚焦搜索就能找到它。现在打开的是下载来的那一份，还没有装。")
            guard await ask(title, detail, [String(localized: "移到「应用程序」并重新打开"), old == nil ? String(localized: "先不移") : String(localized: "先不换")]) == 0 else {
                // 旧的正开着就回到旧的。两份一起开着会抢同一份名单，后连上的还会把正连着的顶掉。
                return isInstalledOpen() ? (try? await mover.openInstalled()) == nil : true
            }
            do {
                try await mover.move()
                return false
            } catch {
                let advice = error is StillOpen ? "" : String(localized: "\n也可以自己动手：退出 PeaceDesk，把它拖进「应用程序」，再从那里打开。")
                _ = await ask(String(localized: "没能把 PeaceDesk 放进「应用程序」"), error.localizedDescription + advice, [String(localized: "好")])
                // 有旧的就接着用旧的，不和它一起开着。
                return old == nil ? true : (try? await mover.openInstalled()) == nil
            }
        }
    }
}

extension InstallOffer {
    @MainActor static func live(to place: URL = place()) -> Self {
        let bundle = Bundle.main.bundleURL, version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let mover = AppMover(
            to: place, reopensOld: false,
            stop: {
                runningCopies(at: place).forEach { $0.terminate() }
                try await waitUntilGone { !runningCopies(at: place).isEmpty }
            },
            open: {
                let configuration = NSWorkspace.OpenConfiguration()
                // 两份的标识一样。不说明白，系统可能只把眼前这一份带到前面，就当是打开了。
                configuration.allowsRunningApplicationSubstitution = false
                let app = try await NSWorkspace.shared.openApplication(at: place, configuration: configuration)
                // 一起来就崩的不算打开了。机器忙时起得慢，等不到不算没打开。
                for _ in 0..<100 where !app.isFinishedLaunching {
                    guard !app.isTerminated else { throw AppMover.Failure(String(localized: "放好了，但是打不开它。")) }
                    try await Task.sleep(for: .milliseconds(100))
                }
            })
        let plan = plan(bundlePath: bundle.path, isOnReadOnlyVolume: (try? bundle.resourceValues(forKeys: [.volumeIsReadOnlyKey]))?.volumeIsReadOnly == true,
                        version: version, installedVersion: mover.installedVersion) { AppMover.isIntact(place) }
        return Self(plan: plan, mover: mover, version: version, isInstalledOpen: { !runningCopies(at: place).isEmpty }) { title, detail, buttons in
            await withCheckedContinuation { answer in MainRunLoop.perform { answer.resume(returning: NSAlert.show(title, detail, buttons: buttons)) } }
        }
    }

    private static func runningCopies(at place: URL) -> [NSRunningApplication] {
        NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "").filter { $0.bundleURL?.path == place.path }
    }

    /// 文件没传完的会先问人，人可能选了接着传。
    static func waitUntilGone(patience: Duration = .seconds(10), pause: Duration = .milliseconds(100), isOpen: @Sendable () -> Bool) async throws {
        let deadline = ContinuousClock.now + patience
        while isOpen() {
            guard ContinuousClock.now < deadline else { throw StillOpen() }
            try await Task.sleep(for: pause)
        }
    }

    /// 装在哪。「应用程序」有两个：大家共用的，和自己主目录里的。只装在后一个里的，就还用那里。
    static func place(isThere: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }) -> URL {
        let places = ["", NSHomeDirectory()].map { URL(filePath: $0 + "/Applications/PeaceDesk.app") }
        return places.first(where: isThere) ?? places[0]
    }
}

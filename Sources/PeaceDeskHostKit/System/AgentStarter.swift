import AppKit
import PeaceDeskCore

/// 叫起常驻的那一份。
///
/// 人在外面时，一份都没有就再也连不上了。launchd 只会把自己拉起的那一份再拉起来，所以能归它管就归它管；它不肯，也要先有一份在跑。
struct AgentStarter: Sendable {
    /// 自己就是 launchd 拉起的那一份。
    var isRunByLaunchd: Bool
    var handToLaunchd: @Sendable () async throws -> Void
    /// 起来的那一份不归 launchd 管，退了就没人再拉起来。
    var openDirectly: @Sendable () async throws -> Void

    func start() async throws {
        do { try await handToLaunchd() } catch { try await openDirectly() }
    }

    /// 退出之前先问：退了以后还有没有人接着跑。不归 launchd 管的，要先叫起一份来，它会等这一份退了再开始。
    func hasSuccessor() async -> Bool {
        if isRunByLaunchd { return true }
        return (try? await start()) != nil
    }
}

extension AgentStarter {
    static let live = AgentStarter(
        isRunByLaunchd: HostLaunchAgent.isRunningThisProcess, handToLaunchd: { try await HostLaunchAgent().install(from: .applications) },
        openDirectly: {
            let agent = NSWorkspace.OpenConfiguration()
            agent.arguments = ["--agent"]
            agent.createsNewApplicationInstance = true
            _ = try await NSWorkspace.shared.openApplication(at: URL(filePath: InstallLocation.bundlePath), configuration: agent)
        })
}

/// launchd 拉起的那一份，请直接打开的那一份退下。
///
/// 直接打开的那一份崩了就没人再拉起来。人后来在「登录项与扩展」里打开了它，launchd 拉起自己的那一份时，它还占着位置。
enum StepAside {
    private static let name = Notification.Name("io.peacedesk.host.step-aside")

    static func post() { DistributedNotificationCenter.default().postNotificationName(name, object: nil, deliverImmediately: true) }

    @MainActor static func observe(_ onRequest: @escaping @MainActor () -> Void) {
        DistributedNotificationCenter.default().addObserver(forName: name, object: nil, queue: .main) { _ in MainActor.assumeIsolated(onRequest) }
    }
}

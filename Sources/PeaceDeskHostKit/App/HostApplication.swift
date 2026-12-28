import AppKit
import PeaceDeskCore
import PeaceDeskLink
import Foundation

/// 被控端应用的外壳：弄清这一份是来做什么的，把真的系统能力接给 `HostRuntime`，退出前收好尾。
@MainActor public final class HostApplication: NSObject, NSApplicationDelegate {
    /// 这一份是来做什么的。
    enum Launch: Equatable {
        case showVersion
        /// 从 SSH 里下的命令，不需要窗口。
        case command
        /// 不在「应用程序」里，只告诉人怎么放。
        case explainInstallation
        /// 人从访达里打开的：交给 launchd 拉起带 `--agent` 的那一份，自己退出。崩溃后有人重启它，同时也只有一份。
        case handOver
        case agent

        init(arguments: [String], location: InstallLocation) {
            self = switch arguments.dropFirst().first {
            case "--version": .showVersion
            case HostCommandLine.removeDevice: .command
            case _ where location != .applications: .explainInstallation
            case "--agent": .agent
            default: .handOver
            }
        }
    }

    private static let folder = HostData.records.url()

    private let launch: Launch
    private let log = HostLog(url: HostData.logs.url().appending(path: "host.log"))
    /// 启动时磁盘上的那个版本。
    private let version = ExecutableVersion.onDisk
    private var instance: SingleInstance?
    private var runtime: HostRuntime?
    private var statusItem: HostStatusItem?
    private var window: HostWindowController?
    private var termination: (any DispatchSourceSignal)?
    private let quit = OrderlyQuit()
    private let starter = AgentStarter.live
    private var isRelaunching = false
    /// 不在「应用程序」里的那一份，正在把自己移过去。这时退出会留下半截。
    private var isMoving = false

    private init(launch: Launch) { self.launch = launch }

    /// `main` 里只有这一句，不返回。
    public static func run(arguments: [String] = CommandLine.arguments) -> Never {
        VirtualDisplayHelper.runIfRequested(arguments: arguments)
        ScreenCoverHelper.runIfRequested(arguments: arguments)
        let launch = Launch(arguments: arguments, location: .current)
        switch launch {
        case .showVersion:
            print("PeaceDeskHost \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? String(localized: "开发版"))")
            exit(EXIT_SUCCESS)
        case .command:
            Task {
                let result = await HostCommandLine.run(arguments, folder: folder, terminal: HostTerminalGrants(), restart: { try await HostLaunchAgent().restart() })
                if let result { print(result.output) }
                exit(result?.exitCode ?? EXIT_FAILURE)
            }
            dispatchMain()
        case .explainInstallation, .handOver, .agent:
            let application = NSApplication.shared, delegate = HostApplication(launch: launch)
            application.setActivationPolicy(.accessory)
            application.delegate = delegate
            withExtendedLifetime(delegate) { application.run() }
            exit(EXIT_SUCCESS)
        }
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        switch launch {
        case .showVersion, .command: break
        case .explainInstallation: explainInstallation()
        case .handOver: Task { await handOver() }
        case .agent:
            quitOnTermination()
            Task { await start() }
        }
    }

    // MARK: 不是常驻的那一份

    private func explainInstallation() {
        let model = HostModel(hostName: Host.current().localizedName ?? "Mac"), mover = HostMover.live(folder: Self.folder)
        model.version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        model.installation = .notInApplications
        model.move.installedVersion = mover.installedVersion
        model.move.interruptsControl = SessionMarker(url: Self.folder.appending(path: "session")).hasUnfinishedSession
        model.perform = { [weak self, unowned model] action in
            switch action {
            case .moveToApplications: self?.moveToApplications(with: mover, model)
            case .showApplicationsFolder: NSWorkspace.shared.open(URL(filePath: "/Applications", directoryHint: .isDirectory))
            default: break
            }
        }
        let window = HostWindowController(model: model)
        self.window = window
        window.show(.home)
    }

    private func moveToApplications(with mover: HostMover, _ model: HostModel) {
        guard !isMoving else { return }
        isMoving = true
        model.move.progress = .moving
        Task {
            do {
                try await mover.move()
                isMoving = false
                MainRunLoop.perform { NSApp.terminate(nil) }
            } catch {
                isMoving = false
                model.move.progress = .failed(reason: error.localizedDescription)
                // 等的时候窗口可能已经被关掉了。
                window?.show(.home)
            }
        }
    }

    private func handOver() async {
        WindowRequest.post(in: Self.folder)
        do {
            try await starter.start()
            exit(EXIT_SUCCESS)
        } catch {
            let reason = error.localizedDescription
            MainRunLoop.perform {
                NSAlert.show(String(localized: "PeaceDeskHost 没能启动"), reason)
                exit(EXIT_FAILURE)
            }
        }
    }

    // MARK: 常驻的那一份

    private func start() async {
        do {
            let lock = Self.folder.appending(path: "lock"), isRunByLaunchd = starter.isRunByLaunchd
            if isRunByLaunchd, try SingleInstance.acquire(at: lock) == nil { StepAside.post() }
            // 上一份可能还在收尾，马上放弃的话就一份都不剩了。归 launchd 管的这一份更不能放弃：以失败退出，过一会儿又会被拉起来再等。
            guard let instance = try await SingleInstance.acquire(at: lock, waitingUpTo: .seconds(10)) else { exit(isRunByLaunchd ? EXIT_FAILURE : EXIT_SUCCESS) }
            self.instance = instance
            log.record("启动")
            let identity = try DeviceIdentity.loadOrCreate(at: Self.folder.appending(path: "identity"))
            let services = HostServices.live(folder: Self.folder) { [weak self] in Task { @MainActor in self?.relaunch() } }
            let runtime = try HostRuntime(folder: Self.folder, identity: identity, services: services, log: log, system: .live(folder: Self.folder, probe: HostProbe(services: services)))
            let window = HostWindowController(model: runtime.model, reportText: { [unowned runtime] in runtime.reportText() }, problemReportText: { [unowned runtime] in runtime.problemReportText() })
            (self.runtime, self.window) = (runtime, window)
            runtime.onWoundDown = { [weak self] in
                // 窗口记着自己的位置，图标记着自己的次序，关掉的时候才写。要赶在删设置之前。
                self?.window?.close()
                self?.statusItem = nil
            }
            await runtime.start()
            runtime.model.updates = .live(in: .host)
            runtime.model.updates?.start()
            // 先弄清状况再露面，第一眼就是对的。
            statusItem = HostStatusItem(model: runtime.model) { window.show($0) }

            ScreenCapture.renewPermission()
            WindowRequest.observe { [weak self] in self?.showRequestedWindow() }
            showRequestedWindow()
            if !isRunByLaunchd { offerToLaunchd() }
        } catch {
            startFailed(error)
        }
    }

    /// 不归 launchd 管的这一份，崩了就没人再拉起来。launchd 可能只是当时没有回应，隔一阵没人在用的时候再交给它；它肯了，拉起的那一份会来请这一份退下。
    private func offerToLaunchd() {
        StepAside.observe { [self] in
            if window?.isOpen == true { WindowRequest.leave(in: Self.folder) }
            MainRunLoop.perform { NSApp.terminate(nil) }
        }
        Task {
            while true {
                try? await Task.sleep(for: .seconds(600))
                if runtime?.model.controller == nil, runtime?.isUninstalling != true { try? await starter.handToLaunchd() }
            }
        }
    }

    /// 多半是身份或名单的文件坏了。一分钟没人理就重新打开，再试一次。
    private func startFailed(_ error: any Error) {
        log.record("没能启动", code: (error as NSError).code)
        log.flush()
        Task {
            try? await Task.sleep(for: .seconds(60))
            relaunch()
        }
        let reason = error.localizedDescription
        MainRunLoop.perform {
            if NSAlert.show(String(localized: "PeaceDeskHost 没能启动，现在连不上这台 Mac"), reason, buttons: [String(localized: "再试一次"), String(localized: "退出")]) == 0 {
                WindowRequest.leave(in: Self.folder)
                self.relaunch()
            } else { exit(EXIT_SUCCESS) }
        }
    }

    /// 有人从访达里又打开了一次。装过新版本的话，先换成新的再给他看。
    private func showRequestedWindow() {
        guard runtime?.isUninstalling != true, WindowRequest.isPending(in: Self.folder) else { return }
        if version != .onDisk {
            Task {
                do { try await HostLaunchAgent().restart() } catch { if starter.isRunByLaunchd { showWindow() } else { relaunch() } }
            }
        } else { showWindow() }
    }

    private func showWindow() {
        WindowRequest.fulfill(in: Self.folder)
        window?.show(.home)
    }

    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        guard launch == .agent, runtime?.isUninstalling != true else { return false }
        WindowRequest.post(in: Self.folder)
        return false
    }

    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { launch == .explainInstallation && !isMoving }

    // MARK: 退出

    /// 以失败退出，launchd 会再拉起来。不归它管的，先叫起接班的再退；叫不起来就不退，带着毛病在跑也比一份都没有强。
    private func relaunch() {
        guard !isRelaunching else { return }
        isRelaunching = true
        Task {
            guard await starter.hasSuccessor() else {
                isRelaunching = false
                return log.record("叫不起新的一份，没有退出")
            }
            // 人正看着窗口，新的一份要把它带回来，不然像闪退。
            if window?.isOpen == true { WindowRequest.leave(in: Self.folder) }
            // 最多收尾几秒：画面都恢复不了了，别的系统服务也可能卡住。
            Task {
                try? await Task.sleep(for: .seconds(8))
                _exit(EXIT_FAILURE)
            }
            await runtime?.shutDown()
            log.flush()
            _exit(EXIT_FAILURE)
        }
    }

    /// 系统注销、重新安装、从 SSH 里重启时，launchd 发来的是信号，不是菜单里的「退出」。
    private func quitOnTermination() {
        // 不用 SIG_IGN：它会传给子进程。
        signal(SIGTERM) { _ in }
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler { MainRunLoop.perform { NSApp.terminate(nil) } }
        source.activate()
        termination = source
    }

    /// 告诉另一台、锁屏、恢复音量和屏幕排列，都做完再退。
    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let runtime else { return isMoving ? .terminateCancel : .terminateNow }
        return quit.begin { [log] in
            await runtime.shutDown()
            log.record("退出")
            log.flush()
        }
    }
}

/// 从访达里打开的那一份请常驻的那一份露个面。
///
/// 常驻的可能还没起来，所以留个文件；可能早就在跑，所以再喊一声。
enum WindowRequest {
    private static let name = Notification.Name("io.peacedesk.host.show-window")
    private static func file(in folder: URL) -> URL { folder.appending(path: "show-window") }

    /// 留给下一份看，不惊动正在跑的这一份。
    static func leave(in folder: URL) { try? PrivateFile.write(Data(), to: file(in: folder)) }

    static func post(in folder: URL) {
        leave(in: folder)
        DistributedNotificationCenter.default().postNotificationName(name, object: nil, deliverImmediately: true)
    }

    @MainActor static func observe(_ onRequest: @escaping @MainActor () -> Void) {
        DistributedNotificationCenter.default().addObserver(forName: name, object: nil, queue: .main) { _ in MainActor.assumeIsolated(onRequest) }
    }

    static func isPending(in folder: URL) -> Bool { FileManager.default.fileExists(atPath: file(in: folder).path) }
    static func fulfill(in folder: URL) { try? FileManager.default.removeItem(at: file(in: folder)) }
}

/// 覆盖安装之后，正在跑的还是旧的那一份。
struct ExecutableVersion: Equatable {
    var inode: UInt64 = 0
    var modifiedAt = 0

    static var onDisk: ExecutableVersion { ExecutableVersion(at: Bundle.main.executablePath ?? "") }

    init(at path: String) {
        var info = stat()
        if stat(path, &info) == 0 { (inode, modifiedAt) = (info.st_ino, info.st_mtimespec.tv_sec) }
    }
}

import AppKit
import PeaceDeskCore
import PeaceDeskLink
import PeaceDeskShare
import Foundation

/// 主控端应用的外壳：把真的系统能力接给 `ControllerRuntime`，退出前收好尾。
@MainActor public final class ControllerApplication: NSObject, NSApplicationDelegate {
    private static let folder = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Application Support/io.peacedesk.controller")

    private var runtime: ControllerRuntime?
    private var devices: ControllerWindowController?
    private lazy var links = QuickLinkDesk { [weak self] problem in
        self?.devices?.state.linkProblem = problem
        self?.showDevices()
    }
    private let quit = OrderlyQuit()

    /// `main` 里只有这一句，不返回。
    public static func run(arguments: [String] = CommandLine.arguments) -> Never {
        if arguments.dropFirst().first == "--version" {
            print("PeaceDesk \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? String(localized: "开发版"))")
            exit(EXIT_SUCCESS)
        }
        let application = NSApplication.shared, delegate = ControllerApplication()
        application.setActivationPolicy(.regular)
        application.delegate = delegate
        withExtendedLifetime(delegate) { application.run() }
        exit(EXIT_SUCCESS)
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        // 是怎么打开的，只有现在问得到。
        let event = NSAppleEventManager.shared().currentAppleEvent, isOpenedAtLogin = event?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
        let isOpenedFromNotification = Self.isOpenedFromNotification(notification), offer = InstallOffer.live()
        guard offer.plan != .start else { return start(isOpenedAtLogin: isOpenedAtLogin, isOpenedFromNotification: isOpenedFromNotification) }
        Task {
            guard await !offer.startsThisCopy() else { return start(isOpenedAtLogin: isOpenedAtLogin, isOpenedFromNotification: isOpenedFromNotification) }
            // 点网址打开的，让「应用程序」里的那一份接着办。
            let early = links.takeWaiting()
            if !early.isEmpty { _ = try? await NSWorkspace.shared.open(early, withApplicationAt: offer.mover.destination, configuration: NSWorkspace.OpenConfiguration()) }
            MainRunLoop.perform { NSApp.terminate(nil) }
        }
    }

    private func start(isOpenedAtLogin: Bool, isOpenedFromNotification: Bool) {
        do {
            var system = ControllerRuntime.System.live(folder: Self.folder) { [weak self] in self?.showDevices() }
            system.notifications = .live
            let runtime = try ControllerRuntime(folder: Self.folder, system: system)
            self.runtime = runtime
            runtime.model.updates = .live(in: .controller)
            runtime.model.updates?.start()
            devices = ControllerWindowController(model: runtime.model)
            let menu = ControllerMenu.make(model: runtime.model) { [weak self] in self?.showDevices() }
            ControllerMenu.install(menu)
            runtime.startBrowsing()
            ClipboardFolder.inCaches(for: .general).removeLeftoversAtLaunch()
            openAtLaunch(runtime.model, isOpenedAtLogin: isOpenedAtLogin, isOpenedFromNotification: isOpenedFromNotification)
        } catch {
            startFailed(error)
        }
    }

    /// 打开应用时直接连的那台。nil 就先显示「我的 Mac」。
    ///
    /// 只能是人自己打开的：连上会把正在用那台 Mac 的另一台顶掉，还会要指纹。
    static func hostToConnectAtLaunch(_ hosts: [SavedHost], connectsOnLaunch: Bool, isOptionHeld: Bool, isOpenedAtLogin: Bool) -> DeviceID? {
        guard connectsOnLaunch, !isOptionHeld, !isOpenedAtLogin, hosts.count == 1, hosts[0].lastConnectedAt != nil else { return nil }
        return hosts[0].id
    }

    /// 人点了一条以前的通知，系统才把应用打开的。他只是想看看，没说要连。
    static func isOpenedFromNotification(_ launch: Notification) -> Bool { launch.userInfo?[NSApplication.launchUserNotificationUserInfoKey] != nil }

    private func openAtLaunch(_ model: ControllerModel, isOpenedAtLogin: Bool, isOpenedFromNotification: Bool) {
        guard !links.start(model) else { return }
        if !isOpenedFromNotification, let id = Self.hostToConnectAtLaunch(model.hosts, connectsOnLaunch: model.connectsOnLaunch, isOptionHeld: NSEvent.modifierFlags.contains(.option), isOpenedAtLogin: isOpenedAtLogin) {
            model.perform(.connect(id))
        }
        // 没有可直接连的，或者这台 Mac 显示不了远程画面。不管怎样都要有一个窗口。
        if model.sessions.isEmpty { showDevices() }
    }

    /// 名单读不出来时不能当成空的接着用：下一次保存就把原来的盖掉了。
    private func startFailed(_ error: any Error) {
        let reason = error.localizedDescription
        MainRunLoop.perform {
            let answer = NSAlert.show(String(localized: "PeaceDesk 读不出记着的 Mac"), String(localized: "名单文件可能坏了。把它移走再打开 PeaceDesk，就能重新配对。原因：\(reason)"), buttons: [String(localized: "在访达里显示"), String(localized: "退出")])
            if answer == 0 { NSWorkspace.shared.activateFileViewerSelecting([HostBook.file(in: Self.folder)]) }
            exit(EXIT_FAILURE)
        }
    }

    private func showDevices() {
        NSApp.activate()
        devices?.showWindow(nil)
        devices?.window?.makeKeyAndOrderFront(nil)
    }

    public func application(_ application: NSApplication, open urls: [URL]) { links.open(urls) }

    public func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        runtime.map { ControllerMenu.makeDockMenu(model: $0.model) { [weak self] in self?.showDevices() } }
    }

    public func applicationDidBecomeActive(_ notification: Notification) { runtime?.refreshPermissions() }

    /// 点程序坞的图标：缩在程序坞里的先放回来；都关了，就显示「我的 Mac」，不自动去连。
    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if let docked = sender.windows.first(where: \.isMiniaturized), !hasVisibleWindows {
            docked.deminiaturize(nil)
            return false
        }
        // 远程窗口还开着，只是整个应用被藏起来了，系统会放出来。
        guard !hasVisibleWindows, runtime?.model.sessions.isEmpty != false else { return true }
        showDevices()
        return false
    }

    public func applicationSupportsSecureRestorableState(_ application: NSApplication) -> Bool { true }

    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let runtime else { return .terminateNow }
        guard Self.agreesToQuit(Array(runtime.model.sessions.values), ask: { NSAlert.show($0, $1, buttons: $2) }) else { return .terminateCancel }
        return quit.begin { await runtime.shutDown() }
    }

    /// 还有文件没传完时先问一次。
    /// - Parameter ask: 标题、说明、按钮，返回点了第几个。
    static func agreesToQuit(_ sessions: [RemoteSessionModel], ask: (_ title: String, _ detail: String, _ buttons: [String]) -> Int) -> Bool {
        let unfinished = sessions.reduce(UnfinishedFiles()) { $0.union($1.unfinishedFiles) }
        return unfinished.isEmpty || ask(String(localized: "还有东西没传完"), String(localized: "退出就停了。\(unfinished.afterStopping)"), [String(localized: "继续传"), String(localized: "退出")]) == 1
    }
}

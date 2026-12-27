import AppKit
import UserNotifications

/// 什么时候弹通知。开关都在「设置…」里。
public struct NotificationChoices: Equatable, Sendable {
    public var whenTerminalRings = true
    public var whenTerminalStops = true
    public var whenFilesFinish = true

    /// 换一下其中一个。
    func toggling(_ choice: WritableKeyPath<Self, Bool>) -> Self {
        var new = self
        new[keyPath: choice].toggle()
        return new
    }
}

/// 叫人要用到的系统能力。不给就什么都不做，测试和演示用替身：没有应用包的进程，一碰系统的通知中心就崩。
struct SystemNotifications {
    struct Notice: Equatable {
        /// 说的是哪个窗口的事。同一个标识的，新的顶掉旧的。
        var id: String
        /// 永远是那台 Mac 的名字。正文是别的机器写的，不能让它冒充系统或别的应用。
        var title: String
        var body: String
    }

    enum Permission { case notAsked, granted, denied }

    /// 上次选的，和怎么记下来。
    var choices = NotificationChoices()
    var saveChoices: (NotificationChoices) -> Void = { _ in }
    var permission: @MainActor () async -> Permission = { .denied }
    /// 系统来问人，他答了才返回。
    var askPermission: @MainActor () async -> Bool = { false }
    var post: (Notice) -> Void = { _ in }
    /// 从通知中心收走。
    var withdraw: (_ id: String) -> Void = { _ in }
    /// 从此人点了哪一条都会来说。应用可能就是因此打开的，所以启动时就要接上。
    var listen: (_ onClick: @escaping @MainActor (_ id: String) -> Void) -> Void = { _ in }
    /// 程序坞的图标跳一下。
    var bounceIcon: () -> Void = {}
    /// 把应用带到前面。
    var activate: () -> Void = {}
    var isAppInFront: () -> Bool = { false }
    /// 应用里的当前窗口。
    var currentWindow: () -> NSWindow? = { nil }
    var now: () -> ContinuousClock.Instant = { .now }
    /// 等这么久，到时候叫一声。
    var wait: @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) }
}

extension SystemNotifications {
    private static let bellKey = "notifiesWhenTerminalRings", stopKey = "notifiesWhenTerminalStops", filesKey = "notifiesWhenFilesFinish"
    /// 通知中心不留住它。
    @MainActor private static var listener: NotificationListener?

    /// 正式应用用的那一套。只在 `ControllerApplication` 里接上。
    @MainActor static var live: Self {
        var system = Self()
        let settings = UserDefaults.standard
        system.choices = .init(whenTerminalRings: settings.object(forKey: bellKey) as? Bool ?? true, whenTerminalStops: settings.object(forKey: stopKey) as? Bool ?? true,
                               whenFilesFinish: settings.object(forKey: filesKey) as? Bool ?? true)
        system.saveChoices = {
            settings.set($0.whenTerminalRings, forKey: bellKey)
            settings.set($0.whenTerminalStops, forKey: stopKey)
            settings.set($0.whenFilesFinish, forKey: filesKey)
        }
        system.bounceIcon = { NSApp.requestUserAttention(.informationalRequest) }
        system.activate = { NSApp.activate() }
        system.isAppInFront = { NSApp.isActive }
        system.currentWindow = { NSApp.mainWindow }
        // 编出来直接跑的没有应用包，只有图标会跳。
        guard Bundle.main.bundleURL.pathExtension == "app" else { return system }
        system.permission = { await savedPermission() }
        system.askPermission = { await requestPermission() }
        system.post = { notice in
            let content = UNMutableNotificationContent()
            (content.title, content.body) = (notice.title, notice.body)
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: notice.id, content: content, trigger: nil))
        }
        system.withdraw = { UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [$0]) }
        system.listen = {
            let new = NotificationListener(onClick: $0)
            listener = new
            UNUserNotificationCenter.current().delegate = new
        }
        return system
    }

    private static func savedPermission() async -> Permission {
        switch await UNUserNotificationCenter.current().notificationSettings().authorizationStatus {
        case .notDetermined: .notAsked
        case .denied: .denied
        default: .granted
        }
    }

    /// 不要声音。问不成的（例如签名系统不认）当成不让。
    private static func requestPermission() async -> Bool { (try? await UNUserNotificationCenter.current().requestAuthorization(options: .alert)) ?? false }
}

/// 系统不一定在主线程上叫它。
private final class NotificationListener: NSObject, UNUserNotificationCenterDelegate {
    private let onClick: @MainActor (_ id: String) -> Void

    init(onClick: @escaping @MainActor (_ id: String) -> Void) { self.onClick = onClick }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler done: @escaping () -> Void) {
        let id = response.notification.request.identifier
        Task { @MainActor [onClick] in onClick(id) }
        done()
    }

    /// 应用在最前面时系统默认不弹。人可能正在远程画面里，看不到终端；真在看终端的，根本不会发。
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler show: @escaping (UNNotificationPresentationOptions) -> Void) {
        show([.banner, .list])
    }
}

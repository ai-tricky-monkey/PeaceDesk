import AppKit
import PeaceDeskCore
import PeaceDeskLink
import SystemConfiguration

extension ControllerRuntime.System {
    private static let shortcutsKey = "capturesSystemShortcuts"
    private static let launchKey = "connectsOnLaunch"

    /// 正式运行时用的那一套。
    /// - Parameter folder: 长期身份放在这里。
    @MainActor static func live(folder: URL, showDevices: @escaping @MainActor () -> Void) -> Self {
        let passwords = SavedPasswords(folder: folder)
        return .init(
            computerName: SCDynamicStoreCopyComputerName(nil, nil) as String? ?? "Mac",
            unlockIdentity: { try await DeviceIdentity.unlock(at: folder.appending(path: "identity"), onConfirmed: passwords.ownerConfirmed) },
            isAccessibilityGranted: { AccessibilityPermission.isGranted },
            isAccessibilityLimitedToChosenApps: { AccessibilityPermission.isLimitedToChosenApps },
            requestAccessibility: {
                // 系统的提示只在头一次出现，之后要靠人自己到设置里打开，所以两样都给。
                AccessibilityPermission.request()
                NSWorkspace.shared.open(PrivacySettings.accessibility.url)
            },
            open: { NSWorkspace.shared.open($0) },
            copy: { text in
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            },
            sendByAirDrop: { $0.sendByAirDrop() },
            showFailure: { reason in MainRunLoop.perform { NSAlert.show(String(localized: "PeaceDesk 有件事没做成"), reason) } },
            show: { window in
                NSApp.activate()
                window.showWindow(nil)
                window.window?.makeKeyAndOrderFront(nil)
            },
            showDevices: showDevices,
            capturesSystemShortcuts: UserDefaults.standard.object(forKey: shortcutsKey) as? Bool ?? true,
            saveCapturesSystemShortcuts: { UserDefaults.standard.set($0, forKey: shortcutsKey) },
            connectsOnLaunch: UserDefaults.standard.object(forKey: launchKey) as? Bool ?? true,
            saveConnectsOnLaunch: { UserDefaults.standard.set($0, forKey: launchKey) },
            passwords: passwords)
    }
}

@preconcurrency import ApplicationServices
import Foundation

/// 控制键鼠的那项授权：被控端投递键鼠、主控端截获系统快捷键都要它。
public enum AccessibilityPermission {
    /// 27.3 起把应用加进去时，系统问它能控制哪些 App。要点的是这个，旁边的「选取 App」只放行选中的几个。
    ///
    /// 名字有两种说法：LinearMouse 的测试和 NewWin 的更新说明都写「覆盖系统保护」，苹果的说明（support.apple.com/zh-cn/149699）写「绕过系统保护」。
    /// 没有在真机上对过，所以连位置一起说。
    public static let everyAppButton = String(localized: "左下角的「覆盖系统保护」")

    /// 随时会变，不要缓存。
    public static var isGranted: Bool {
        // 27.3 起可以只放行个别应用，那时 AXIsProcessTrusted 也说已经允许。
        guard #available(macOS 27.3, *) else { return AXIsProcessTrusted() }
        return AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionTargetBundleIdentifier: kAXTrustedCheckTargetAllApplications] as CFDictionary)
    }

    /// 给是给了，但只放行了人选的几个应用。这时 `isGranted` 是 false。
    public static var isLimitedToChosenApps: Bool {
        guard #available(macOS 27.3, *) else { return false }
        return AXIsProcessTrusted() && !isGranted
    }

    /// 会弹出系统提示，只能由界面上的按钮调用。
    public static func request() {
        var options: [CFString: Any] = [kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true]
        if #available(macOS 27.3, *) { options[kAXTrustedCheckOptionTargetBundleIdentifier] = kAXTrustedCheckTargetAllApplications }
        _ = AXIsProcessTrustedWithOptions(options as CFDictionary)
    }
}

extension OperatingSystemVersion {
    /// 27.3 起给控制键鼠的授权，要多选一步：能控制全部应用，还是只有几个。
    public var asksWhichAppsToControl: Bool { (majorVersion, minorVersion) >= (27, 3) }
}

/// 「系统设置 → 隐私与安全性」里的几页。
public enum PrivacySettings: String, Sendable {
    case screenRecording = "Privacy_ScreenCapture"
    case accessibility = "Privacy_Accessibility"
    case localNetwork = "Privacy_LocalNetwork"

    public var url: URL { URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?\(rawValue)")! }
}

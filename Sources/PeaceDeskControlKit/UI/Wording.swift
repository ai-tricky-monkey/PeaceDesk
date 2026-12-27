import PeaceDeskCore
import Foundation

/// 时间、大小和系统里的名字怎么写。界面只有中文，所以格式也固定用中文，不跟随系统语言。
enum Wording {
    private static let locale = Locale(identifier: "zh_CN")

    /// 「今天 14:32」「昨天 09:05」「2026年12月3日 14:32」。
    static func moment(_ date: Date) -> String { momentFormat.string(from: date) }

    private static let momentFormat = {
        let format = DateFormatter()
        format.locale = locale
        format.dateStyle = .medium
        format.timeStyle = .short
        format.doesRelativeDateFormatting = true
        return format
    }()

    /// 和访达写得一样：「88 KB」。系统的新格式写的是「88 kB」。
    static func size(_ bytes: Int64) -> String { max(0, bytes).formatted(.byteCount(style: .file, spellsOutZero: false).locale(locale)).replacing("kB", with: "KB") }

    /// 「8 秒」「3 分 05 秒」「2 小时 10 分」。
    static func elapsed(_ interval: TimeInterval) -> String {
        let seconds = Int(min(max(0, interval), 360_000))
        return switch seconds {
        case ..<60: "\(seconds) 秒"
        case ..<3_600: String(format: "%d 分 %02d 秒", seconds / 60, seconds % 60)
        default: "\(seconds / 3_600) 小时 \(seconds % 3_600 / 60) 分"
        }
    }

    /// 和那台 Mac 之间走的哪条路。
    static func route(_ kind: ConnectionRoute.Kind) -> String {
        switch kind {
        case .localNetwork: "同一网络"
        case .privateNetwork: "私有网络"
        }
    }

    /// 控制键鼠的那项授权在 27.0 和 27.3 各改过一次名，说错了人在系统设置里找不到。
    static func accessibilityPermission(on version: OperatingSystemVersion) -> String {
        switch (version.majorVersion, version.minorVersion) {
        case (...26, _): "辅助功能"
        case (27, ..<3): "设备控制和数据访问"
        default: "系统与 App 保护覆盖"
        }
    }

    /// - Parameter system: 被控机报来的「Mac mini · macOS 26.4」。看不懂就按 26 说。
    static func systemVersion(ofHost system: String) -> OperatingSystemVersion {
        let match = system.firstMatch(of: /macOS (\d{1,3})(?!\d)(?:\.(\d{1,3})(?!\d))?/)
        return OperatingSystemVersion(majorVersion: match.flatMap { Int($0.1) } ?? 26, minorVersion: match?.2.flatMap { Int($0) } ?? 0, patchVersion: 0)
    }

    /// 在那台 Mac 上怎么把授权给好，才能从这边控制它。
    static func howToAllowControl(onHost system: String, controlsOnlyChosenApps: Bool) -> String {
        let version = systemVersion(ofHost: system), page = "在它的「系统设置 → 隐私与安全性 → \(accessibilityPermission(on: version))」里"
        // 连着的时候给全的，那边也会读成只放行了几个，它要等没人连着了才能重新打开。
        if controlsOnlyChosenApps { return page + "移除 PeaceDeskHost（−），再加一次，这回点\(AccessibilityPermission.everyAppButton)。已经点的是它，就断开，过十几秒再连，PeaceDeskHost 会趁这时自己重新打开" }
        return page + (version.asksWhichAppsToControl ? "点「＋」加上 PeaceDeskHost，再点\(AccessibilityPermission.everyAppButton)，别点「选取 App」" : "打开 PeaceDeskHost")
    }

    /// 在这台 Mac 上怎么把授权给好，系统快捷键才送得过去。
    static func howToAllowShortcuts(on version: OperatingSystemVersion, onlyChosenAppsAllowed: Bool) -> String {
        let name = accessibilityPermission(on: version)
        if onlyChosenAppsAllowed { return "现在只放行了几个 App。在「\(name)」里移除 PeaceDesk（−），再加一次，这回点\(AccessibilityPermission.everyAppButton)。已经点的是它，就退出 PeaceDesk 再打开。" }
        return "给 PeaceDesk「\(name)」授权，就能送到那边。" + whichAppsToAllow(on: version)
    }

    /// 「设置」里的开关开着，⌘Tab 却留在这台 Mac 上，是差了什么。
    static func whyShortcutsStayLocal(on version: OperatingSystemVersion, onlyChosenAppsAllowed: Bool) -> String {
        "还没生效：" + (onlyChosenAppsAllowed ? howToAllowShortcuts(on: version, onlyChosenAppsAllowed: true) : "要先给 PeaceDesk「\(accessibilityPermission(on: version))」授权。" + whichAppsToAllow(on: version))
    }

    private static func whichAppsToAllow(on version: OperatingSystemVersion) -> String {
        version.asksWhichAppsToControl ? "加的时候点\(AccessibilityPermission.everyAppButton)，别点「选取 App」。" : ""
    }
}

extension String {
    /// 对方发来的名字、路径和说明，显示前先过一遍：去掉换行、控制字符和会改变文字方向的字符，太长就截断。
    /// 超长的内容会卡住排版；方向字符能把「.app」伪装成「.txt」。
    var asLabel: String {
        var kept = UnicodeScalarView(), count = 0
        // 按标量数，不按字符数：一个字符后面可以跟着一百万个音调符号。
        for scalar in unicodeScalars.prefix(4_000) where count < 200 {
            switch scalar.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator: continue
            // 表情符号靠零宽连字符拼起来，这个要留。
            case .format where scalar != "\u{200D}": continue
            default:
                kept.append(scalar)
                count += 1
            }
        }
        return String(kept) + (unicodeScalars.count > 200 && count == 200 ? "…" : "")
    }
}

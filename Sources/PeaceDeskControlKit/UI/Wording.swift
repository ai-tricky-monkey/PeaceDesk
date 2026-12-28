import PeaceDeskCore
import Foundation

/// 时间、大小和系统里的名字怎么写。写法跟着界面的语言走，见 `Locale.interface`。
enum Wording {
    /// 「今天 14:32」「昨天 09:05」「2026年12月3日 14:32」。英文写在句子里的是「today at 2:32 PM」，单独放着要大写。
    static func moment(_ date: Date, standsAlone: Bool = false) -> String { (standsAlone ? momentAlone : momentInSentence).string(from: date) }

    private static let momentInSentence = momentFormat(.middleOfSentence), momentAlone = momentFormat(.standalone)

    private static func momentFormat(_ context: Formatter.Context) -> DateFormatter {
        let format = DateFormatter()
        format.locale = .interface
        format.dateStyle = .medium
        format.timeStyle = .short
        format.doesRelativeDateFormatting = true
        format.formattingContext = context
        return format
    }

    /// 和访达写得一样：「88 KB」。系统的新格式写的是「88 kB」。
    static func size(_ bytes: Int64) -> String { max(0, bytes).formatted(.byteCount(style: .file, spellsOutZero: false).locale(.interface)).replacing("kB", with: "KB") }

    /// 「8 秒」「3 分 05 秒」「2 小时 10 分」。
    static func elapsed(_ interval: TimeInterval) -> String {
        let seconds = Int(min(max(0, interval), 360_000))
        return switch seconds {
        case ..<60: String(localized: "\(seconds) 秒")
        case ..<3_600: String(format: String(localized: "%d 分 %02d 秒"), seconds / 60, seconds % 60)
        default: String(localized: "\(seconds / 3_600) 小时 \(seconds % 3_600 / 60) 分")
        }
    }

    /// 和那台 Mac 之间走的哪条路。
    static func route(_ kind: ConnectionRoute.Kind) -> String {
        switch kind {
        case .localNetwork: String(localized: "同一网络")
        case .privateNetwork: String(localized: "私有网络")
        }
    }

    /// 控制键鼠的那项授权在 27.0 和 27.3 各改过一次名，说错了人在系统设置里找不到。
    static func accessibilityPermission(on version: OperatingSystemVersion) -> String {
        switch (version.majorVersion, version.minorVersion) {
        case (...26, _): String(localized: "辅助功能")
        case (27, ..<3): String(localized: "设备控制和数据访问")
        default: String(localized: "系统与 App 保护覆盖")
        }
    }

    /// - Parameter system: 被控机报来的「Mac mini · macOS 26.4」。看不懂就按 26 说。
    static func systemVersion(ofHost system: String) -> OperatingSystemVersion {
        let match = system.firstMatch(of: /macOS (\d{1,3})(?!\d)(?:\.(\d{1,3})(?!\d))?/)
        return OperatingSystemVersion(majorVersion: match.flatMap { Int($0.1) } ?? 26, minorVersion: match?.2.flatMap { Int($0) } ?? 0, patchVersion: 0)
    }

    /// 在那台 Mac 上怎么把授权给好，才能从这边控制它。
    static func howToAllowControl(onHost system: String, controlsOnlyChosenApps: Bool) -> String {
        let version = systemVersion(ofHost: system), name = accessibilityPermission(on: version)
        // 连着的时候给全的，那边也会读成只放行了几个，它要等没人连着了才能重新打开。
        if controlsOnlyChosenApps { return String(localized: "在它的「系统设置 → 隐私与安全性 → \(name)」里移除 PeaceDeskHost（−），再加一次，这回点\(AccessibilityPermission.everyAppButton)。已经点的是它，就断开，过十几秒再连，PeaceDeskHost 会趁这时自己重新打开") }
        return version.asksWhichAppsToControl
            ? String(localized: "在它的「系统设置 → 隐私与安全性 → \(name)」里点「＋」加上 PeaceDeskHost，再点\(AccessibilityPermission.everyAppButton)，别点「选取 App」")
            : String(localized: "在它的「系统设置 → 隐私与安全性 → \(name)」里打开 PeaceDeskHost")
    }

    /// 在这台 Mac 上怎么把授权给好，系统快捷键才送得过去。
    static func howToAllowShortcuts(on version: OperatingSystemVersion, onlyChosenAppsAllowed: Bool) -> String {
        let name = accessibilityPermission(on: version)
        if onlyChosenAppsAllowed { return String(localized: "现在只放行了几个 App。在「\(name)」里移除 PeaceDesk（−），再加一次，这回点\(AccessibilityPermission.everyAppButton)。已经点的是它，就退出 PeaceDesk 再打开。") }
        return .paragraph(String(localized: "给 PeaceDesk「\(name)」授权，就能送到那边。"), whichAppsToAllow(on: version))
    }

    /// 「设置」里的开关开着，⌘Tab 却留在这台 Mac 上，是差了什么。
    static func whyShortcutsStayLocal(on version: OperatingSystemVersion, onlyChosenAppsAllowed: Bool) -> String {
        onlyChosenAppsAllowed ? String(localized: "还没生效：\(howToAllowShortcuts(on: version, onlyChosenAppsAllowed: true))")
            : .paragraph(String(localized: "还没生效：要先给 PeaceDesk「\(accessibilityPermission(on: version))」授权。"), whichAppsToAllow(on: version))
    }

    private static func whichAppsToAllow(on version: OperatingSystemVersion) -> String? {
        version.asksWhichAppsToControl ? String(localized: "加的时候点\(AccessibilityPermission.everyAppButton)，别点「选取 App」。") : nil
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

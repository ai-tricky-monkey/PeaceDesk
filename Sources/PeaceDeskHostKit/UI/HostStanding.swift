import PeaceDeskCore
import Foundation

/// 现在能不能被控制，一句话。菜单栏图标、菜单和窗口说的是同一件事，所以只在这里判断。
enum HostStanding: Equatable {
    case controlled(ActiveController)
    case stopped
    /// 没有停，却一直没监听成功。每隔几秒会自己再试。
    case notListening(reason: String)
    case offline
    case troubled(HostProblem)
    /// 控制键鼠的授权给了，但只放行了几个应用。
    case controlsOnlyChosenApps
    case unpaired
    /// 现在能连，但有件事会让它断掉。
    case limited(caveat: String)
    case ready

    /// 有人在控制时，无论出了什么事都先说这个。
    @MainActor init(_ model: HostModel) {
        if let controller = model.controller {
            self = .controlled(controller)
        } else if !model.isAccepting {
            self = .stopped
        } else if model.problems.contains(.lockFailed) {
            self = .troubled(.lockFailed)
        } else if let reason = model.listeningFailure {
            self = .notListening(reason: reason)
        } else if model.addresses.isEmpty {
            self = .offline
        } else if let problem = model.sortedProblems.first {
            self = problem == .accessibilityDenied && model.controlsOnlyChosenApps ? .controlsOnlyChosenApps : .troubled(problem)
        } else if model.devices.isEmpty {
            self = .unpaired
        } else {
            self = model.checks.lazy.compactMap(\.caveat).first.map { .limited(caveat: $0) } ?? .ready
        }
    }

    var title: String {
        switch self {
        case .controlled(let controller): "「\(controller.name.asName())」正在控制"
        case .stopped: "没人能连进来：已停止接受连接"
        case .notListening: "没人能连进来，正在自动重试"
        case .offline: "没人能连进来：没有连上网络"
        case .troubled(let problem): problem.consequence
        case .controlsOnlyChosenApps: "能看到画面，但只能控制你选的那几个 App"
        case .unpaired: "还没有配对的 Mac"
        case .limited(let caveat): "现在能连，但\(caveat)"
        case .ready: "可以连接"
        }
    }
}

extension String {
    /// 那台 Mac 自己报的名字。换行和改变文字方向的字符能伪造出别的内容，一个字上叠几万个音调符号会把排版拖死。
    func asName(upTo limit: Int = 60) -> String {
        let hidden: Set<Unicode.GeneralCategory> = [.control, .format, .lineSeparator, .paragraphSeparator]
        let name = String(String.UnicodeScalarView(unicodeScalars.lazy.filter { !hidden.contains($0.properties.generalCategory) }.prefix(200)))
        return name.count > limit ? name.prefix(limit - 1) + "…" : name
    }
}

extension ActiveController {
    func duration(at now: Date) -> String {
        let duration = now.timeIntervalSince(since)
        return (duration < 60 ? "" : "已 ") + duration.spokenDuration
    }
}

extension TimeInterval {
    /// 「不到 1 分钟」「32 分钟」「1 小时 20 分钟」「2 天 3 小时」。
    var spokenDuration: String {
        let minutes = max(0, Int(self) / 60)
        func spoken(_ large: Int, _ largeUnit: String, _ small: Int, _ smallUnit: String) -> String {
            "\(large) \(largeUnit)" + (small == 0 ? "" : " \(small) \(smallUnit)")
        }
        return switch minutes {
        case 0: "不到 1 分钟"
        case ..<60: "\(minutes) 分钟"
        case ..<1_440: spoken(minutes / 60, "小时", minutes % 60, "分钟")
        default: spoken(minutes / 1_440, "天", minutes % 1_440 / 60, "小时")
        }
    }
}

extension HostModel {
    var sortedProblems: [HostProblem] { HostProblem.byImportance.filter(problems.contains) }

    /// 会让人连不上、看不到画面的，每件一条。
    var issues: [HostCheck] { sortedProblems.map { $0.check(in: self) } + checks.filter { $0.status == .needsAttention && $0.isUrgent } }

    /// 菜单第二行和图标的悬停说的是同一句。
    var issuesNotice: String? { issues.isEmpty ? nil : "有 \(issues.count) 件事要处理" }

    /// 现在照样能连，出门前做好更放心的。
    var worthDoing: [HostCheck] { checks.filter { $0.status == .needsAttention && !$0.isUrgent } }

    /// 断开就会锁屏，锁上以后看不看得到却还没试过。不说的话，人第一次断开就可能把自己关在外面。
    var untriedLock: HostCheck? {
        guard locksWhenDisconnected, isBlankWhenLocked == nil, !problems.contains(.screenRecordingDenied) else { return nil }
        if case .running = probe { return nil }
        let title = "还没试过锁屏后能不能从外面看到"
        // 有人在控制时开始不了。可他一断开就会锁屏，这时更要说。
        return controller == nil
            ? HostCheck(title: title, status: .unknown, detail: "断开就会锁屏。现在试一遍，约两分钟，要有人在旁边。", buttons: [HostButton("锁屏试一遍…", .runProbe)])
            : HostCheck(title: title, status: .unknown, detail: "断开就会锁屏。断开以后试一遍，约两分钟，要有人在旁边。")
    }

    /// 系统弹窗在等人点的时候，再点一次没有用。
    func isBusy(with check: HostCheck) -> Bool { pictureTrial == .trying && check.buttons.contains { $0.action == .takePicture } }

    /// 首页的圆点是不是橙的，菜单栏图标带不带叹号，都看它。
    var needsAttention: Bool {
        switch HostStanding(self) {
        case .controlled: false
        case .stopped, .notListening, .offline, .troubled, .controlsOnlyChosenApps, .unpaired: true
        case .limited, .ready: !issues.isEmpty
        }
    }
}

/// 从用的人的角度说：连过来会怎样、为什么、现在能做什么。
extension HostProblem {
    /// 先是不安全，再是看不到，再是动不了，最后才是小毛病。
    static let byImportance: [HostProblem] = [.lockFailed, .screenRecordingDenied, .captureFailed, .encoderFailed, .noDisplay, .localNetworkDenied,
                                              .accessibilityDenied, .pictureRecovering, .virtualDisplayFailed, .soundFailed]

    var consequence: String {
        switch self {
        case .screenRecordingDenied: "能连上，但看不到画面：还没给录屏授权"
        case .captureFailed, .encoderFailed, .noDisplay: "能连上，但看不到画面"
        case .localNetworkDenied: "在同一个网络里连上，看不到画面"
        case .accessibilityDenied: "能看到画面，但动不了键盘和鼠标"
        case .pictureRecovering: "正在恢复画面"
        case .virtualDisplayFailed: "可以连接，但换不成那边的屏幕大小"
        case .soundFailed: "可以连接，但没有声音"
        case .lockFailed: "断开后没有锁上屏幕"
        }
    }

    @MainActor func check(in model: HostModel) -> HostCheck {
        func check(_ title: String, _ detail: String, _ buttons: HostButton?...) -> HostCheck {
            HostCheck(title: title, status: .needsAttention, detail: detail, buttons: buttons.compactMap { $0 }, isUrgent: true)
        }
        let settings = permission.map { HostButton("去打开", .requestPermission($0)) }, reopening = HostButton("重新打开", .reopen), name = permission?.settingName(on: model.systemVersion) ?? ""
        return switch self {
        case .screenRecordingDenied: check("还没给「\(name)」授权", "没有它，看不到画面，也听不到声音。打开以后，要重新打开 PeaceDeskHost 才生效。", settings, reopening)
        case .accessibilityDenied where model.controlsOnlyChosenApps:
            check("现在只能控制你选的那几个 App", "去系统设置里移除 PeaceDeskHost（−），再加一次，这回点\(AccessibilityPermission.everyAppButton)。已经点的是它，就重新打开 PeaceDeskHost。", settings, reopening)
        case .accessibilityDenied:
            check("还没给「\(name)」授权", "没有它，键盘和鼠标不起作用。" + (model.systemVersion.asksWhichAppsToControl ? "加的时候点\(AccessibilityPermission.everyAppButton)，别点「选取 App」。" : ""), settings)
        case .localNetworkDenied: check("还没给「\(name)」授权", "在同一个网络里能连上，但没有画面和声音。走私有网络不受影响。", settings)
        case .pictureRecovering: check("正在恢复画面", "画面断了，正在重新取，一般几秒就好。")
        case .captureFailed: check("取不到画面", "点「重新打开」多半就好。还不行，就重启这台 Mac。", reopening)
        case .encoderFailed: check("画面送不出去", "点「重新打开」多半就好。还不行，就重启这台 Mac。", reopening)
        case .noDisplay: check("没有可用的显示器", "接上显示器，或者把它打开。")
        case .virtualDisplayFailed: check("换不成那边的屏幕大小", "现在用的是这台 Mac 自己的屏幕。断开再连一次，会重新试。")
        case .soundFailed: check("没有声音", "画面、键盘和鼠标不受影响。断开再连一次，会重新试。")
        case .lockFailed: check("断开后没有锁上屏幕", "桌面现在可能敞着。", HostButton("现在锁屏", .lockScreen))
        }
    }

    var permission: HostPermission? {
        switch self {
        case .screenRecordingDenied: .screenRecording
        case .accessibilityDenied: .accessibility
        case .localNetworkDenied: .localNetwork
        default: nil
        }
    }
}

extension HostPermission {
    /// 系统设置里的名字。控制键鼠的那一项在 27.0 和 27.3 各改过一次名，说错了人就找不到。
    func settingName(on version: OperatingSystemVersion) -> String {
        switch self {
        case .screenRecording: "录屏与系统录音"
        case .accessibility:
            switch (version.majorVersion, version.minorVersion) {
            case (...26, _): "辅助功能"
            case (27, ..<3): "设备控制和数据访问"
            default: "系统与 App 保护覆盖"
            }
        case .localNetwork: "本地网络"
        }
    }
}

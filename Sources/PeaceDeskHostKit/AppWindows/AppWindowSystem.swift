import AppKit
import PeaceDeskCore

/// 别的应用的窗口：列出来、找到它、看各块屏在哪。系统调用全在这里，测试时整个换成假的。
///
/// 标题要有「录屏」授权才看得到，搬窗口要有「辅助功能」授权，被控端本来就要这两样。
struct AppWindowSystem: Sendable {
    /// 窗口服务器说的一个窗口。坐标都以主屏左上角为原点。
    struct Seen: Equatable, Sendable {
        var id: CGWindowID
        var process: pid_t
        var app: String
        var title = ""
        var frame: CGRect
        /// 收进程序坞的、应用隐藏了的、在别的桌面上的，都不在屏幕上。
        var isOnScreen = true
    }

    struct Screen: Codable, Equatable, Sendable {
        var id: CGDirectDisplayID
        var frame: CGRect
    }

    /// 摆在眼前的普通窗口，从前往后。
    var windows: @Sendable () -> [Seen]
    /// 不管看不看得见。没有这个窗口了是 nil。
    var window: @Sendable (CGWindowID) -> Seen?
    /// 应用没有反应、窗口不归辅助功能管，都是 nil。
    var find: @Sendable (Seen) -> (any MovableWindow)?
    /// 看不见，是因为它在别的桌面上。说不准的算不是。
    var isOnAnotherDesktop: @Sendable (CGWindowID) -> Bool
    /// 这个进程是什么时候启动的。没有这个进程了是 nil。
    var startTime: @Sendable (pid_t) -> UInt64?
    var screens: @Sendable () -> [Screen]
    /// 这块屏上放窗口的地方，菜单栏不算。AppKit 还没列出这块屏时是 nil。
    var area: @Sendable (CGDirectDisplayID) async -> CGRect?
    var isScreenLocked: @Sendable () -> Bool
    var loans = AppWindowLoans()
    var timing = BorrowedAppWindow.Timing()

    /// 这块屏上最前面的、搬得动的窗口。
    func frontWindow(on screen: CGDirectDisplayID, of process: pid_t? = nil) -> (seen: Seen, window: any MovableWindow)? {
        guard let screen = screens().first(where: { $0.id == screen }) else { return nil }
        return windows().lazy.filter { screen.frame.contains($0.frame.center) && (process == nil || $0.process == process) }
            .compactMap { seen in find(seen).map { (seen: seen, window: $0) } }.first
    }

    /// 给主控端挑的名单。锁着屏时是空的：标题里有这个人的东西，解了锁才能给人看。
    func list() async -> [AppWindow] {
        await withCheckedContinuation { answer in
            DispatchQueue.global(qos: .userInitiated).async {
                let windows = isScreenLocked() ? [] : windows()
                answer.resume(returning: AppWindow.limited(windows.map { AppWindow(id: $0.id, app: $0.app, title: $0.title, width: Int($0.frame.width), height: Int($0.frame.height)) }))
            }
        }
    }
}

extension AppWindowSystem {
    static func live(loans: AppWindowLoans, isScreenLocked: @escaping @Sendable () -> Bool) -> AppWindowSystem {
        AppWindowSystem(
            windows: { ordinaryWindows(in: CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? [], appName: ordinaryAppName) },
            window: { id in (CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]] ?? []).lazy.compactMap { Seen($0, appName: ordinaryAppName) }.first { $0.id == id } },
            find: { $0.match(in: AccessibleWindow.all(of: $0.process)) },
            isOnAnotherDesktop: Desktops.isElsewhere,
            startTime: startTime(of:),
            screens: { VirtualDisplayDesktop.live.screens().map { Screen(id: $0.id, frame: CGDisplayBounds($0.id)) } },
            area: { id in
                await MainActor.run {
                    NSScreen.screens.first { $0.cgDirectDisplayID == id }.map { screen in
                        let bounds = CGDisplayBounds(id), menuBar = screen.frame.maxY - screen.visibleFrame.maxY
                        return CGRect(x: bounds.minX, y: bounds.minY + menuBar, width: bounds.width, height: bounds.height - menuBar)
                    }
                }
            },
            isScreenLocked: isScreenLocked, loans: loans)
    }

    static func startTime(of process: pid_t) -> UInt64? {
        var info = kinfo_proc(), size = MemoryLayout<kinfo_proc>.stride, name = [CTL_KERN, KERN_PROC, KERN_PROC_PID, process]
        guard sysctl(&name, UInt32(name.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let start = info.kp_proc.p_un.__p_starttime
        return UInt64(start.tv_sec) * 1_000_000 + UInt64(start.tv_usec)
    }

    /// 浮在上面的面板、看不见的、大小不像窗口的，都不要。
    static func ordinaryWindows(in list: [[String: Any]], appName: (pid_t) -> String?) -> [Seen] {
        let windows = list.filter { $0[kCGWindowLayer as String] as? Int == 0 && $0[kCGWindowAlpha as String] as? Double ?? 1 > 0 }
            .compactMap { Seen($0, appName: appName) }.filter { (80...20_000).contains($0.frame.width) && (60...20_000).contains($0.frame.height) }
        // 窗口上弹着的对话框、气泡也各算一个：没有标题，叠在同一个应用的窗口上面。
        return windows.enumerated().filter { index, window in
            !window.title.isEmpty || !windows[(index + 1)...].contains { $0.process == window.process && $0.frame.contains(window.frame.center) }
        }.map(\.element)
    }

    /// 程序坞、控制中心这些不是普通应用，PeaceDeskHost 自己也不能搬。
    private static func ordinaryAppName(_ process: pid_t) -> String? {
        guard let app = NSRunningApplication(processIdentifier: process), app.activationPolicy == .regular, app.bundleIdentifier != Bundle.main.bundleIdentifier else { return nil }
        return app.localizedName
    }
}

/// 一个窗口在哪几个桌面上，没有公开的接口能问。哪天没有了，就都算不在别的桌面上。
enum Desktops {
    private static let connection = function("CGSMainConnectionID", as: (@Sendable @convention(c) () -> Int32).self)
    private static let ofWindows = function("CGSCopySpacesForWindows", as: (@Sendable @convention(c) (Int32, Int32, CFArray) -> Unmanaged<CFArray>?).self)
    private static let ofScreens = function("CGSCopyManagedDisplaySpaces", as: (@Sendable @convention(c) (Int32) -> Unmanaged<CFArray>?).self)

    static func function<Function>(_ name: String, as type: Function.Type) -> Function? { dlsym(UnsafeMutableRawPointer(bitPattern: -2), name).map { unsafeBitCast($0, to: type) } }

    static func isElsewhere(_ window: CGWindowID) -> Bool {
        // 7 是哪一种桌面都算，全屏的也在里面。
        guard let connection = connection?(), let its = ofWindows?(connection, 7, [window] as CFArray)?.takeRetainedValue() as? [UInt64],
              let screens = ofScreens?(connection)?.takeRetainedValue() as? [[String: Any]] else { return false }
        return isElsewhere(its, screens: screens)
    }

    /// - Parameters:
    ///   - its: 窗口在的那几个桌面。应用自己收着的窗口一个都没有。
    ///   - screens: 各块屏上的桌面。「显示器具有单独的空间」关着时只有一项。
    static func isElsewhere(_ its: [UInt64], screens: [[String: Any]]) -> Bool {
        let inSight = screens.compactMap { ($0["Current Space"] as? [String: Any])?["id64"] as? UInt64 }
        return !its.isEmpty && !inSight.isEmpty && Set(its).isDisjoint(with: inSight)
    }
}

extension AppWindowSystem.Seen {
    /// `CGWindowListCopyWindowInfo` 里的一项。应用不算普通应用时是 nil。
    init?(_ info: [String: Any], appName: (pid_t) -> String?) {
        guard let id = info[kCGWindowNumber as String] as? CGWindowID, let process = info[kCGWindowOwnerPID as String] as? pid_t,
              let bounds = info[kCGWindowBounds as String] as? NSDictionary, let frame = CGRect(dictionaryRepresentation: bounds), let app = appName(process) else { return nil }
        self.init(id: id, process: process, app: app, title: info[kCGWindowName as String] as? String ?? "", frame: frame, isOnScreen: info[kCGWindowIsOnscreen as String] as? Bool ?? false)
    }

    /// 辅助功能给的窗口里哪一个是它：先按编号，系统不说编号的才按位置和大小，一样的再看标题。
    func match<Window: MovableWindow>(in windows: [Window]) -> Window? {
        if let same = windows.first(where: { $0.id == id }) { return same }
        let alike = windows.filter { window in
            guard window.id == nil, let other = window.frame else { return false }
            return abs(other.minX - frame.minX) <= 2 && abs(other.minY - frame.minY) <= 2 && abs(other.width - frame.width) <= 2 && abs(other.height - frame.height) <= 2
        }
        return alike.count > 1 ? alike.first { $0.title == title } : alike.first
    }
}

@preconcurrency import ApplicationServices

/// 一个能搬的窗口。应用没有反应时，问什么都没有答复，叫它挪也不动：挪没挪成，只看 `frame`。
protocol MovableWindow: Sendable {
    /// 系统不肯说时是 nil。
    var id: CGWindowID? { get }
    var title: String? { get }
    /// 以主屏左上角为原点。
    var frame: CGRect? { get }
    var isFullScreen: Bool { get }
    var canResize: Bool { get }
    /// 没有关掉，只是看不见：收进了程序坞，应用隐藏了，或者正在全屏。应用没有反应时是 nil。
    var isPutAway: Bool? { get }
    func move(to origin: CGPoint)
    func resize(to size: CGSize)
    /// 收着的、隐藏了的也放出来。键盘归谁不变。
    func reveal()
    /// 排到最前面，键盘也归它。
    func focus()
    /// 要做一会儿动画，做完才搬得动。
    func leaveFullScreen()
}

/// 辅助功能给的窗口。要「辅助功能」授权，不要在主线程上用。
struct AccessibleWindow: MovableWindow {
    /// 问一句最多等这么久，秒。系统默认等六秒，一个应用卡住，后面的事就都耽误了。
    private static let patience: Float = 0.25
    /// 没有公开的接口能说出一个界面元素是几号窗口。哪天没有了，就按位置和标题去认。
    private static let askForID = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_AXUIElementGetWindow").map {
        unsafeBitCast($0, to: (@Sendable @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError).self)
    }

    private let raw: AXUIElement
    private let app: AXUIElement

    /// 一个应用现在的窗口，收进程序坞的也在里面。
    static func all(of process: pid_t) -> [AccessibleWindow] {
        let app = AXUIElementCreateApplication(process)
        AXUIElementSetMessagingTimeout(app, patience)
        return (read(kAXWindowsAttribute, of: app) as? [AXUIElement] ?? []).map { window in
            AXUIElementSetMessagingTimeout(window, patience)
            return AccessibleWindow(raw: window, app: app)
        }
    }

    var id: CGWindowID? {
        var id: CGWindowID = 0
        return Self.askForID?(raw, &id) == .success && id != 0 ? id : nil
    }

    var title: String? { Self.read(kAXTitleAttribute, of: raw) as? String }

    var frame: CGRect? {
        var origin = CGPoint.zero, size = CGSize.zero
        guard let place = value(kAXPositionAttribute), AXValueGetValue(place, .cgPoint, &origin), let extent = value(kAXSizeAttribute), AXValueGetValue(extent, .cgSize, &size) else { return nil }
        return CGRect(origin: origin, size: size)
    }

    var isFullScreen: Bool { Self.read("AXFullScreen", of: raw) as? Bool ?? false }

    var canResize: Bool {
        var canResize = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(raw, kAXSizeAttribute as CFString, &canResize) == .success && canResize.boolValue
    }

    var isPutAway: Bool? {
        var isMinimized: CFTypeRef?
        switch AXUIElementCopyAttributeValue(raw, kAXMinimizedAttribute as CFString, &isMinimized) {
        case .success, .noValue, .attributeUnsupported: return isMinimized as? Bool == true || isFullScreen || Self.read(kAXHiddenAttribute, of: app) as? Bool == true
        case .invalidUIElement: return false
        default: return nil
        }
    }

    func move(to origin: CGPoint) {
        var origin = origin
        if let value = AXValueCreate(.cgPoint, &origin) { AXUIElementSetAttributeValue(raw, kAXPositionAttribute as CFString, value) }
    }

    func resize(to size: CGSize) {
        var size = size
        if let value = AXValueCreate(.cgSize, &size) { AXUIElementSetAttributeValue(raw, kAXSizeAttribute as CFString, value) }
    }

    func reveal() {
        AXUIElementSetAttributeValue(app, kAXHiddenAttribute as CFString, kCFBooleanFalse)
        AXUIElementSetAttributeValue(raw, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
    }

    func focus() {
        // 人可能刚点开了它的菜单，再排到前面一次，菜单就收起来了。
        if Self.read(kAXFrontmostAttribute, of: app) as? Bool == true, Self.read(kAXMainAttribute, of: raw) as? Bool == true { return }
        AXUIElementSetAttributeValue(raw, kAXMainAttribute as CFString, kCFBooleanTrue)
        AXUIElementPerformAction(raw, kAXRaiseAction as CFString)
        AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
    }

    func leaveFullScreen() { AXUIElementSetAttributeValue(raw, "AXFullScreen" as CFString, kCFBooleanFalse) }

    private func value(_ attribute: String) -> AXValue? {
        guard let value = Self.read(attribute, of: raw), CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        return (value as! AXValue)
    }

    private static func read(_ attribute: String, of element: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success ? value : nil
    }
}

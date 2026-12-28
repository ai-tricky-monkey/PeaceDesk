import AppKit
import PeaceDeskCore

/// 每块屏上的黑窗口。进程的激活策略要是 `.accessory`，`.prohibited` 的不许有窗口。
///
/// 不藏光标：采集那边靠它藏没藏判断要不要画。
@MainActor final class ScreenCoverWindows {
    /// 屏幕和窗口的显示，测试时换掉，什么都不会露出来。
    struct System {
        var screens: @MainActor () -> [NSRect] = { NSScreen.screens.map(\.frame) }
        var present: @MainActor (NSWindow) -> Void = { $0.orderFrontRegardless() }
        var isPresented: @MainActor (NSWindow) -> Bool = { $0.isVisible }
        var dismiss: @MainActor (NSWindow) -> Void = {
            $0.orderOut(nil)
            $0.close()
        }
    }

    private final class Black: NSWindow {
        override func constrainFrameRect(_ frame: NSRect, to screen: NSScreen?) -> NSRect { frame }
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }

    private struct Cover {
        let screen: NSRect
        let front: NSWindow
        let behind: NSWindow
        let note: ScreenCoverNote
        var windows: [NSWindow] { [front, behind] }
    }

    private let system: System
    private var covers: [Cover] = []
    /// 先几乎看不见。不用 0，怕系统把全透明的窗口从名单里漏掉，那样就没法从画面里去掉它们。
    private var alpha = 0.001

    init(system: System = System()) { self.system = system }

    /// 开始时、屏幕增减时、每隔一会儿各调一次。先盖新的，再拆不要的。
    ///
    /// - Parameter minute: 每过一分钟加一，字跟着挪地方。
    /// - Returns: 换过窗口就返回现在用的全部编号，没换过返回 nil。
    func refresh(minute: Int) -> [CGWindowID]? {
        let screens = system.screens(), top = Int(CGShieldingWindowLevel()), before = covers.map(\.front)
        for screen in screens where !isCovered(screen) {
            // 锁屏的动画会把所有窗口缩小一成左右，后面垫一块四边各多一成半的，免得露边。
            let larger = screen.insetBy(dx: -(screen.width * 0.15).rounded(), dy: -(screen.height * 0.15).rounded()), note = ScreenCoverNote()
            covers.insert(Cover(screen: screen, front: makeWindow(screen, level: top, showing: note), behind: makeWindow(larger, level: top - 1), note: note), at: 0)
        }
        var kept: [Cover] = []
        for cover in covers {
            if screens.contains(cover.screen), !kept.contains(where: { $0.screen == cover.screen }) { kept.append(cover) } else { cover.windows.forEach(system.dismiss) }
        }
        covers = kept
        for cover in covers { cover.note.move(minute: minute) }
        return before == covers.map(\.front) ? nil : covers.flatMap(\.windows).map { CGWindowID($0.windowNumber) }
    }

    /// 黑下来。返回是不是每块屏都盖着。
    func show() -> Bool {
        // 系统只把透明度正好是 1 的窗口算作遮挡。用 1 的话底下的应用会停止绘制，远程的画面也就停了。
        alpha = 0.9999
        for window in covers.flatMap(\.windows) { window.alphaValue = alpha }
        let screens = system.screens()
        return !screens.isEmpty && screens.allSatisfy(isCovered)
    }

    private func isCovered(_ screen: NSRect) -> Bool { covers.contains { $0.screen == screen && $0.windows.allSatisfy(system.isPresented) } }

    private func makeWindow(_ frame: NSRect, level: Int, showing note: NSView? = nil) -> NSWindow {
        let window = Black(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.level = NSWindow.Level(rawValue: level)
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        window.backgroundColor = .black
        window.isOpaque = false
        window.hasShadow = false
        window.animationBehavior = .none
        window.canHide = false
        window.hidesOnDeactivate = false
        // 远程的点击要穿得过去。
        window.ignoresMouseEvents = true
        window.alphaValue = alpha
        if let note { window.contentView?.addSubview(note) }
        window.setFrame(frame, display: true)
        system.present(window)
        return window
    }
}

/// 黑幕上的字：告诉坐在前面的人这是怎么了、怎么收回。只占字那么大：铺满整块屏来画的话，6K 屏上光这一层就要近百兆内存。
final class ScreenCoverNote: NSView {
    private static let text = {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineSpacing = 6
        return NSAttributedString(string: String(localized: "这台 Mac 正在被远程使用。\n连按 3 次 Esc，或快速点 3 下鼠标，可以收回；收回后会锁屏。"), attributes: [
            .font: NSFont.systemFont(ofSize: 15), .foregroundColor: NSColor(white: 0.4, alpha: 1), .paragraphStyle: paragraph
        ])
    }()
    private static let places = [(0, 0), (10, 4), (4, 10), (-6, 8), (-10, 0), (-6, -8), (4, -10), (10, -4)]

    init() { super.init(frame: NSRect(origin: .zero, size: Self.text.size()).integral) }
    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) { Self.text.draw(in: bounds) }

    /// 放在屏幕中间偏下，每分钟挪几个点：一直停在一处会烧屏。
    func move(minute: Int) {
        guard let area = superview?.bounds else { return }
        let place = Self.places[minute % Self.places.count]
        setFrameOrigin(NSPoint(x: ((area.width - frame.width) / 2).rounded() + CGFloat(place.0), y: (area.height * 0.36 - frame.height / 2).rounded() + CGFloat(place.1)))
    }
}

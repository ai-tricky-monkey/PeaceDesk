import AppKit
import PeaceDeskCore
import Observation

/// 菜单栏上的图标和它的菜单。
@MainActor public final class HostStatusItem {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let menu: HostMenu

    public init(model: HostModel, openWindow: @escaping (HostPage) -> Void) {
        menu = HostMenu(model: model, openWindow: openWindow)
        item.menu = menu.menu
        if let button = item.button { HostStatusIcon.follow(model, on: button) }
    }
}

/// 三种样子要一眼分得出：空心是没人连接，实心加红点是正在被控制，斜线或叹号是连不上或有事要处理。
@MainActor enum HostStatusIcon {
    /// 状态一变就换图标，不等菜单打开。
    static func follow(_ model: HostModel, on button: NSButton) {
        withObservationTracking {
            show(model, on: button)
        } onChange: { [weak model, weak button] in
            // 这时值还没变，下一轮再读。
            Task { @MainActor in if let model, let button { follow(model, on: button) } }
        }
    }

    static func show(_ model: HostModel, on button: NSButton) {
        let standing = HostStanding(model)
        button.image = image(for: standing, needsAttention: model.needsAttention)
        button.imagePosition = .imageOnly
        button.toolTip = String(localized: "PeaceDeskHost：\([standing.title, model.issuesNotice].compactMap(\.self).joined(separator: " · "))")
        button.setAccessibilityLabel(button.toolTip)
    }

    private static func image(for standing: HostStanding, needsAttention: Bool) -> NSImage {
        let image = NSImage(size: NSSize(width: 22, height: 18), flipped: false) { _ in
            switch standing {
            case .controlled:
                drawDisplay(isFilled: true)
                erase(NSBezierPath(ovalIn: NSRect(x: 12.5, y: 8.5, width: 9.5, height: 9.5)))
                NSColor.systemRed.setFill()
                NSBezierPath(ovalIn: NSRect(x: 14, y: 10, width: 6.5, height: 6.5)).fill()
            case .stopped:
                drawDisplay(isFilled: false)
                let slash = NSBezierPath()
                slash.move(to: NSPoint(x: 3, y: 16.5))
                slash.line(to: NSPoint(x: 19, y: 1.5))
                slash.lineCapStyle = .round
                slash.lineWidth = 4.5
                erase(slash, strokes: true)
                slash.lineWidth = 1.5
                slash.stroke()
            case .notListening, .offline, .troubled, .controlsOnlyChosenApps, .unpaired, .limited, .ready:
                drawDisplay(isFilled: false)
                guard needsAttention else { break }
                NSBezierPath(roundedRect: NSRect(x: 10.1, y: 9.6, width: 1.8, height: 4.4), xRadius: 0.9, yRadius: 0.9).fill()
                NSBezierPath(ovalIn: NSRect(x: 10, y: 6.7, width: 2, height: 2)).fill()
            }
            return true
        }
        // 菜单栏会把模板图染成黑白，红点就没了。不用模板时自己按当前深浅色取色，所以每次都要重画。
        if case .controlled = standing { image.cacheMode = .never } else { image.isTemplate = true }
        return image
    }

    private static func drawDisplay(isFilled: Bool) {
        // 文字颜色带一点透明，几笔叠在一起会深浅不一。
        NSColor.labelColor.withAlphaComponent(1).set()
        let screen = NSBezierPath(roundedRect: NSRect(x: 2.75, y: 4.75, width: 16.5, height: 11), xRadius: 2.25, yRadius: 2.25)
        screen.lineWidth = 1.5
        screen.stroke()
        if isFilled { screen.fill() }
        NSBezierPath(rect: NSRect(x: 9.5, y: 2.5, width: 3, height: 2)).fill()
        NSBezierPath(roundedRect: NSRect(x: 7, y: 1.5, width: 8, height: 1.5), xRadius: 0.75, yRadius: 0.75).fill()
    }

    private static func erase(_ path: NSBezierPath, strokes: Bool = false) {
        NSGraphicsContext.current?.compositingOperation = .clear
        if strokes { path.stroke() } else { path.fill() }
        NSGraphicsContext.current?.compositingOperation = .sourceOver
    }
}

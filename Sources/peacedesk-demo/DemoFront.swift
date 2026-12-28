#if DEBUG
import AppKit
import PeaceDeskCore
@testable import PeaceDeskHostKit
import PeaceDeskLink
import Synchronization

// 站在演示 Mac 前面看到的样子。那个进程没有界面，画好了送过来，由这边开一个小窗口给人看。

/// 站在它前面看到什么。
struct DemoFront: Codable {
    /// 遮着、熄着的时候没有画面。
    var picture: Data?
    var isCovered = false, isAsleep = false
}

/// 演示 Mac 自己的那块显示器。
///
/// 什么时候遮、什么时候撤，全是产品自己的：`ScreenCoverKeeper`，和小进程里的 `ScreenCoverHelperSession`。这里只把黑窗口、挡键鼠和锁屏换成假的。
final class DemoMonitor: @unchecked Sendable {
    private let desktop: DemoDesktop, painter: DemoPainter
    private let tell: @Sendable (DemoFront) -> Void

    // 只在桌面的队列上用
    private var isCovered = false
    private var takeBack: (@Sendable () -> Void)?
    private var timer: DispatchSourceTimer?
    private var told: (version: Int, isCovered: Bool)?

    init(desktop: DemoDesktop, tell: @escaping @Sendable (DemoFront) -> Void) { (self.desktop, self.tell, painter) = (desktop, tell, DemoPainter(desktop: desktop)) }

    /// 每次开机都是新的，上一次遮着的也就没有了。
    func makeCoverKeeper() -> ScreenCoverKeeper {
        cover(false)
        let machine = desktop.machine, isLocked: @Sendable () -> Bool = { machine.now.screen != .unlocked }
        let lock: @Sendable () async -> Bool = {
            machine.setScreen(.locked)
            return true
        }
        return ScreenCoverKeeper(system: .init(
            readPasswordSetting: { .immediately },
            launchHelper: { [self] onEvent in
                let isPlaced = Atomic(false)
                let helper = ScreenCoverHelperSession(system: .init(
                    onMain: { work in DispatchQueue.main.async { work() } },
                    placeWindows: { isPlaced.exchange(true, ordering: .relaxed) ? nil : [1] },
                    showWindows: { [self] in
                        cover(true)
                        return true
                    },
                    prepareInputBlock: { [self] takeBack in
                        desktop.queue.async { self.takeBack = takeBack }
                        return true
                    },
                    blockInput: { _ in }, isInputBlocked: { true }, lockScreen: lock, isScreenLocked: isLocked, isLockScreenDrawn: isLocked, limitLife: { _ in },
                    reply: { onEvent(.reply($0)) }, killHost: {},
                    exit: { [self] in
                        cover(false)
                        onEvent(.exited)
                    }))
                return ScreenCoverChild(send: { helper.handle($0) }, kill: { [self] in cover(false) })
            },
            exclude: { $1(true) }, suppressLocalKeyboard: { _ in }, lockScreen: lock, isScreenLocked: isLocked,
            confirmedAt: { [desktop] in desktop.confirmedAt.load(ordering: .relaxed) }))
    }

    private func cover(_ isCovered: Bool) {
        desktop.queue.async { [self] in
            self.isCovered = isCovered
            if !isCovered { takeBack = nil }
        }
    }

    /// 坐在它前面的人比划着要收回。
    func personTakesBack() { desktop.queue.async { [self] in takeBack?() } }

    /// 有人开着小窗口才画。变了才送，一秒最多四张。
    func watch(_ isWatched: Bool) {
        desktop.queue.async { [self] in
            timer?.cancel()
            (timer, told) = (nil, nil)
            guard isWatched else { return }
            let timer = DispatchSource.makeTimerSource(queue: desktop.queue)
            timer.schedule(deadline: .now(), repeating: 0.25, leeway: .milliseconds(50))
            timer.setEventHandler { [weak self] in self?.look() }
            timer.activate()
            self.timer = timer
        }
    }

    private func look() {
        desktop.look()
        guard let screen = desktop.screen(DemoHost.builtIn.id) else { return }
        let version = desktop.version(of: screen.id), isAsleep = desktop.machine.now.isDisplayAsleep, isDark = isCovered || isAsleep
        guard told?.version != version || told?.isCovered != isCovered || !isDark && desktop.isMoving(on: screen) else { return }
        told = (version, isCovered)
        let picture = isDark ? nil : painter.image(of: screen, pixels: CGSize(width: 1_440, height: 900))
        tell(DemoFront(picture: picture.flatMap { NSBitmapImageRep(cgImage: $0).representation(using: .jpeg, properties: [.compressionFactor: 0.7]) }, isCovered: isCovered, isAsleep: isAsleep))
    }
}

/// 小窗口。遮着的时候也和真的一样，在这里连按 3 次 Esc、快点 3 下就收回。
@MainActor final class DemoFrontWindow: NSWindowController, NSWindowDelegate {
    let picture = DemoFrontView(frame: NSRect(x: 0, y: 0, width: 720, height: 450))
    private let send: (DemoCommand) -> Void

    init(send: @escaping (DemoCommand) -> Void) {
        self.send = send
        let window = NSWindow(contentRect: picture.frame, styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: true)
        window.title = String(localized: "演示 Mac 的屏幕（站在它前面看到的）")
        window.contentView = picture
        window.contentAspectRatio = picture.frame.size
        window.contentMinSize = NSSize(width: 560, height: 350)
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.tabbingMode = .disallowed
        super.init(window: window)
        window.delegate = self
        picture.onTakeBack = { send(.takeBackScreen) }
        // 放在右下角，不挡着远程窗口。
        if let area = NSScreen.main?.visibleFrame { window.setFrameOrigin(NSPoint(x: area.maxX - window.frame.width - 24, y: area.minY + 24)) }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func showWindow(_ sender: Any?) {
        send(.watchFront)
        super.showWindow(sender)
    }

    func windowDidDeminiaturize(_ notification: Notification) { send(.watchFront) }
    func windowDidMiniaturize(_ notification: Notification) { send(.leaveFront) }
    func windowWillClose(_ notification: Notification) { send(.leaveFront) }
}

final class DemoFrontView: NSView {
    var onTakeBack: () -> Void = {}
    /// 那行字每分钟挪几个点。出图时停在原处。
    var minute = { Int(LinkClock.now() / 60_000_000) }
    private(set) var front = DemoFront()
    private var image: NSImage?
    private let note = ScreenCoverNote()
    private var filter = LocalInputFilter()

    override init(frame: NSRect) {
        super.init(frame: frame)
        addSubview(note)
        note.isHidden = true
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func show(_ front: DemoFront) {
        if front.isCovered != self.front.isCovered { filter = LocalInputFilter() }
        self.front = front
        image = front.picture.flatMap(NSImage.init(data:))
        note.isHidden = !front.isCovered
        (needsLayout, needsDisplay) = (true, true)
    }

    override func layout() {
        super.layout()
        note.move(minute: minute())
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.setFill()
        bounds.fill()
        image?.draw(in: bounds)
        guard front.isAsleep, !front.isCovered else { return }
        let text = NSAttributedString(string: String(localized: "屏幕没亮"), attributes: [.font: NSFont.systemFont(ofSize: 15), .foregroundColor: NSColor(white: 0.4, alpha: 1)]), size = text.size()
        text.draw(at: NSPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2))
    }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func keyDown(with event: NSEvent) { judge(.keyDown(Int64(event.keyCode), isRepeat: event.isARepeat)) }
    override func mouseDown(with event: NSEvent) { judge(.buttonDown(0)) }

    private func judge(_ event: LocalInputFilter.Event) {
        if front.isCovered, filter.judge(event, at: LinkClock.now()) == .takeBack { onTakeBack() }
    }
}
#endif

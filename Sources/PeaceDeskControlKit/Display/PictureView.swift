import AppKit
import PeaceDeskMedia
import QuartzCore

/// 远程画面。等比放进视图，四周留黑；只管显示，不接键鼠事件。
public final class PictureView: NSView, Sendable {
    private let metalLayer: CAMetalLayer
    private nonisolated let presenter: PicturePresenter

    /// 整块画面在视图里占哪里，左上角原点。没有画面时是空的，放大着看时伸到视图外面。
    public private(set) var pictureRect = CGRect.zero {
        didSet { if pictureRect != oldValue { onPictureRectChange?(pictureRect) } }
    }
    public var onPictureRectChange: ((CGRect) -> Void)?
    /// 最新一张有多少像素。没有画面时是 nil。
    private(set) var pictureSize: CGSize? {
        didSet { if pictureSize != oldValue { onPictureSizeChange?(pictureSize) } }
    }
    var onPictureSizeChange: ((CGSize?) -> Void)?
    /// 最新收到的一张。画面停住时一直是它。
    var latestPicture: ReceivedPicture? { presenter.picture }
    /// 放大着看。只在这台 Mac 上，那边不知道。
    private(set) var zoom = PictureZoom() { didSet { if zoom != oldValue { redraw() } } }

    /// - Parameter onPresented: 一张新画面真正显示出来时调用，在系统的线程上。`presentedAt` 是本机时钟，微秒。
    public convenience init(onPresented: @escaping @Sendable (_ picture: ReceivedPicture, _ presentedAt: UInt64) -> Void = { _, _ in }) throws {
        try self.init(layer: CAMetalLayer(), onPresented: onPresented)
    }

    init(layer: CAMetalLayer, onPresented: @escaping @Sendable (ReceivedPicture, UInt64) -> Void) throws {
        metalLayer = layer
        presenter = try PicturePresenter(layer: layer, onPresented: onPresented)
        super.init(frame: .zero)
        // 正在拖动窗口边缘时，旧画面先等比顶着，露出来的地方是黑的。
        layer.backgroundColor = CGColor(gray: 0, alpha: 1)
        layerContentsPlacement = .scaleProportionallyToFit
        layerContentsRedrawPolicy = .never
        wantsLayer = true
        for name in [NSWindow.didChangeOcclusionStateNotification, NSWindow.didChangeScreenNotification, NSApplication.didChangeScreenParametersNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(windowChanged), name: name, object: nil)
        }
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(windowChanged), name: NSWorkspace.screensDidWakeNotification, object: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// 任何线程都能调，不会等屏幕。
    public nonisolated func show(_ picture: ReceivedPicture) {
        if presenter.replacePicture(picture) { Task { @MainActor in pictureChanged() } }
    }

    public func clear() {
        _ = presenter.replacePicture(nil)
        pictureChanged()
    }

    public override func makeBackingLayer() -> CALayer { metalLayer }
    public override var isOpaque: Bool { true }
    public override var isFlipped: Bool { true }
    public override func hitTest(_ point: NSPoint) -> NSView? { nil }

    public override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        redraw()
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        redraw()
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        redraw()
    }

    public override func viewDidHide() {
        super.viewDidHide()
        redraw()
    }

    public override func viewDidUnhide() {
        super.viewDidUnhide()
        redraw()
    }

    @objc private func windowChanged(_ notification: Notification) {
        if let other = notification.object as? NSWindow, other !== window { return }
        redraw()
    }

    /// 停住的画面不会再有新的来，窗口一有变化就得自己重画。
    private func redraw() {
        let canvas = canvas, zoom = zoom, isVisible = window?.occlusionState.contains(.visible) == true && !isHiddenOrHasHiddenAncestor
        presenter.update { ($0.canvas, $0.zoom, $0.isVisible) = (canvas, zoom, isVisible) }
        pictureChanged()
    }

    /// 视图有多少像素。
    private var canvas: CGSize {
        let scale = window?.backingScaleFactor ?? 1
        // 再大 Metal 就建不出纹理了。
        return CGSize(width: min(16_384, (bounds.width * scale).rounded()), height: min(16_384, (bounds.height * scale).rounded()))
    }

    private func pictureChanged() {
        let shape = presenter.shape, canvas = canvas
        pictureSize = shape?.size
        // 一直开着会让整块屏幕多耗电，只在有 HDR 画面时开。
        metalLayer.wantsExtendedDynamicRangeContent = shape?.color == .hdr
        let area = shape.map { zoom.placement(of: $0.size, in: canvas) } ?? .zero
        pictureRect = area.isEmpty ? .zero : area.applying(CGAffineTransform(scaleX: bounds.width / canvas.width, y: bounds.height / canvas.height))
    }

    // MARK: 放大着看

    /// 再放大这么多倍，小于 1 是缩小。`point` 底下的东西不动。
    func magnify(by factor: Double, around point: CGPoint) {
        let toPixels = toPixels, point = CGPoint(x: point.x * toPixels.width, y: point.y * toPixels.height)
        if let shape = presenter.shape { zoom.magnify(by: factor, around: point, of: shape.size, in: canvas) }
    }

    /// 改看旁边的部分，往右、往下是正数。到了画面的边就停。
    func moveVisiblePart(by offset: CGSize) {
        let toPixels = toPixels, offset = CGSize(width: offset.width * toPixels.width, height: offset.height * toPixels.height)
        if let shape = presenter.shape { zoom.move(by: offset, of: shape.size, in: canvas) }
    }

    /// 回到整块画面都看得见。
    func showWholePicture() { zoom = PictureZoom() }

    /// 视图里的一个点有几个像素。
    private var toPixels: CGSize { bounds.isEmpty ? .zero : CGSize(width: canvas.width / bounds.width, height: canvas.height / bounds.height) }
}

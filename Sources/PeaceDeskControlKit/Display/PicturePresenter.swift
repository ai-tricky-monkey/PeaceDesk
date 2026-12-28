import CoreVideo
import PeaceDeskCore
import PeaceDeskLink
import PeaceDeskMedia
import Foundation
import Metal
import QuartzCore
import Synchronization

/// 把最新一张画面送上屏幕。只留最新一张：来得比屏幕快时，中间的直接丢，不排队。
///
/// 等屏幕腾出位置最长要一秒，所以画面都在自己的队列上画，别的线程只改 `state`。
/// 图层里决定画面大小和格式的几项只在这条队列上改，位置和大小由 AppKit 在主线程改，互不相干，所以可以标成 Sendable。
final class PicturePresenter: @unchecked Sendable {
    /// 画面的尺寸和颜色。变了视图要跟着调整。
    struct Shape: Equatable {
        var size: CGSize
        var color: PictureColor
    }

    struct State {
        /// 画完也留着：停住的屏幕不会再送新画面来，窗口变化时要拿它重画。
        fileprivate(set) var picture: ReceivedPicture?
        fileprivate(set) var shape: Shape?
        /// 视图有多少像素。
        var canvas = CGSize.zero
        var zoom = PictureZoom()
        var isVisible = false
        /// `picture` 每换一次加一。
        fileprivate var version = 0
        /// 已经报告上屏的是第几张。
        fileprivate var reported = 0
        fileprivate var needsDrawing = false
        /// 已经排了一次画面，还没决定画哪一张。
        fileprivate var isScheduled = false
        fileprivate var redraws = 0

        /// 此刻该画成什么样，nil 表示不用画。还没有过画面时不用画，底色就是黑的；看不见时系统不收画面，每次都要白等一秒。
        fileprivate var target: Shape? {
            needsDrawing && version > 0 && isVisible && canvas.width >= 1 && canvas.height >= 1 ? Shape(size: canvas, color: shape?.color ?? .standard) : nil
        }
    }

    private static let maxRedraws = 3

    private let layer: CAMetalLayer
    private let onPresented: @Sendable (ReceivedPicture, UInt64) -> Void
    private let queue = DispatchQueue(label: "peacedesk.video.display", qos: .userInteractive, autoreleaseFrequency: .workItem)
    private let retryTimer: DispatchSourceTimer
    private let state = Mutex(State())

    // 只在 `queue` 上用。
    private var renderer: PictureRenderer?
    private var lateDraws = 0
    private var patience = 30

    init(layer: CAMetalLayer, onPresented: @escaping @Sendable (ReceivedPicture, UInt64) -> Void) throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw VideoError(action: String(localized: "启动 Metal"), status: kCVReturnUnsupported) }
        self.layer = layer
        self.onPresented = onPresented
        layer.device = device
        layer.pixelFormat = PictureColor.standard.textureFormat
        layer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        // 屏幕上一张、等着刷新一张。再多一张就是多一次刷新的延迟。
        layer.maximumDrawableCount = 2
        // PQ 的 100 尼特正好是桌面的白色，要和旁边的窗口一样亮。让系统压缩高光会把整个桌面一起压暗。
        layer.toneMapMode = .never
        retryTimer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        retryTimer.setEventHandler { [weak self] in self?.drawIfNeeded() }
        retryTimer.activate()
        // 系统里没有缓存时编译着色器要一两秒：不能占着主线程，也别等第一张画面来了才开始。
        queue.async { [weak self] in _ = try? self?.preparedRenderer() }
    }

    deinit { retryTimer.cancel() }

    var shape: Shape? { state.withLock { $0.shape } }
    var picture: ReceivedPicture? { state.withLock { $0.picture } }

    /// 换成另一张画面，nil 表示清空。返回尺寸或颜色变了没有。
    func replacePicture(_ picture: ReceivedPicture?) -> Bool {
        let shape = picture.map { Shape(size: PictureRenderer.visibleArea(of: $0.frame.pixels).size, color: PictureColor(of: $0.frame.pixels)) }
        return update { state in
            defer { state.shape = shape }
            state.picture = picture
            state.version += 1
            return state.shape != shape
        }
    }

    /// 改完之后画一次。看不见的时候只记着，能看见了再画。
    @discardableResult
    func update<T: Sendable>(_ change: (inout State) -> T) -> T {
        let result = state.withLock { state in
            state.needsDrawing = true
            state.redraws = 0
            return change(&state)
        }
        drawIfNeeded()
        return result
    }

    private func drawIfNeeded() {
        let isDue = state.withLock { state in
            guard state.target != nil, !state.isScheduled else { return false }
            state.isScheduled = true
            return true
        }
        if isDue { queue.async { [weak self] in self?.draw() } }
    }

    private func draw() {
        let target = state.withLock { state in
            if state.target == nil { state.isScheduled = false }
            return state.target
        }
        guard let target else { return }
        if layer.drawableSize != target.size { layer.drawableSize = target.size }
        if layer.pixelFormat != target.color.textureFormat {
            layer.pixelFormat = target.color.textureFormat
            layer.colorspace = CGColorSpace(name: target.color == .hdr ? CGColorSpace.itur_2100_PQ : CGColorSpace.sRGB)
        }
        let start = LinkClock.now(), drawable = layer.nextDrawable(), waited = LinkClock.now() - start
        let retryDelay: Int? = drawable == nil ? 100 : letsOneGo(after: waited) ? 25 : nil
        let content = state.withLock { state -> (picture: ReceivedPicture?, zoom: PictureZoom, version: Int)? in
            state.isScheduled = false
            // 等的这段时间里可能来了更新的画面，也可能换了颜色、被遮住了。
            guard retryDelay == nil, let current = state.target, current.color == target.color else { return nil }
            // 只是尺寸变了就先画上，再按新尺寸画一次：拖动窗口边缘时尺寸一直在变，等它停下来画面就卡住了。
            state.needsDrawing = current.size != target.size
            return (state.picture, state.zoom, state.version)
        }
        if let retryDelay { return retryTimer.schedule(deadline: .now() + .milliseconds(retryDelay), leeway: .milliseconds(5)) }
        defer { drawIfNeeded() }
        guard let content, let drawable else { return }
        do {
            let commands = try preparedRenderer().draw(content.picture?.frame.pixels, zoom: content.zoom, into: drawable.texture)
            drawable.addPresentedHandler { [weak self] in self?.finished(content.picture, version: content.version, at: $0.presentedTime) }
            commands.addCompletedHandler { [weak self] in if $0.error != nil { self?.redraw(content.version) } }
            // 只在命令排进 GPU 之后调用一次，没有别人在用。
            nonisolated(unsafe) let drawable = drawable
            commands.addScheduledHandler { _ in drawable.present() }
            commands.commit()
        } catch {
            redraw(content.version)
        }
    }

    /// 编译服务偶尔会中断，失败了下次画的时候再试。
    private func preparedRenderer() throws -> PictureRenderer {
        let prepared = try renderer ?? PictureRenderer(device: layer.device)
        renderer = prepared
        return prepared
    }

    /// 两张画面落进同一次刷新之后，后面每一张都得等前一张先上屏，延迟一直多出一次刷新。丢掉一张就能追回来。
    ///
    /// 丢了也没用说明画面本来就比屏幕快，下次加倍耐心，不白丢。
    private func letsOneGo(after waited: UInt64) -> Bool {
        guard waited > 2_000 else {
            (lateDraws, patience) = (0, 30)
            return false
        }
        lateDraws += 1
        guard lateDraws >= patience else { return false }
        (lateDraws, patience) = (0, patience * 2)
        return true
    }

    private func finished(_ picture: ReceivedPicture?, version: Int, at time: CFTimeInterval) {
        // 0 表示系统跳过了这一张。
        guard time > 0 else { return redraw(version) }
        let isNew = state.withLock { state in
            defer { state.reported = max(state.reported, version) }
            return version > state.reported
        }
        if isNew, let picture { onPresented(picture, UInt64(time * 1_000_000)) }
    }

    /// 没显示出来的如果还是最新一张，过一会儿再画。几次都不行就等下一次变化，免得屏幕关着时一直空画。
    private func redraw(_ version: Int) {
        let isDue = state.withLock { state in
            guard version == state.version, !state.needsDrawing, state.redraws < Self.maxRedraws else { return false }
            state.redraws += 1
            state.needsDrawing = true
            return true
        }
        if isDue { retryTimer.schedule(deadline: .now() + .milliseconds(100), leeway: .milliseconds(5)) }
    }
}

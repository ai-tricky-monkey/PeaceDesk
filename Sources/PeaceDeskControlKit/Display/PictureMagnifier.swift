import AppKit
import PeaceDeskMedia
import Observation

/// 放大画面看小字：按住 ⌃⌥⌘ 滚动，小窗里双指捏合。放大以后鼠标靠近边缘，看到的部分慢慢挪过去。
///
/// 只在这台 Mac 上放大，那边不知道。
@MainActor @Observable final class PictureMagnifier {
    /// 菜单里点一下放大多少，点两下正好一倍。
    private static let menuStep = 2.0.squareRoot()

    private(set) var isMagnified = false
    /// 放大着的整块画面占哪里，左上角原点，多半伸到了窗口外面。没放大是 nil。
    var magnifiedPicture: CGRect? { isMagnified ? picture.pictureRect : nil }
    /// 画面在鼠标底下挪了，它指着的已经是别的地方。参数是鼠标在窗口的哪里。
    @ObservationIgnored var onMove: (NSPoint) -> Void = { _ in }

    @ObservationIgnored private let picture: PictureView
    @ObservationIgnored private let tip: PassingTip
    /// 眼下这一次滑动归这里管。
    @ObservationIgnored private var ownsScroll = false
    /// 还差多少没放大到，取过对数。鼠标滚轮一格一格来，慢慢补上才不会跳。
    @ObservationIgnored private var owed = 0.0
    /// 补的时候不动的那一点，窗口坐标。
    @ObservationIgnored private var anchor = NSPoint.zero
    /// 鼠标在窗口的哪里。不在画面上是 nil。
    @ObservationIgnored private var pointer: NSPoint?
    /// 已经往边上挪了多久。nil 是没在挪。
    @ObservationIgnored private var pushing: TimeInterval?
    /// 都放大到了、挪到头了就是 nil。
    @ObservationIgnored private(set) var timer: Timer?
    @ObservationIgnored private var steppedAt: TimeInterval = 0

    /// - Parameter stage: 放大到几倍，写在它的右下角。
    init(picture: PictureView, stage: NSView) {
        self.picture = picture
        tip = PassingTip(on: stage, at: .bottomTrailing, symbol: "plus.magnifyingglass") { _ in .seconds(1) }
    }

    // MARK: 放大、缩小

    func enlarge() { magnifySmoothly(by: Self.menuStep, around: middle) }
    func shrink() { magnifySmoothly(by: 1 / Self.menuStep, around: middle) }

    /// 回到整块画面都看得见。
    func showWhole() {
        forget()
        if let pointer { onMove(pointer) }
        say()
    }

    /// 换了一块屏、断了线：放大着的不是原来那一处了。自己回去的，不用说。
    func forget() {
        (owed, pushing) = (0, nil)
        picture.showWholePicture()
        isMagnified = false
    }

    /// 按着 ⌃⌥⌘ 滚动。返回 true 就是收下了，不能再送给那台 Mac。
    ///
    /// 一次滑动从头到尾只归一边：先松开了按键，剩下的那一段和惯性也不能滚到那边去。
    func takes(_ event: NSEvent, isHoldingPrefix: Bool) -> Bool {
        guard event.momentumPhase.isEmpty else { return ownsScroll }
        // 没有阶段的是滚轮，每一格都是新的一次。滑到一半才按下的也算。
        let isStart = event.phase.isEmpty || !event.phase.isDisjoint(with: [.mayBegin, .began])
        if isStart || isHoldingPrefix { ownsScroll = isHoldingPrefix }
        // 手指、滚轮往上是放大，和「自然滚动」开没开无关。
        let up = event.isDirectionInvertedFromDevice ? -event.scrollingDeltaY : event.scrollingDeltaY
        guard ownsScroll, isHoldingPrefix, up != 0 else { return ownsScroll }
        if event.hasPreciseScrollingDeltas {
            magnify(by: exp(up * 0.005), around: event.locationInWindow)
        } else {
            // 滚得慢时系统报的一格不到 1，滚得快时能到十几。
            magnifySmoothly(by: exp(min(3, max(1, abs(up))) * (up > 0 ? 0.1 : -0.1)), around: event.locationInWindow)
        }
        return true
    }

    /// 双指捏合。
    func pinch(_ event: NSEvent) {
        if event.magnification != 0 { magnify(by: max(0.1, 1 + event.magnification), around: event.locationInWindow) }
    }

    /// - Parameter place: 窗口里的这一点底下的东西不动。
    private func magnify(by factor: Double, around place: NSPoint) {
        guard !picture.pictureRect.isEmpty else { return }
        picture.magnify(by: factor, around: picture.convert(place, from: nil))
        if isMagnified != (picture.zoom.scale > 1) { isMagnified.toggle() }
        // 正对着边上的一个字放大，鼠标没动就不要把它挪走。
        pushing = nil
        if let pointer { onMove(pointer) }
        say()
    }

    private func magnifySmoothly(by factor: Double, around place: NSPoint) {
        owed += log(factor)
        anchor = place
        run()
    }

    private var middle: NSPoint { picture.convert(NSPoint(x: picture.bounds.midX, y: picture.bounds.midY), to: nil) }

    private func say() {
        if !picture.pictureRect.isEmpty { tip.say(picture.zoom.scale.formatted(.percent.precision(.fractionLength(0)))) }
    }

    // MARK: 往边上挪

    /// 鼠标在画面上动了，或者按着键拖到了外面。参数是窗口坐标。
    func pointerMoved(to place: NSPoint) {
        pointer = place
        guard isMagnified, push(at: place) != .zero else { return pushing = nil }
        pushing = pushing ?? 0
        run()
    }

    func pointerLeft() { (pointer, pushing) = (nil, nil) }

    /// 鼠标离边有多近，每个方向 -1...1。往左、往上是负的，0 是还远。
    private func push(at place: NSPoint) -> CGVector {
        let point = picture.convert(place, from: nil), size = picture.bounds.size
        func nearness(_ position: CGFloat, _ length: CGFloat) -> CGFloat {
            let band = max(1, min(48, length / 6))
            return position < band ? max(-1, position / band - 1) : min(1, max(0, (position - length) / band + 1))
        }
        return CGVector(dx: nearness(point.x, size.width), dy: nearness(point.y, size.height))
    }

    // MARK: 一小步一小步

    private func run() {
        guard timer == nil else { return }
        steppedAt = ProcessInfo.processInfo.systemUptime
        // 只放进平常的模式：开着菜单时主线程在别的模式里，画面停在那里等。
        let timer = Timer(timeInterval: 1 / 120, repeats: true) { [weak self] timer in
            guard let self else { return timer.invalidate() }
            MainActor.assumeIsolated {
                let now = ProcessInfo.processInfo.systemUptime
                // 主线程卡过一下，也不一次补上，画面会跳。
                self.step(min(0.05, now - self.steppedAt))
                self.steppedAt = now
            }
        }
        RunLoop.main.add(timer, forMode: .default)
        self.timer = timer
    }

    /// 又过了这么久：该放大的放大一点，该挪的挪一点。
    func step(_ seconds: TimeInterval) {
        if owed != 0 {
            let part = abs(owed) < 0.001 ? owed : owed * (1 - exp(-seconds / 0.05))
            owed -= part
            magnify(by: exp(part), around: anchor)
        } else if let pointer, let pushing {
            keepPushing(for: pushing + seconds, seconds, at: pointer)
        }
        if owed == 0, pushing == nil {
            timer?.invalidate()
            timer = nil
        }
    }

    /// - Parameter elapsed: 从鼠标碰到边算起。
    private func keepPushing(for elapsed: TimeInterval, _ seconds: TimeInterval, at pointer: NSPoint) {
        let push = push(at: pointer), size = picture.bounds.size, zoom = picture.zoom, rect = picture.pictureRect
        // 顶到边时一秒挪过一个窗口，离边越远越慢。头 0.3 秒慢慢快起来：鼠标只是路过的话，挪不了多少。
        let time = seconds * min(1, elapsed / 0.3)
        picture.moveVisiblePart(by: CGSize(width: push.dx * abs(push.dx) * size.width * time, height: push.dy * abs(push.dy) * size.height * time))
        // 到头了。
        pushing = picture.zoom == zoom ? nil : elapsed
        if picture.pictureRect != rect { onMove(pointer) }
    }
}

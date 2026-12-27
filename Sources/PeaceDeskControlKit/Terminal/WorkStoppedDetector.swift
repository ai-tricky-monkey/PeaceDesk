import Synchronization

/// 远程终端里的活忙了一阵，又停下来了：跑完了，或者在等人回话。
///
/// 只知道什么时候来了多少字节、人什么时候敲过键，不看写的是什么。最容易弄混的是 tmux 的状态栏，它隔一阵自己刷新一下，也在出字。
/// 所以忙了多久记得严，连着出字才算；有没有动静记得松，只要不像状态栏就算。拿不准就不叫。
///
/// 猜错的时候：
/// - 一声不吭干活的（编译最后的链接、没有进度的下载），会被说成停下来了。所以通知里不说「做完了」。
/// - 隔好几秒才打一行的，攒不够时长，停了不叫。
/// - 状态栏两三秒以内就刷一次的，分屏里还开着 `top` 的，看着一直在忙，停了不叫。这样的状态栏内容时变时不变，闲着也可能叫。
/// - 活还在干，人又敲过键的，从那一下重新数起，之后不到 30 秒就停的，不叫。
struct WorkStoppedDetector {
    /// 忙够这么久才叫。再短的，人自己就等到了。
    private static let enough = Duration.seconds(30)
    /// 这么久没动静，就是停下来了。断了网，ssh 要 20 秒才发现（`RemoteShell` 里的 `ServerAliveInterval`），比它早，就会把断网说成停下来了。
    private static let quiet = Duration.seconds(22)
    /// 停顿不超过这么久，算同一段。一段超过这么久，才算在忙。
    private static let pause = Duration.seconds(3)
    /// 一段里有这么多字节，也算在忙。状态栏刷新一次，最多一千来字节。
    private static let plenty = 2_000
    /// 隔了这么久才来的一小点，是状态栏。10 秒一刷的，中间量 CPU 一类的命令晚一秒多出结果，会再补一下，所以只隔八秒多。
    private static let rare = Duration.seconds(8)
    /// 常见的 tmux-sensible 插件把状态栏设成 5 秒一刷，比 `rare` 短，靠节拍认。
    private static let beat = Duration.seconds(4.75) ... .seconds(5.25)
    /// 改了窗口大小，那边会在这么久之内把整屏重画一遍。
    private static let redraw = Duration.seconds(2)
    /// 人知道了以后，它还会补上一点：响完铃再打出提示符，失去焦点时重画一下。
    private static let afterword = Duration.seconds(1)
    private static let never = Duration.seconds(-1_000_000)

    private var worked = Duration.zero
    private var lastWork = Self.never, lastSign = Self.never
    /// 连着出字的这一段。
    private var begun = Self.never, last = Self.never, bytes = 0, looksLikeStatusBar = false
    private var known = Self.never, redrawnBy = Self.never

    /// - Parameter now: 从哪里算起都行。这台 Mac 睡着的时间不能算在里面。
    /// - Returns: 正好在这一刻忙够了。从现在起，才用得着看它什么时候停。
    mutating func received(_ count: Int, at now: Duration) -> Bool {
        guard now >= redrawnBy else { return false }
        if now - last > Self.pause {
            looksLikeStatusBar = now - last > Self.rare || Self.beat.contains(now - begun)
            (begun, bytes) = (now, 0)
        }
        (last, bytes) = (now, bytes + count)
        let isWork = bytes >= Self.plenty || now - begun > Self.pause
        guard isWork || !looksLikeStatusBar else { return false }
        // 前面那点活没忙够就停了，不和这次的加在一起。
        if worked < Self.enough, begun - lastSign > Self.quiet { worked = .zero }
        lastSign = now
        guard isWork else { return false }
        let wasEnough = worked >= Self.enough
        worked += now - max(begun, lastWork)
        lastWork = now
        return !wasEnough && worked >= Self.enough
    }

    /// 再这么久没动静，就是停下来了。零是已经停下来了，只说一次。没忙够、或者人已经知道它停了，是 nil，不用再等。
    mutating func timeUntilStopped(at now: Duration) -> Duration? {
        guard worked >= Self.enough else { return nil }
        let left = lastSign + Self.quiet - now
        guard left <= .zero else { return left }
        defer { startOver() }
        return known + Self.afterword < lastWork ? .zero : nil
    }

    /// 人敲了键，或者断开了、刚接上：之前的都不算。
    mutating func startOver() { self = Self() }

    mutating func willRedraw(at now: Duration) { redrawnBy = now + Self.redraw }

    /// 刚为它叫过人，或者人刚才正看着它。
    mutating func personKnows(at now: Duration) { known = now }
}

/// 守着一个终端，里面的活停下来时说一声。
///
/// `received` 在读取线程上叫，刷屏时一秒几万次，所以只记一笔。忙够了才回一次主线程，从那时起才有人等着它停。
final class WorkWatch: Sendable {
    @MainActor var onStop: () -> Void = {}
    private let detector = Mutex(WorkStoppedDetector())
    private let now: @Sendable () -> Duration
    private let wait: @Sendable (Duration) async -> Void

    init(clock: some Clock<Duration>) {
        let start = clock.now
        now = { start.duration(to: clock.now) }
        wait = { try? await clock.sleep(for: $0) }
    }

    func received(_ bytes: Int) {
        let now = now()
        if detector.withLock({ $0.received(bytes, at: now) }) { Task { @MainActor in await waitUntilItStops() } }
    }

    func startOver() { detector.withLock { $0.startOver() } }

    func willRedraw() {
        let now = now()
        detector.withLock { $0.willRedraw(at: now) }
    }

    func personKnows() {
        let now = now()
        detector.withLock { $0.personKnows(at: now) }
    }

    @MainActor private func waitUntilItStops() async {
        while true {
            let now = now()
            guard let left = detector.withLock({ $0.timeUntilStopped(at: now) }) else { return }
            if left <= .zero { return onStop() }
            await wait(left)
        }
    }
}

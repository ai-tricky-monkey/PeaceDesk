import AppKit
import PeaceDeskCore
import ImageIO
import Synchronization

/// 两次读到的是不是同一个光标。只看最小的那张位图，每次都要读，得便宜。
struct CursorFingerprint: Equatable {
    var hotSpot: CGPoint
    /// 点。
    var size: CGSize
    var pixels: Data
}

/// 读一次光标的结果。
enum CursorReading {
    case hidden
    /// 系统没有给出形状。
    case unreadable
    /// `encode` 比读一次贵得多，形状变了才调。
    case image(CursorFingerprint, encode: () -> CursorShape?)
}

/// 从一次次读数里挑出真正的变化。
struct CursorTracker {
    /// 偶尔读不到一次很常见，连着这么多次才算真的读不到。
    private static let unreadableLimit = 3

    private var reported: CursorState?
    private var fingerprint: CursorFingerprint?
    private var shape: CursorShape?
    private var unreadable = 0

    mutating func change(from reading: CursorReading) -> CursorState? {
        let state: CursorState
        switch reading {
        case .unreadable:
            unreadable += 1
            guard unreadable >= Self.unreadableLimit else { return nil }
            state = .drawnInPicture
        case .hidden:
            unreadable = 0
            state = .hidden
        case .image(let new, let encode):
            unreadable = 0
            if new != fingerprint {
                // 编出来才记住，没编成的下次再试。
                guard let encoded = encode() else { return nil }
                fingerprint = new
                shape = encoded
            }
            guard let shape else { return nil }
            state = .shape(shape)
        }
        guard state != reported else { return nil }
        reported = state
        return state
    }
}

extension CursorShape {
    private static let maxSide = 256.0
    private static let maxBytes = 256 << 10

    /// 每点两个像素。应用可以拿任何图当光标，太大的整个缩小，压不动的再降低分辨率。
    init?(drawing image: CGImage, size: CGSize, hotSpot: CGPoint) {
        guard size.width > 0, size.height > 0, size.width.isFinite, size.height.isFinite else { return nil }
        let shrink = min(1, Self.maxSide / max(size.width, size.height))
        let width = size.width * shrink, height = size.height * shrink
        var pixelsPerPoint = min(2, Double(image.width) / width), png: Data
        repeat {
            let columns = max(1, Int((width * pixelsPerPoint).rounded())), rows = max(1, Int((height * pixelsPerPoint).rounded()))
            guard let encoded = Self.png(of: image, columns: columns, rows: rows) else { return nil }
            png = encoded
            pixelsPerPoint *= 0.75
        } while png.count > Self.maxBytes
        self.init(png: png, width: width, height: height, hotSpotX: min(max(hotSpot.x * shrink, 0), width), hotSpotY: min(max(hotSpot.y * shrink, 0), height))
    }

    private static func png(of image: CGImage, columns: Int, rows: Int) -> Data? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: columns, height: rows, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: columns, height: rows))
        let data = NSMutableData()
        guard let result = context.makeImage(), let destination = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, result, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}

/// 盯着系统光标，变了就报。
///
/// 系统没有光标变化的通知，只能隔一会儿看一眼。要靠主线程的 RunLoop 走定时器。
public final class CursorWatcher: CursorWatching {
    struct System: Sendable {
        var read: @MainActor @Sendable () -> CursorReading
        /// 多少秒没人动键盘鼠标了，远程注入的也算动。
        var idleTime: @Sendable () -> Double
    }

    private let system: System
    private let timer = Mutex<(any DispatchSourceTimer)?>(nil)

    public convenience init() { self.init(system: .live) }

    init(system: System) { self.system = system }

    deinit { stop() }

    /// `onChange` 来自主线程。
    public func start(onChange: @escaping @Sendable (CursorState) -> Void) {
        let timer = DispatchSource.makeTimerSource(queue: .main), poller = CursorPoller(system: system, onChange: onChange)
        timer.setEventHandler { MainActor.assumeIsolated { poller.tick() } }
        timer.schedule(deadline: .now(), repeating: .milliseconds(50), leeway: .milliseconds(5))
        replaceTimer(with: timer)
        timer.activate()
    }

    public func stop() { replaceTimer(with: nil) }

    private func replaceTimer(with new: sending (any DispatchSourceTimer)?) {
        timer.withLock {
            $0?.cancel()
            $0 = new
        }
    }
}

@MainActor
final class CursorPoller {
    /// 没人动键鼠时，每十次（半秒）才真的看一眼。
    private nonisolated static let idleSkips = 9

    private let system: CursorWatcher.System
    private let onChange: @Sendable (CursorState) -> Void
    private var tracker = CursorTracker()
    private var skipped = CursorPoller.idleSkips

    nonisolated init(system: CursorWatcher.System, onChange: @escaping @Sendable (CursorState) -> Void) {
        self.system = system
        self.onChange = onChange
    }

    func tick() {
        if system.idleTime() > 1, skipped < Self.idleSkips { return skipped += 1 }
        skipped = 0
        if let change = tracker.change(from: system.read()) { onChange(change) }
    }
}

extension CursorWatcher.System {
    static let live = Self(read: {
        guard isCursorVisible?() != 0 else { return .hidden }
        // 头文件说它以后总会返回 nil，那时就改成把光标录进画面。
        guard let cursor = NSCursor.currentSystem else { return .unreadable }
        let size = cursor.image.size, bitmaps = cursor.image.representations.compactMap { $0 as? NSBitmapImageRep }
        guard let smallest = bitmaps.min(by: { $0.pixelsWide < $1.pixelsWide }), let bytes = smallest.bitmapData else { return .unreadable }
        let fingerprint = CursorFingerprint(hotSpot: cursor.hotSpot, size: size, pixels: Data(bytes: bytes, count: smallest.bytesPerPlane))
        return .image(fingerprint) {
            let best = bitmaps.min { abs(Double($0.pixelsWide) - size.width * 2) < abs(Double($1.pixelsWide) - size.width * 2) }
            return best?.cgImage.flatMap { CursorShape(drawing: $0, size: size, hotSpot: cursor.hotSpot) }
        }
    }, idleTime: { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!) })

    /// 早就标了弃用，但打字时光标隐藏只有它看得出来。运行时查找，哪天没有了就当一直可见。
    private static let isCursorVisible: (@Sendable @convention(c) () -> Int32)? =
        dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGCursorIsVisible").map { unsafeBitCast($0, to: (@Sendable @convention(c) () -> Int32).self) }
}

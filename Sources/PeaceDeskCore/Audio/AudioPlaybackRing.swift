import Synchronization

/// 解码线程和声卡回调之间的环形缓冲，48 kHz 立体声、左右交错。一个线程写，一个线程读，谁都不等谁。
///
/// 标成 `@unchecked Sendable` 是安全的：`samples` 里的每个位置都由两个计数交接，写完才轮到读、读完才轮到写；
/// 其余普通变量只有读的那个线程碰。
public final class AudioPlaybackRing: @unchecked Sendable {
    /// 能放多少采样点，约 340 ms。
    public static let capacity = 16_384

    private let samples: UnsafeMutablePointer<SIMD2<Float>>
    private let written = Atomic(0), taken = Atomic(0), lowest = Atomic(Int.max), dry = Atomic(0)
    private let wantedVolume = Atomic<Float>(1)

    // 以下只有读的线程碰。
    private var gain: Float = 0
    /// 渐强的进度，0 是还没有声音。
    private var presence: Float = 0
    private var last = SIMD2<Float>.zero
    /// 声音断开后的余音，很快衰减到 0。
    private var tail = SIMD2<Float>.zero

    public init() {
        samples = .allocate(capacity: Self.capacity)
        samples.initialize(repeating: .zero, count: Self.capacity)
    }

    deinit { samples.deallocate() }

    /// 写进来还没读走的。
    public var filled: Int { written.load(ordering: .acquiring) - taken.load(ordering: .acquiring) }
    /// 解码跟不上、声音中途断了的次数。
    public var starvations: Int { dry.load(ordering: .relaxed) }

    public var volume: Float {
        get { wantedVolume.load(ordering: .relaxed) }
        set { wantedVolume.store(newValue, ordering: .relaxed) }
    }

    /// 上次问过之后，声卡取走声音时最少还剩多少，负数是没给够，nil 是没来取过。
    public func takeLowestLevel() -> Int? {
        let level = lowest.exchange(.max, ordering: .relaxed)
        return level == .max ? nil : level
    }

    /// 放不下的部分直接丢掉，盖掉还没放的更糟。
    public func write(_ sound: [Float]) {
        let start = written.load(ordering: .relaxed), room = Self.capacity - (start - taken.load(ordering: .acquiring))
        let kept = min(sound.count / 2, room)
        for i in 0..<kept { samples[(start + i) % Self.capacity] = SIMD2(sound[2 * i], sound[2 * i + 1]) }
        written.store(start + kept, ordering: .releasing)
    }

    /// 在声卡回调里调用，不能分配内存、加锁、等待；`@_noLocks` 让编译器替我们查。
    /// 不够时声音很快衰减，补上后渐强，都不会「啪」的一声。
    @_noLocks
    public func read(into output: UnsafeMutableBufferPointer<Float>) {
        let start = taken.load(ordering: .relaxed), frames = output.count / 2
        let filled = written.load(ordering: .acquiring) - start, available = min(frames, filled), volume = wantedVolume.load(ordering: .relaxed)
        // 这时本来就没有声音，音量不用慢慢变。
        if presence == 0, tail == .zero { gain = volume }
        for i in 0..<frames {
            gain += max(-1 / 480, min(1 / 480, volume - gain))
            tail = abs(tail.x) + abs(tail.y) < 1e-5 ? .zero : tail * 0.98
            if i < available {
                presence = min(1, presence + 1 / 240)
                last = samples[(start + i) % AudioPlaybackRing.capacity] * presence + tail
            } else {
                if presence > 0 {
                    presence = 0
                    tail = last
                    // 本来就是静音的话，断了也没人听得见。
                    if last != .zero { dry.wrappingAdd(1, ordering: .relaxed) }
                }
                last = tail
            }
            output[2 * i] = last.x * gain
            output[2 * i + 1] = last.y * gain
        }
        taken.store(start + available, ordering: .releasing)
        lowest.min(filled - frames, ordering: .relaxed)
    }
}

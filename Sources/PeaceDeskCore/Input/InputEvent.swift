/// 鼠标在画面里的位置。归一化到 0...1，左上角为原点，和两端分辨率无关。
public struct PointerPosition: Equatable, Sendable {
    /// 主控端每次移动加一。点击也带着它，被控端据此丢掉比点击更早产生、却更晚到达的移动。
    public var sequence: UInt32
    public var x: Float
    public var y: Float
    /// 在哪块屏上，`CGDirectDisplayID`。0 是会话正在看的那块，旧版只会说这个。
    public var display: UInt32

    public init(sequence: UInt32, x: Float, y: Float, display: UInt32 = 0) {
        self.sequence = sequence
        self.x = x
        self.y = y
        self.display = display
    }

    func write(to writer: inout ByteWriter) {
        writer.put(sequence)
        writer.put(x)
        writer.put(y)
    }

    /// 屏号写在整条消息的最后面：旧版读完认识的就停，不会读错。会话正在看的那块不写，发出去的和旧版一模一样。
    func writeDisplay(to writer: inout ByteWriter) {
        if display != 0 { writer.put(display) }
    }

    init(from reader: inout ByteReader) throws {
        sequence = try reader.get()
        x = min(1, max(0, try reader.getFloat()))
        y = min(1, max(0, try reader.getFloat()))
        display = 0
    }

    /// 整条消息的其他内容都读完了才能调。
    mutating func readDisplay(from reader: inout ByteReader) throws {
        if reader.remaining > 0 { display = try reader.get() }
    }
}

/// 修饰键状态，数值与 `CGEventFlags` 的低 32 位相同，包含左右键之分。
public struct ModifierFlags: OptionSet, Hashable, Sendable {
    public var rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }

    public static let capsLock = ModifierFlags(rawValue: 0x0001_0000)
    public static let shift = ModifierFlags(rawValue: 0x0002_0000)
    public static let control = ModifierFlags(rawValue: 0x0004_0000)
    public static let option = ModifierFlags(rawValue: 0x0008_0000)
    public static let command = ModifierFlags(rawValue: 0x0010_0000)
    public static let numericPad = ModifierFlags(rawValue: 0x0020_0000)
    public static let function = ModifierFlags(rawValue: 0x0080_0000)
}

public struct ScrollDelta: Equatable, Sendable {
    public var x: Float
    public var y: Float
    /// 触控板和妙控鼠标按像素滚动，普通滚轮按行。
    public var isPrecise: Bool
    /// 与 `CGScrollPhase`、`CGMomentumScrollPhase` 的数值相同，惯性滚动靠它们才顺滑。
    public var phase: UInt8
    public var momentumPhase: UInt8

    public init(x: Float, y: Float, isPrecise: Bool, phase: UInt8 = 0, momentumPhase: UInt8 = 0) {
        self.x = x
        self.y = y
        self.isPrecise = isPrecise
        self.phase = phase
        self.momentumPhase = momentumPhase
    }
}

/// 走可靠通道的输入。移动过程中的位置不在这里，见 `RealtimeMessage.pointer`。
public enum InputEvent: Equatable, Sendable {
    /// 传物理键码，字符由被控机的键盘布局和输入法决定。
    case key(code: UInt16, isDown: Bool, isRepeat: Bool, flags: ModifierFlags)
    case button(UInt8, isDown: Bool, clickCount: UInt8, at: PointerPosition, flags: ModifierFlags)
    case scroll(ScrollDelta, at: PointerPosition, flags: ModifierFlags)
    /// 主控端失去焦点或主动释放键鼠。
    case releaseAll
    /// 大写锁定键要当成系统按键投递，按普通键码注入既不切输入法也不改锁定状态。
    /// 按下和抬起都传，短按切输入法、长按锁定由被控机的系统自己判断。
    case capsLockKey(isDown: Bool)
    /// 指针停下了。移动过程中的位置丢了无所谓，最后停在哪必须送到。
    case pointerRested(at: PointerPosition)
    /// 对方报了 `HostAbility.trackpadGestures` 才能发：不认识它的版本，会连同一个包里的按键一起扔掉。
    case gesture(TrackpadGesture, at: PointerPosition, flags: ModifierFlags)

    func write(to writer: inout ByteWriter) {
        switch self {
        case .key(let code, let isDown, let isRepeat, let flags):
            writer.put(UInt8(1))
            writer.put(code)
            writer.put(UInt8((isDown ? 1 : 0) | (isRepeat ? 2 : 0)))
            writer.put(flags.rawValue)
        case .button(let button, let isDown, let clickCount, let position, let flags):
            writer.put(UInt8(2))
            writer.put(button)
            writer.put(UInt8(isDown ? 1 : 0))
            writer.put(clickCount)
            position.write(to: &writer)
            writer.put(flags.rawValue)
            position.writeDisplay(to: &writer)
        case .scroll(let delta, let position, let flags):
            writer.put(UInt8(3))
            writer.put(delta.x)
            writer.put(delta.y)
            writer.put(UInt8(delta.isPrecise ? 1 : 0))
            writer.put(delta.phase)
            writer.put(delta.momentumPhase)
            position.write(to: &writer)
            writer.put(flags.rawValue)
            position.writeDisplay(to: &writer)
        case .releaseAll:
            writer.put(UInt8(4))
        case .capsLockKey(let isDown):
            writer.put(UInt8(5))
            writer.put(UInt8(isDown ? 1 : 0))
        case .pointerRested(let position):
            writer.put(UInt8(6))
            position.write(to: &writer)
            position.writeDisplay(to: &writer)
        case .gesture(let gesture, let position, let flags):
            writer.put(UInt8(7))
            writer.put(gesture.kind.rawValue)
            writer.put(gesture.phase.rawValue)
            writer.put(gesture.amount)
            position.write(to: &writer)
            writer.put(flags.rawValue)
            position.writeDisplay(to: &writer)
        }
    }

    init(from reader: inout ByteReader) throws {
        switch try reader.get(UInt8.self) {
        case 1:
            let code: UInt16 = try reader.get()
            let bits: UInt8 = try reader.get()
            self = .key(code: code, isDown: bits & 1 != 0, isRepeat: bits & 2 != 0, flags: ModifierFlags(rawValue: try reader.get()))
        case 2:
            let button: UInt8 = try reader.get()
            guard button < 32 else { throw WireError.malformed("button") }
            let isDown = try reader.get(UInt8.self) != 0
            let clickCount: UInt8 = try reader.get()
            var position = try PointerPosition(from: &reader)
            let flags = ModifierFlags(rawValue: try reader.get())
            try position.readDisplay(from: &reader)
            self = .button(button, isDown: isDown, clickCount: clickCount, at: position, flags: flags)
        case 3:
            let x = try reader.getFloat(), y = try reader.getFloat()
            let isPrecise = try reader.get(UInt8.self) != 0
            let phase: UInt8 = try reader.get(), momentum: UInt8 = try reader.get()
            var position = try PointerPosition(from: &reader)
            let flags = ModifierFlags(rawValue: try reader.get())
            try position.readDisplay(from: &reader)
            self = .scroll(ScrollDelta(x: x, y: y, isPrecise: isPrecise, phase: phase, momentumPhase: momentum), at: position, flags: flags)
        case 4:
            self = .releaseAll
        case 5:
            self = .capsLockKey(isDown: try reader.get(UInt8.self) != 0)
        case 6:
            var position = try PointerPosition(from: &reader)
            try position.readDisplay(from: &reader)
            self = .pointerRested(at: position)
        case 7:
            guard let kind = TrackpadGesture.Kind(rawValue: try reader.get()), let phase = TrackpadGesture.Phase(rawValue: try reader.get()) else { throw WireError.malformed("gesture") }
            // 不用 `getFloat`：它碰到坏数就抛错，同一个包里的按键会跟着收不到。
            let amount = Float(bitPattern: try reader.get())
            var position = try PointerPosition(from: &reader)
            let flags = ModifierFlags(rawValue: try reader.get())
            try position.readDisplay(from: &reader)
            self = .gesture(TrackpadGesture(kind: kind, phase: phase, amount: amount), at: position, flags: flags)
        default:
            throw WireError.malformed("input")
        }
    }

    /// 流里的一条：1 字节长度加内容。
    public func framed() -> [UInt8] {
        var body = ByteWriter()
        write(to: &body)
        return [UInt8(body.bytes.count)] + body.bytes
    }
}

/// 把输入流里不规则到达的字节切成一条条事件。
public struct InputEventParser: Sendable {
    private var pending: [UInt8] = []

    public init() {}

    public mutating func append(_ bytes: some Sequence<UInt8>) throws -> [InputEvent] {
        pending.append(contentsOf: bytes)
        var events: [InputEvent] = [], offset = 0
        while offset < pending.count {
            let length = Int(pending[offset])
            guard length > 0 else { throw WireError.malformed("input length") }
            guard offset + 1 + length <= pending.count else { break }
            var reader = ByteReader(pending[(offset + 1)..<(offset + 1 + length)])
            events.append(try InputEvent(from: &reader))
            offset += 1 + length
        }
        pending.removeFirst(offset)
        return events
    }
}

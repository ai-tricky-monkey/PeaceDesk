/// 按键、点击、滚动在实时通道上的可靠传送：每个包都带上所有还没确认的事件，丢一两个包不用等重传就能补齐，
/// 也不会被文件传输堵住。
public struct InputLaneSender: Sendable {
    private var pending: [(event: InputEvent, framed: [UInt8], queuedAt: UInt64)] = []
    /// 前面这么多条已经发过，对方可能收到了，不能再改。
    private var sentCount = 0
    private var firstSequence: UInt32 = 0
    private var lastSentAt: UInt64?

    private static let maxPacketBytes = 1_100
    private static let resendInterval: UInt64 = 15_000
    /// 断网后积压的操作不能在恢复时突然全部执行。
    private static let staleAfter: UInt64 = 1_000_000
    /// 手势一秒能来两百多步。没确认的到了这么多，后面的几步先扣着并成一步，线路卡住时才不会把按键挤到下一个包里去。来回 60 毫秒以内到不了这里。
    private static let mostBeforeHoldingGestures = 16

    public init() {}

    public var hasPending: Bool { !pending.isEmpty }

    public mutating func enqueue(_ event: InputEvent, at now: UInt64) {
        dropStale(at: now)
        guard !addToHeldGesture(event) else { return }
        pending.append((event, event.framed(), now))
        lastSentAt = nil
    }

    /// 捏合和旋转会交替着来，所以往前找到同一种为止，但不能越过别的事件。
    private mutating func addToHeldGesture(_ event: InputEvent) -> Bool {
        for index in pending.indices.dropFirst(sentCount).reversed() {
            guard pending[index].event.isGestureChange else { return false }
            guard let sum = pending[index].event.adding(event) else { continue }
            (pending[index].event, pending[index].framed) = (sum, sum.framed())
            return true
        }
        return false
    }

    /// 对方已收齐 `next` 之前的所有事件。
    public mutating func acknowledge(next: UInt32) {
        let done = Int(Int32(bitPattern: next &- firstSequence))
        guard done > 0, done <= pending.count else { return }
        pending.removeFirst(done)
        firstSequence = next
        sentCount = max(0, sentCount - done)
        // 腾出地方了，扣着的马上就走。
        if sentCount < pending.count { lastSentAt = nil }
    }

    /// 现在该发的包；没到重发时间返回 nil。
    public mutating func packet(at now: UInt64) -> [UInt8]? {
        dropStale(at: now)
        guard !pending.isEmpty else { return nil }
        if let lastSentAt, now &- lastSentAt < Self.resendInterval { return nil }
        lastSentAt = now
        var writer = ByteWriter(capacity: 128)
        writer.put(RealtimeKind.input.rawValue)
        writer.put(firstSequence)
        // 后面来了别的事件，扣着的就得在它前面一起走。
        let ready = max(Self.mostBeforeHoldingGestures, (pending.lastIndex { !$0.event.isGestureChange } ?? -1) + 1)
        for (index, event) in pending.prefix(ready).enumerated() {
            guard writer.bytes.count + event.framed.count <= Self.maxPacketBytes else { break }
            writer.put(raw: event.framed)
            sentCount = max(sentCount, index + 1)
        }
        return writer.bytes
    }

    private mutating func dropStale(at now: UInt64) {
        guard let oldest = pending.first, now &- oldest.queuedAt > Self.staleAfter else { return }
        firstSequence &+= UInt32(pending.count)
        pending = [(.releaseAll, InputEvent.releaseAll.framed(), now)]
        sentCount = 0
        lastSentAt = nil
    }
}

public struct InputLaneReceiver: Sendable {
    /// 下一个等着的编号，也就是要回给对方的确认值。
    public private(set) var expected: UInt32 = 0

    public init() {}

    /// 返回还没执行过的事件。对方丢弃过期事件后编号会跳过一段，直接跟上。
    public mutating func accept(_ packet: some Collection<UInt8>) throws -> [InputEvent] {
        var reader = ByteReader(packet)
        guard try reader.get(UInt8.self) == RealtimeKind.input.rawValue else { throw WireError.malformed("input lane") }
        let first: UInt32 = try reader.get()
        var parser = InputEventParser()
        let events = try parser.append(try reader.getRaw(reader.remaining))
        let skip = Int(Int32(bitPattern: expected &- first))
        guard skip < events.count else { return [] }
        expected = first &+ UInt32(events.count)
        return Array(events.dropFirst(max(0, skip)))
    }
}

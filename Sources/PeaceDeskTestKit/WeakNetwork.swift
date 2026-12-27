import Darwin
import PeaceDeskLink
import Foundation
import Synchronization

/// 夹在两端之间的假网络：延迟、丢包、带宽瓶颈、断网、换地址。只走 127.0.0.1。
public final class WeakNetwork: Sendable {
    /// 两个方向遵守同一组条件。
    public struct Conditions: Sendable {
        /// 毫秒。
        public var roundTrip = 0.0
        public var jitter = 0.0
        /// 随机丢包的比例。
        public var loss = 0.0
        /// 一阵一阵地全丢，像信号衰落：平均每次多少毫秒、占总时间多少。两个方向同时丢。
        public var fade: (milliseconds: Double, share: Double)?
        /// 瓶颈带宽和瓶颈处的缓冲。超出缓冲的包直接丢掉。
        public var bitsPerSecond: Double?
        public var bufferBytes = 256 * 1_024
        public var isDown = false

        public init(roundTrip: Double = 0, jitter: Double = 0, loss: Double = 0, fade: (milliseconds: Double, share: Double)? = nil,
                    bitsPerSecond: Double? = nil, bufferBytes: Int = 256 * 1_024, isDown: Bool = false) {
            self.roundTrip = roundTrip
            self.jitter = jitter
            self.loss = loss
            self.fade = fade
            self.bitsPerSecond = bitsPerSecond
            self.bufferBytes = bufferBytes
            self.isDown = isDown
        }
    }

    public struct Counters: Sendable {
        public var forwarded = 0, dropped = 0
    }

    /// 主控端把被控端当作在这个端口上。
    public let port: UInt16

    private let state: Mutex<State>
    private let front: Int32
    private let threads = DispatchGroup()

    private struct State {
        var conditions: Conditions
        var back: Int32
        var controller: sockaddr_in?
        var lanes = [Lane(), Lane()]
        var counters = Counters()
        var random: UInt64
        /// 衰落另用一串随机数：什么时候衰落只由种子和时间决定，和经过了多少个包无关，机器再忙也能重现。
        var fadeRandom: UInt64
        var isStopped = false
        var retired: [Int32] = []
        var isFading = false
        /// 这一段（正常或衰落）到什么时候结束。
        var phaseEnds: UInt64 = 0
    }

    /// 一个方向上正在路上的包。
    private struct Lane {
        var packets: [(due: UInt64, bytes: [UInt8])] = []
        /// 瓶颈什么时候能空出来。
        var freeAt: UInt64 = 0
    }

    public init(to host: UInt16, conditions: Conditions, seed: UInt64 = 1) throws {
        front = try Self.makeSocket(boundTo: 0, connectedTo: nil)
        port = Self.localPort(of: front)
        state = Mutex(State(conditions: conditions, back: try Self.makeSocket(boundTo: 0, connectedTo: host), random: seed &* 0x9E37_79B9_7F4A_7C15 | 1,
                            fadeRandom: seed &* 0xD6E8_FEB8_6659_FD93 | 1))
        self.host = host
        for direction in 0..<2 {
            start("weaknet.receive.\(direction)") { $0.receive(direction) }
            start("weaknet.send.\(direction)") { $0.deliver(direction) }
        }
    }

    private let host: UInt16

    public var conditions: Conditions {
        get { state.withLock { $0.conditions } }
        set { state.withLock { $0.conditions = newValue } }
    }

    public var counters: Counters { state.withLock { $0.counters } }

    /// 主控端换了网络：被控端看到的来源端口变了。
    public func changeControllerAddress() throws {
        let fresh = try Self.makeSocket(boundTo: 0, connectedTo: host)
        state.withLock {
            // 旧的不能马上关，另一个线程可能正在上面收包。
            $0.retired.append($0.back)
            $0.back = fresh
        }
    }

    public func stop() {
        let wasRunning = state.withLock { let running = !$0.isStopped; $0.isStopped = true; return running }
        guard wasRunning else { return }
        threads.wait()
        close(front)
        state.withLock { for descriptor in $0.retired + [$0.back] { close(descriptor) } }
    }

    deinit { stop() }

    private func start(_ name: String, _ body: @escaping @Sendable (WeakNetwork) -> Void) {
        threads.enter()
        let threads = threads
        let thread = Thread { [unowned self] in
            PreciseTiming.makeCurrentThreadRealtime()
            body(self)
            threads.leave()
        }
        thread.name = name
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    private var isStopped: Bool { state.withLock { $0.isStopped } }

    // MARK: 收

    /// 方向 0：主控端到被控端；方向 1：被控端到主控端。
    private func receive(_ direction: Int) {
        var buffer = [UInt8](repeating: 0, count: 2_048)
        while !isStopped {
            let descriptor = direction == 0 ? front : state.withLock { $0.back }
            var from = sockaddr_in(), size = socklen_t(MemoryLayout<sockaddr_in>.size)
            let count = withUnsafeMutablePointer(to: &from) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(descriptor, &buffer, buffer.count, 0, $0, &size) }
            }
            guard count > 0 else { continue }
            let now = LinkClock.now(), packet = Array(buffer[..<count])
            state.withLock { state in
                if direction == 0 { state.controller = from }
                admit(packet, direction: direction, at: now, to: &state)
            }
        }
    }

    private func admit(_ packet: [UInt8], direction: Int, at now: UInt64, to state: inout State) {
        guard let due = pass(packet.count, direction: direction, at: now, through: &state) else { return }
        let position = state.lanes[direction].packets.lastIndex { $0.due <= due }.map { $0 + 1 } ?? 0
        state.lanes[direction].packets.insert((due, packet), at: position)
    }

    /// 别的连接也走这条线路：一样排队，一样会丢，只占位置，不真的发。返回什么时候到对面，丢了是 nil。
    ///
    /// 文件走 TCP，这里只转 UDP。文件和画面、键鼠怎么互相挤，就靠它来算。
    /// - Parameter direction: 0 是主控端到被控端，1 反过来。
    public func occupy(_ bytes: Int, direction: Int, at now: UInt64) -> UInt64? { state.withLock { pass(bytes, direction: direction, at: now, through: &$0) } }

    private func pass(_ bytes: Int, direction: Int, at now: UInt64, through state: inout State) -> UInt64? {
        let conditions = state.conditions
        func chance(_ probability: Double) -> Bool { Self.random(&state.random) < probability }
        if let fade = conditions.fade {
            // 第一段总是正常的。
            if state.phaseEnds == 0 { (state.phaseEnds, state.isFading) = (now, true) }
            while state.phaseEnds <= now {
                state.isFading.toggle()
                let mean = state.isFading ? fade.milliseconds : fade.milliseconds * (1 - fade.share) / fade.share
                state.phaseEnds += UInt64(-log(1 - Self.random(&state.fadeRandom)) * mean * 1_000) + 1
            }
        } else {
            state.isFading = false
        }
        if conditions.isDown || state.isFading || chance(conditions.loss) {
            state.counters.dropped += 1
            return nil
        }
        var due = now
        if let rate = conditions.bitsPerSecond {
            let free = max(now, state.lanes[direction].freeAt)
            guard Double(free - now) * rate / 8_000_000 + Double(bytes) <= Double(conditions.bufferBytes) else {
                state.counters.dropped += 1
                return nil
            }
            due = free + UInt64(Double(bytes) * 8_000_000 / rate)
            state.lanes[direction].freeAt = due
        }
        return due + UInt64((conditions.roundTrip / 2 + Self.random(&state.random) * conditions.jitter) * 1_000)
    }

    // MARK: 发

    private func deliver(_ direction: Int) {
        while true {
            let now = LinkClock.now()
            let (ready, next, back, controller, isStopped) = state.withLock { state -> ([[UInt8]], UInt64?, Int32, sockaddr_in?, Bool) in
                let count = state.lanes[direction].packets.prefix { $0.due <= now }.count
                let ready = state.lanes[direction].packets.prefix(count).map(\.bytes)
                state.lanes[direction].packets.removeFirst(count)
                state.counters.forwarded += count
                return (ready, state.lanes[direction].packets.first?.due, state.back, state.controller, state.isStopped)
            }
            if isStopped { return }
            for packet in ready {
                if direction == 0 {
                    _ = Darwin.send(back, packet, packet.count, 0)
                } else if var controller {
                    withUnsafePointer(to: &controller) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = sendto(front, packet, packet.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
                    }
                }
            }
            PreciseTiming.sleep(until: min(next ?? .max, now + 300))
        }
    }

    // MARK: 工具

    private static func random(_ state: inout UInt64) -> Double {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return Double(state >> 11) / Double(1 << 53)
    }

    private static func makeSocket(boundTo local: UInt16, connectedTo remote: UInt16?) throws -> Int32 {
        let descriptor = socket(AF_INET, SOCK_DGRAM, 0)
        guard descriptor >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        var size: Int32 = 4 << 20
        for option in [SO_RCVBUF, SO_SNDBUF] { setsockopt(descriptor, SOL_SOCKET, option, &size, socklen_t(MemoryLayout<Int32>.size)) }
        // 收线程靠超时醒来检查是否该停。
        var timeout = timeval(tv_sec: 0, tv_usec: 50_000)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var address = loopback(local)
        guard withSockaddr(&address, { bind(descriptor, $0, $1) }) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        if let remote {
            var target = loopback(remote)
            guard withSockaddr(&target, { connect(descriptor, $0, $1) }) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        }
        return descriptor
    }

    private static func localPort(of descriptor: Int32) -> UInt16 {
        var address = sockaddr_in(), size = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = getsockname(descriptor, $0, &size) } }
        return UInt16(bigEndian: address.sin_port)
    }

    private static func loopback(_ port: UInt16) -> sockaddr_in {
        sockaddr_in(sin_len: UInt8(MemoryLayout<sockaddr_in>.size), sin_family: sa_family_t(AF_INET), sin_port: port.bigEndian,
                    sin_addr: in_addr(s_addr: UInt32(0x7F00_0001).bigEndian), sin_zero: (0, 0, 0, 0, 0, 0, 0, 0))
    }

    private static func withSockaddr<R>(_ address: inout sockaddr_in, _ body: (UnsafePointer<sockaddr>, socklen_t) -> R) -> R {
        withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
    }
}

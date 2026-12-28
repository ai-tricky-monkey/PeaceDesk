import PeaceDeskCore
import Foundation
import Synchronization

/// 画面、声音和键鼠走的加密 UDP。
///
/// 被控端每次会话临时开一个端口，只绑在对方拨的那个地址上；会话结束就关，平时没有 UDP 端口暴露在外。
public final class RealtimeLink: Sendable {
    public struct Packet: Sendable {
        public var counter: UInt64
        public var sentAt: UInt32
        public var receivedAt: UInt64
        /// 在网络上占的字节数。
        public var wireBytes: Int
        public var payload: Data

        public var kind: RealtimeKind? { payload.first.flatMap(RealtimeKind.init) }
    }

    public struct Counters: Equatable, Sendable {
        public var sent = 0, sendFailures = 0, received = 0, rejected = 0
        public init(sent: Int = 0, sendFailures: Int = 0, received: Int = 0, rejected: Int = 0) {
            (self.sent, self.sendFailures, self.received, self.rejected) = (sent, sendFailures, received, rejected)
        }
    }

    private let descriptor: Int32
    private let role: LinkRole
    /// 控制通道就是从这个地址来的，已经验证过，它不是私有地址也收。
    private let knownSource: [UInt8]?
    private let cipher: RealtimeCipher
    private let queue: DispatchQueue
    private let state: Mutex<State>
    /// 把一个包交给处理函数时拿着，关闭时等它放手。处理函数自己也会来关，所以要能重复拿。
    private let delivery = NSRecursiveLock()

    private struct State {
        var peer: SocketAddress?
        var peerCounter: UInt64 = 0
        var counters = Counters()
        var source: DispatchSourceRead?
        var isClosed = false
    }

    public static func makeSecret() -> Data { RealtimeCipher.makeSecret() }

    /// 主控端：先发包的一方，本机防火墙因此放行回包。
    public static func controller(to peer: SocketAddress, secret: Data) throws -> RealtimeLink {
        RealtimeLink(role: .controller, secret: secret, descriptor: try openSocket(family: peer.family), peer: peer)
    }

    /// `descriptor` 从此归它管。`peer` 为 nil 时，要等对方先发一个验证得过的包才知道是谁。
    package init(role: LinkRole, secret: Data, descriptor: Int32, peer: SocketAddress?, knownSource: [UInt8]? = nil) {
        self.role = role
        self.knownSource = knownSource
        self.descriptor = descriptor
        cipher = RealtimeCipher(secret: secret, role: role)
        queue = DispatchQueue(label: "peacedesk.realtime.receive", qos: .userInteractive)
        state = Mutex(State(peer: peer))
    }

    package static func openSocket(family: Int32) throws -> Int32 {
        let descriptor = socket(family, SOCK_DGRAM, 0)
        guard descriptor >= 0 else { throw LinkError.socket(String(localized: "创建套接字"), errno) }
        guard fcntl(descriptor, F_SETFL, O_NONBLOCK) == 0 else {
            let code = errno
            Darwin.close(descriptor)
            throw LinkError.socket(String(localized: "设置套接字"), code)
        }
        // 关键帧有几百个包，缓冲太小会在本机就丢掉。系统上限不够时依次减半。
        for option in [SO_RCVBUF, SO_SNDBUF] {
            var size: Int32 = 8 << 20
            while size > 1 << 18, setsockopt(descriptor, SOL_SOCKET, option, &size, socklen_t(MemoryLayout<Int32>.size)) != 0 { size /= 2 }
        }
        var service = NET_SERVICE_TYPE_VI
        _ = setsockopt(descriptor, SOL_SOCKET, SO_NET_SERVICE_TYPE, &service, socklen_t(MemoryLayout<Int32>.size))
        return descriptor
    }

    deinit { close() }

    public var localPort: UInt16 {
        var storage = sockaddr_storage(), size = socklen_t(MemoryLayout<sockaddr_storage>.size)
        withUnsafeMutablePointer(to: &storage) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = getsockname(descriptor, $0, &size) } }
        return SocketAddress(storage).port
    }

    public var counters: Counters { state.withLock { $0.counters } }
    public var hasPeer: Bool { state.withLock { $0.peer != nil } }

    /// 开始接收。回调在专用队列上依次执行，不能做耗时的事。
    public func start(_ handler: @escaping @Sendable (Packet) -> Void) {
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        source.setEventHandler { [weak self] in self?.drain(handler) }
        // 关闭描述符必须等事件源真正停下，否则同号的新描述符会被误读。
        source.setCancelHandler { [descriptor] in Darwin.close(descriptor) }
        let started = state.withLock { state -> Bool in
            guard !state.isClosed, state.source == nil else { return false }
            state.source = source
            return true
        }
        guard started else {
            source.setCancelHandler {}
            source.activate()
            return source.cancel()
        }
        source.activate()
    }

    private func drain(_ handler: (Packet) -> Void) {
        withUnsafeTemporaryAllocation(byteCount: 2_048, alignment: 16) { buffer in
            // 每个包都看一眼关了没有：对方可能发个不停，等套接字空了才停就一直停不下来，端口也让不出去。
            while !state.withLock({ $0.isClosed }) {
                var storage = sockaddr_storage(), size = socklen_t(MemoryLayout<sockaddr_storage>.size)
                let count = withUnsafeMutablePointer(to: &storage) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(descriptor, buffer.baseAddress!, buffer.count, 0, $0, &size) }
                }
                guard count > 0 else {
                    if count < 0, errno == EINTR { continue }
                    return
                }
                let now = LinkClock.now(), from = SocketAddress(storage), source = from.addressBytes
                guard role == .controller || PeerAddress.isPrivate(source) || source == knownSource,
                      let opened = cipher.open(UnsafeRawBufferPointer(rebasing: buffer[..<count])) else {
                    state.withLock { $0.counters.rejected += 1 }
                    continue
                }
                delivery.withLock {
                    let isClosed = state.withLock {
                        $0.counters.received += 1
                        // 对方换了网络时地址会变。只跟随更新的包，迟到的旧包不能把地址拉回去。
                        if role == .host, $0.peer == nil || opened.counter > $0.peerCounter {
                            $0.peer = from
                            $0.peerCounter = opened.counter
                        }
                        return $0.isClosed
                    }
                    if !isClosed { handler(Packet(counter: opened.counter, sentAt: opened.sentAt, receivedAt: now, wireBytes: count, payload: opened.plaintext)) }
                }
            }
        }
    }

    /// 发一个包。还不知道对方地址或已关闭时直接丢弃。
    @discardableResult
    public func send(_ payload: UnsafeRawBufferPointer) -> Bool {
        guard let peer = state.withLock({ $0.isClosed ? nil : $0.peer }), var sealed = try? cipher.seal(payload, sentAt: LinkClock.now()) else { return false }
        let sent = sealed.header.withUnsafeMutableBytes { header in
            sealed.box.ciphertext.withUnsafeBytes { body in
                sealed.box.tag.withUnsafeBytes { tag in
                    var parts = [iovec(iov_base: header.baseAddress, iov_len: header.count),
                                 iovec(iov_base: UnsafeMutableRawPointer(mutating: body.baseAddress), iov_len: body.count),
                                 iovec(iov_base: UnsafeMutableRawPointer(mutating: tag.baseAddress), iov_len: tag.count)]
                    return parts.withUnsafeMutableBufferPointer { parts in
                        peer.withSockaddr { address, size in
                            var message = msghdr(msg_name: UnsafeMutableRawPointer(mutating: address), msg_namelen: size,
                                                 msg_iov: parts.baseAddress, msg_iovlen: Int32(parts.count), msg_control: nil, msg_controllen: 0, msg_flags: 0)
                            // Wi-Fi 忙时网卡队列会满，这不是网络丢包，稍等再试。
                            for attempt in 0..<20 {
                                // 关闭也要拿这把锁。不拿着它发，描述符可能刚被关掉，号码已经给了别的文件。
                                let failure = state.withLock { $0.isClosed ? EBADF : sendmsg(descriptor, &message, 0) >= 0 ? 0 : errno }
                                if failure == 0 { return true }
                                guard failure == ENOBUFS || failure == EAGAIN || failure == EINTR, attempt < 19 else { return false }
                                usleep(50)
                            }
                            return false
                        }
                    }
                }
            }
        }
        state.withLock { if sent { $0.counters.sent += 1 } else { $0.counters.sendFailures += 1 } }
        return sent
    }

    @discardableResult
    public func send(_ payload: [UInt8]) -> Bool { payload.withUnsafeBytes { send($0) } }

    @discardableResult
    public func send(_ message: RealtimeMessage) -> Bool { send(message.encoded()) }

    /// 返回以后处理函数不会再被调用。手上正交着一个包时，等它处理完。
    public func close() {
        let (source, wasOpen) = state.withLock { state -> (DispatchSourceRead?, Bool) in
            guard !state.isClosed else { return (nil, false) }
            state.isClosed = true
            defer { state.source = nil }
            return (state.source, true)
        }
        if let source { source.cancel() } else if wasOpen { Darwin.close(descriptor) }
        delivery.withLock {}
    }
}

import PeaceDeskCore
import PeaceDeskLink
import Foundation
import dnssd

/// 在局域网里广播这台 Mac，主控端不用手填地址就能找到它。
///
/// 不用 `NWListener.service`：广播要「本地网络」授权，没给时系统会拒绝，那样连累的是整个监听，不需要授权的私有网络地址也连不上了。
/// 所有状态只在 `queue` 上读写。
final class NearbyAdvertiser: @unchecked Sendable {
    typealias Withdraw = @Sendable () -> Void
    /// 登记一次，返回撤下它的办法，被拒时是 nil。登记以后才失效的，调用 `onLoss`。都在 `queue` 上。
    typealias Register = @Sendable (_ port: UInt16, _ queue: DispatchQueue, _ onLoss: @escaping @Sendable () -> Void) -> Withdraw?

    /// 换证书时旧的监听一停，新的就开始。共用一个队列，旧的一定先撤下，不会和自己重名。
    private static let queue = DispatchQueue(label: "peacedesk.nearby", qos: .utility)

    private let retryAfter: DispatchTimeInterval
    private let register: Register
    private var withdraw: Withdraw?
    private var isStopped = false

    init(retryAfter: DispatchTimeInterval = .seconds(5), register: @escaping Register) {
        self.retryAfter = retryAfter
        self.register = register
    }

    deinit { if let withdraw { Self.queue.async(execute: withdraw) } }

    func start(port: UInt16) { Self.queue.async { [weak self] in self?.advertise(port: port) } }

    func stop() {
        Self.queue.async { [self] in
            isStopped = true
            withdraw.take()?()
        }
    }

    private func advertise(port: UInt16) {
        guard !isStopped else { return }
        withdraw = register(port, Self.queue) { [weak self] in self?.tryAgain(port: port) }
        if withdraw == nil { tryAgain(port: port) }
    }

    /// 授权什么时候都可能给，系统的广播服务也会重启。
    private func tryAgain(port: UInt16) {
        withdraw.take()?()
        Self.queue.asyncAfter(deadline: .now() + retryAfter) { [weak self] in self?.advertise(port: port) }
    }
}

extension NearbyAdvertiser {
    convenience init(_ advertisement: SecureListener.Advertisement) {
        self.init { port, queue, onLoss in
            let loss = Unmanaged.passRetained(Loss(report: onLoss)), record = advertisement.record.data
            var reference: DNSServiceRef?
            // 名字超过 63 字节时系统自己截短，重名时自己加编号。
            var code = record.withUnsafeBytes { record in
                DNSServiceRegister(&reference, 0, 0, advertisement.name, LinkPorts.nearbyService, nil, nil, port.bigEndian,
                                   UInt16(record.count), record.baseAddress, { _, _, code, _, _, _, loss in
                    if code != 0, let loss { Unmanaged<Loss>.fromOpaque(loss).takeUnretainedValue().report() }
                }, loss.toOpaque())
            }
            if code == 0 { code = DNSServiceSetDispatchQueue(reference, queue) }
            nonisolated(unsafe) let registration = reference
            let withdraw: Withdraw = {
                if let registration { DNSServiceRefDeallocate(registration) }
                loss.release()
            }
            guard code == 0 else {
                withdraw()
                return nil
            }
            return withdraw
        }
    }

    /// 系统的回调只能带一个指针。
    private final class Loss: Sendable {
        let report: @Sendable () -> Void
        init(report: @escaping @Sendable () -> Void) { self.report = report }
    }
}

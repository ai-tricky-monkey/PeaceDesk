import PeaceDeskCore
import PeaceDeskLink
import Foundation
import Synchronization

/// 被控端的配对窗口。只有人在被控端本机点开时才监听，到时间或来过一台设备就关。
public final class PairingWindow: Sendable {
    private let listener: SecureListener
    private let identity: DeviceIdentity
    private let name: String

    public init(identity: DeviceIdentity, name: String, port: UInt16 = LinkPorts.pairing, loopbackOnly: Bool = false) throws {
        self.identity = identity
        self.name = name
        listener = try SecureListener(port: port, loopbackOnly: loopbackOnly,
                                      parameters: SecureChannel.parameters(identity: identity.issueConnectionIdentity(validFor: PairingAttempt.certificateValidity), protocolName: LinkPorts.pairingProtocol) { _ in true },
                                      advertiser: nil)
    }

    /// 只和第一台连上来的设备交换一次，成功与否都回调，然后关闭窗口。
    ///
    /// 冒充者每试一次有百万分之一的机会撞出相同的数字，允许反复试就等于把机会成倍送给它。
    public func open(onAttempt: @escaping @Sendable (Result<PairingAttempt, Error>) -> Void) async throws -> UInt16 {
        let isUsed = Mutex(false)
        return try await listener.start(onChannel: { [identity, name, listener] channel in
            guard isUsed.withLock({ let was = $0; $0 = true; return !was }) else { return channel.close() }
            listener.stop()
            Task {
                do { onAttempt(.success(try await PairingAttempt.answer(on: channel, identity: identity, name: name))) } catch { onAttempt(.failure(error)) }
            }
        })
    }

    public func close() { listener.stop() }
}

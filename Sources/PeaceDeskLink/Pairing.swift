import PeaceDeskCore
import Foundation
import Network
import Security

/// 配对过程中的一方。两边屏幕显示同一个 6 位数，两边都有人确认后才互相记住。
public struct PairingAttempt: Sendable {
    /// 配对只用几十秒，证书不必签太久。
    package static let certificateValidity: TimeInterval = 600

    public let code: PairingCode
    public let peer: PairedPeer
    private let channel: SecureChannel

    private struct Greeting: Codable {
        var name: String
        var certificate: Data
        var commitment: Data?
        var nonce: Data?
    }

    private struct Reveal: Codable { var nonce: Data }
    private struct Verdict: Codable { var accepted: Bool }

    /// 主控端发起。那台没开始配对时，每隔 `pause` 再试一次，一共等 `patience` 这么久，还连不上就抛 `LinkError.notListening`。
    public static func start(to endpoint: NWEndpoint, identity: DeviceIdentity, name: String, waitingUpTo patience: Duration = .zero, retryingEvery pause: Duration = .seconds(2)) async throws -> PairingAttempt {
        // 只签这一次。每试一次都签的话，隔久了系统会为这把钥匙再弹指纹框。
        let certificate = try identity.issueConnectionIdentity(validFor: certificateValidity + patience / .seconds(1))
        let channel = try await reach(endpoint, as: certificate, waitingUpTo: patience, retryingEvery: pause)
        let deadline = closeIfSilent(channel)
        defer { deadline.cancel() }
        guard try await channel.receive() == SecureChannel.admission else { throw LinkError.closed }
        let nonce = PairingCode.makeNonce()
        try await channel.send(json: Greeting(name: name, certificate: identity.certificate,
                                              commitment: PairingCode.commitment(controllerKey: identity.certificate, controllerNonce: nonce)))
        guard let host = try await channel.receive(json: Greeting.self), let hostNonce = host.nonce, hostNonce.count == PairingCode.nonceSize,
              let id = DeviceID(certificate: host.certificate) else { throw LinkError.malformed(String(localized: "配对应答")) }
        try await channel.send(json: Reveal(nonce: nonce))
        let code = PairingCode(controllerKey: identity.certificate, hostKey: host.certificate, controllerNonce: nonce, hostNonce: hostNonce)
        return PairingAttempt(code: code, peer: PairedPeer(id: id, name: host.name.cleanedName, certificate: host.certificate), channel: channel)
    }

    /// 那台的端口要等人点了才开。没开的时候，有的拒绝，有的连回音都没有，名字也可能还查不到：都没有用掉它那一次机会，可以一直试。
    ///
    /// 连上以后出的差错不归这里管，也不能自己重来：那一次机会已经用掉了，数字也可能是被人动过手脚才不一样的。
    private static func reach(_ endpoint: NWEndpoint, as certificate: ConnectionIdentity, waitingUpTo patience: Duration, retryingEvery pause: Duration) async throws -> SecureChannel {
        let deadline = ContinuousClock.now + patience
        while true {
            let channel = SecureChannel(connection: NWConnection(to: endpoint, using: SecureChannel.parameters(identity: certificate, protocolName: LinkPorts.pairingProtocol) { _ in true }))
            do {
                try await channel.open()
                return channel
            } catch LinkError.notListening, LinkError.timedOut, LinkError.closed {
                guard ContinuousClock.now + pause < deadline else { throw LinkError.notListening }
            }
            try await Task.sleep(for: pause)
        }
    }

    /// 被控端应答。
    package static func answer(on channel: SecureChannel, identity: DeviceIdentity, name: String) async throws -> PairingAttempt {
        let deadline = closeIfSilent(channel)
        defer { deadline.cancel() }
        guard let controller = try await channel.receive(json: Greeting.self), let commitment = controller.commitment,
              let id = DeviceID(certificate: controller.certificate) else { throw LinkError.malformed(String(localized: "配对请求")) }
        let nonce = PairingCode.makeNonce()
        try await channel.send(json: Greeting(name: name, certificate: identity.certificate, nonce: nonce))
        guard let reveal = try await channel.receive(json: Reveal.self), reveal.nonce.count == PairingCode.nonceSize,
              PairingCode.commitment(controllerKey: controller.certificate, controllerNonce: reveal.nonce) == commitment else {
            channel.close()
            throw LinkError.refused(String(localized: "配对数据前后不一致"))
        }
        let code = PairingCode(controllerKey: controller.certificate, hostKey: identity.certificate, controllerNonce: reveal.nonce, hostNonce: nonce)
        return PairingAttempt(code: code, peer: PairedPeer(id: id, name: controller.name.cleanedName, certificate: controller.certificate), channel: channel)
    }

    /// 出数字之前都是程序在应答，用不着等人。对方连上了却不说话时尽快放手：人正等着，被控端的窗口也已经被它用掉了。
    private static func closeIfSilent(_ channel: SecureChannel) -> Task<Void, Error> {
        Task {
            try await Task.sleep(for: .seconds(5))
            channel.close()
        }
    }

    /// 本机的人点了「一致」或「不一致」。两边都一致才返回 true，此时才能把对方写进名单，写好了再 `cancel`。
    public func confirm(_ accepted: Bool) async throws -> Bool {
        var isAgreed = false
        defer { if !isAgreed { channel.close() } }
        try await channel.send(json: Verdict(accepted: accepted))
        guard accepted else { return false }
        isAgreed = try await channel.receive(json: Verdict.self)?.accepted ?? false
        return isAgreed
    }

    /// 等那台 Mac 把这边写进名单，它写好才挂断。抢在前面连过去，会被当成没配对过的。
    package func waitUntilRemembered() async {
        let deadline = Self.closeIfSilent(channel)
        defer { deadline.cancel() }
        _ = try? await channel.receive()
    }

    public func cancel() { channel.close() }
}

private extension String {
    /// 名字来自对方，显示前去掉控制字符并限制长度，免得在确认框里伪造内容。
    var cleanedName: String {
        let visible = unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0) }
        let text = String(String.UnicodeScalarView(visible)).trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? String(localized: "没有名字的 Mac") : String(text.prefix(60))
    }
}

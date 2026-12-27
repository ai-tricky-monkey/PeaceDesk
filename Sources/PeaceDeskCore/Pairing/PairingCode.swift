import CryptoKit
import Foundation

/// 配对时两边各自算出、由人比对的 6 位数。
///
/// 6 位数只有一百万种，如果能离线试，几毫秒就能撞出一个相同的。所以主控端先交出随机数的承诺，
/// 拿到对方的随机数之后才公开自己的：中间人在看到任何一方的随机数之前就得定下自己的，每次配对只有百万分之一的机会。
public struct PairingCode: Equatable, Sendable {
    public static let nonceSize = 32

    public let digits: String

    public init(controllerKey: Data, hostKey: Data, controllerNonce: Data, hostNonce: Data) {
        var hash = SHA256()
        for part in [Data("peacedesk-pair-code/1".utf8), controllerKey, hostKey, controllerNonce, hostNonce] { hash.update(framed: part) }
        let value = hash.finalize().prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        digits = String(format: "%06d", Int(value % 1_000_000))
    }

    public static func commitment(controllerKey: Data, controllerNonce: Data) -> Data {
        var hash = SHA256()
        for part in [Data("peacedesk-pair-commit/1".utf8), controllerKey, controllerNonce] { hash.update(framed: part) }
        return Data(hash.finalize())
    }

    public static func makeNonce() -> Data { Data((0..<nonceSize).map { _ in UInt8.random(in: 0...255) }) }
}

private extension SHA256 {
    /// 带上长度再算，避免两段内容换个切法得到同样的结果。
    mutating func update(framed data: Data) {
        withUnsafeBytes(of: UInt32(data.count).littleEndian) { update(bufferPointer: $0) }
        update(data: data)
    }
}

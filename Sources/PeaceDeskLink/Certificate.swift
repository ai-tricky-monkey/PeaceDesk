import CryptoKit
import PeaceDeskCore
import Foundation
import Security

/// 只够给本应用签发两级证书的 X.509 编码。系统没有公开的签发接口，又不想为此引入第三方库。
enum Certificate {
    static func make(subject: String, issuer: String, publicKeyX963: Data, isAuthority: Bool, validDays: Double,
                     now: Date = .now, sign: (Data) throws -> Data) throws -> SecCertificate {
        let constraints = der(0x30, isAuthority ? der(0x01, [0xFF]) : [])
        let body = der(0x30,
            der(0xA0, der(0x02, [2]))
            + der(0x02, serialNumber())
            + ecdsaWithSHA256
            + name(issuer)
            // 往前留一天，容忍两台 Mac 的时间差。
            + der(0x30, time(now.addingTimeInterval(-86_400)) + time(now.addingTimeInterval(validDays * 86_400)))
            + name(subject)
            + publicKey(publicKeyX963)
            + der(0xA3, der(0x30, der(0x30, oid([0x55, 0x1D, 0x13]) + der(0x01, [0xFF]) + der(0x04, constraints)))))
        let signature = try sign(Data(body))
        let encoded = der(0x30, body + ecdsaWithSHA256 + der(0x03, [0] + signature))
        guard let certificate = SecCertificateCreateWithData(nil, Data(encoded) as CFData) else { throw LinkError.identity(String(localized: "证书编码无效")) }
        return certificate
    }

    private static func der(_ tag: UInt8, _ body: [UInt8]) -> [UInt8] {
        let count = body.count
        let length: [UInt8] = count < 128 ? [UInt8(count)] : count < 256 ? [0x81, UInt8(count)] : [0x82, UInt8(count >> 8), UInt8(count & 0xFF)]
        return [tag] + length + body
    }

    private static func oid(_ bytes: [UInt8]) -> [UInt8] { der(0x06, bytes) }

    private static let ecdsaWithSHA256 = der(0x30, oid([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x02]))

    private static func name(_ text: String) -> [UInt8] {
        der(0x30, der(0x31, der(0x30, oid([0x55, 0x04, 0x03]) + der(0x0C, Array(text.utf8)))))
    }

    private static func publicKey(_ point: Data) -> [UInt8] {
        der(0x30, der(0x30, oid([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01]) + oid([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07]))
            + der(0x03, [0] + point))
    }

    private static func serialNumber() -> [UInt8] {
        // 首字节非 0 且最高位为 0，保证是最短编码的正整数。
        [UInt8.random(in: 1...0x7F)] + (0..<11).map { _ in UInt8.random(in: 0...255) }
    }

    /// X.509 规定 2050 年前用两位年份，之后用四位。
    private static func time(_ date: Date) -> [UInt8] {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        let isShort = date < Date(timeIntervalSince1970: 2_524_608_000)
        formatter.dateFormat = isShort ? "yyMMddHHmmss'Z'" : "yyyyMMddHHmmss'Z'"
        return der(isShort ? 0x17 : 0x18, Array(formatter.string(from: date).utf8))
    }
}

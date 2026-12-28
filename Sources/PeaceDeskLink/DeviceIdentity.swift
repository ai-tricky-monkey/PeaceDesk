import CryptoKit
import PeaceDeskCore
import Foundation
import LocalAuthentication
import Security

public enum LinkError: Error, Equatable, LocalizedError {
    case identity(String)
    case closed
    case timedOut
    case refused(String)
    /// 那台机器在，但没有程序在等这个连接。
    case notListening
    /// 这个地址上应答的不是要找的那台 Mac。
    case wrongDevice
    case malformed(String)
    case socket(String, Int32)
    case portInUse(UInt16)
    /// 系统设置里没有给本应用「本地网络」权限。
    case localNetworkDenied

    public var errorDescription: String? {
        switch self {
        case .identity(let detail): detail
        case .closed: String(localized: "连接已断开")
        case .timedOut: String(localized: "连接超时")
        case .refused(let detail): String(localized: "那台 Mac 拒绝了连接：\(detail)")
        case .notListening: String(localized: "那台 Mac 上的 PeaceDeskHost 没接受连接")
        case .wrongDevice: String(localized: "这个地址上不是要连接的那台 Mac")
        case .malformed(let detail): String(localized: "收到无法识别的数据：\(detail)")
        case .socket(let action, let code): String(localized: "\(action)失败：\(String(cString: strerror(code)))")
        case .portInUse(let port): String(localized: "PeaceDesk 要用的 \(port) 被别的应用占着")
        case .localNetworkDenied: String(localized: "没给「本地网络」授权。在「系统设置 → 隐私与安全性 → 本地网络」里打开 PeaceDesk")
        }
    }
}

extension LinkError {
    package static func foreignIdentity(at url: URL) -> LinkError {
        .identity(String(localized: "这台 Mac 用不了存着的身份，多半是从别的 Mac 搬过来的，或者抹掉重装过。再试一次还这样，就把 \((url.path as NSString).abbreviatingWithTildeInPath) 移到废纸篓，重新配对"))
    }
}

/// 一台 Mac 的长期身份。
///
/// 私钥在安全芯片里生成，导不出来；存到磁盘的只是一段加密数据，拿到别的机器上没有用。
/// 全程不碰钥匙串，无人值守的机器不会被钥匙串弹窗卡住。
public struct DeviceIdentity: Sendable {
    private enum Key: Sendable {
        case secureEnclave(SecureEnclave.P256.Signing.PrivateKey)
        /// 只给测试用，省去安全芯片的几十毫秒。
        case software(P256.Signing.PrivateKey)

        func sign(_ data: Data) throws -> Data {
            switch self {
            case .secureEnclave(let key): try key.signature(for: data).derRepresentation
            case .software(let key): try key.signature(for: data).derRepresentation
            }
        }

        var publicKeyX963: Data {
            switch self {
            case .secureEnclave(let key): key.publicKey.x963Representation
            case .software(let key): key.publicKey.x963Representation
            }
        }
    }

    private struct Stored: Codable {
        var key: Data
        var certificate: Data
    }

    private let key: Key
    /// 自签的根证书。配对时交给对方，对方以后只认由它签发的连接证书。
    public let certificate: Data

    public var id: DeviceID { DeviceID(certificate: certificate)! }

    /// 读出已有身份，没有就新建。文件损坏时报错而不是悄悄换一个新身份，否则所有配对会莫名失效。
    ///
    /// - Parameters:
    ///   - requiresPresence: 主控端传 true。之后每次用这把钥匙都要本人按触控 ID 或输入密码，别人坐到这台 Mac 前也连不出去。
    ///     被控端无人值守，不能要求。只在新建时起作用，写进了钥匙本身。
    ///   - authentication: 验证过一次的上下文可以重复使用，免得连着弹几次。
    public static func loadOrCreate(at url: URL, requiresPresence: Bool = false, authentication: LAContext? = nil) throws -> DeviceIdentity {
        if let data = try PrivateFile.read(from: url) {
            let stored = try JSONDecoder().decode(Stored.self, from: data)
            guard DeviceID(certificate: stored.certificate) != nil else { throw LinkError.identity(String(localized: "身份文件损坏：\(url.path)")) }
            // 换了 Mac 或者抹掉重装，文件会跟着备份回来，钥匙却在原来那块安全芯片里：读得出来，签不了名。
            guard let key = try? SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: stored.key, authenticationContext: authentication),
                  (try? key.signature(for: Data())) != nil else { throw LinkError.foreignIdentity(at: url) }
            return DeviceIdentity(key: .secureEnclave(key), certificate: stored.certificate)
        }
        guard SecureEnclave.isAvailable else { throw LinkError.identity(String(localized: "这台 Mac 没有可用的安全芯片")) }
        // 首次解锁之后即可使用，锁屏时被控端仍能接受连接。
        guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
                                                           requiresPresence ? [.privateKeyUsage, .userPresence] : .privateKeyUsage, nil) else {
            throw LinkError.identity(String(localized: "无法创建访问规则"))
        }
        let key = try SecureEnclave.P256.Signing.PrivateKey(accessControl: access, authenticationContext: authentication)
        let identity = try DeviceIdentity(creating: .secureEnclave(key))
        try PrivateFile.write(JSONEncoder().encode(Stored(key: key.dataRepresentation, certificate: identity.certificate)), to: url)
        return identity
    }

    /// 存着的那个身份的编号，没有就是 nil。只读证书，不碰钥匙，所以不用本人按指纹。
    public static func savedID(at url: URL) -> DeviceID? {
        guard let data = try? PrivateFile.read(from: url), let stored = try? JSONDecoder().decode(Stored.self, from: data) else { return nil }
        return DeviceID(certificate: stored.certificate)
    }

    /// 只活在内存里的身份，给测试和基准用。
    package static func temporary() throws -> DeviceIdentity { try DeviceIdentity(creating: .software(P256.Signing.PrivateKey())) }

    private init(key: Key, certificate: Data) {
        self.key = key
        self.certificate = certificate
    }

    private init(creating key: Key) throws {
        // 名字里带公钥指纹，同名的假设备签不出同样的名字，日志里也能分辨。
        let name = "PeaceDesk " + SHA256.hash(data: key.publicKeyX963).prefix(8).map { String(format: "%02x", $0) }.joined()
        let certificate = try Certificate.make(subject: name, issuer: name, publicKeyX963: key.publicKeyX963, isAuthority: true, validDays: 7_300) { try key.sign($0) }
        self.init(key: key, certificate: SecCertificateCopyData(certificate) as Data)
    }

    /// 连接用的证书和私钥，只存在内存里，由长期身份签发。
    ///
    /// 有效期越短，内存里的私钥万一泄露能用的时间越短。
    public func issueConnectionIdentity(validFor duration: TimeInterval, from start: Date = .now) throws -> ConnectionIdentity {
        var failure: Unmanaged<CFError>?
        let attributes = [kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeySizeInBits: 256] as CFDictionary
        guard let privateKey = SecKeyCreateRandomKey(attributes, &failure), let publicKey = SecKeyCopyPublicKey(privateKey),
              let point = SecKeyCopyExternalRepresentation(publicKey, &failure) as Data? else {
            throw LinkError.identity(failure?.takeRetainedValue().localizedDescription ?? String(localized: "无法生成连接密钥"))
        }
        guard let root = SecCertificateCreateWithData(nil, certificate as CFData), let issuer = SecCertificateCopySubjectSummary(root) as String? else {
            throw LinkError.identity(String(localized: "根证书无效"))
        }
        let leaf = try Certificate.make(subject: "connection", issuer: issuer, publicKeyX963: point, isAuthority: false,
                                        validDays: duration / 86_400, now: start) { try key.sign($0) }
        guard let identity = SecIdentityCreate(nil, leaf, privateKey), let wrapped = sec_identity_create(identity) else {
            throw LinkError.identity(String(localized: "无法组合连接证书"))
        }
        return ConnectionIdentity(device: id, value: wrapped, validUntil: start.addingTimeInterval(duration))
    }
}

public struct ConnectionIdentity: @unchecked Sendable {
    /// 被控端给自己签一周，每天换一张。
    public static let hostValidity: TimeInterval = 7 * 86_400
    /// 主控端签半天，过了要重新验证本人。
    public static let controllerValidity: TimeInterval = 12 * 3_600

    /// 代表哪台设备。
    public let device: DeviceID
    let value: sec_identity_t
    public let validUntil: Date
}

/// 设备编号：根证书公钥的 SHA-256。
public struct DeviceID: Hashable, Sendable, Codable, CustomStringConvertible {
    public let raw: Data

    public init?(certificate: Data) {
        guard let parsed = SecCertificateCreateWithData(nil, certificate as CFData), let key = SecCertificateCopyKey(parsed),
              let bytes = SecKeyCopyExternalRepresentation(key, nil) as Data? else { return nil }
        raw = Data(SHA256.hash(data: bytes))
    }

    /// 局域网广播里带着的编号。只用来认出配对过的机器，真假由握手验证。
    public init?(broadcast text: String) {
        guard let data = Data(base64Encoded: text), data.count == SHA256.byteCount else { return nil }
        raw = data
    }

    public var description: String { raw.prefix(4).map { String(format: "%02x", $0) }.joined() }

    public init(from decoder: Decoder) throws { raw = try decoder.singleValueContainer().decode(Data.self) }
    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(raw)
    }
}

/// 只有本用户能读写的文件。
public enum PrivateFile {
    /// 没有这个文件时是 nil。有却读不出来要报错：当成没有的话，下一次保存就把原来的盖掉了。
    public static func read(from url: URL) throws -> Data? {
        do { return try Data(contentsOf: url) } catch CocoaError.fileReadNoSuchFile { return nil }
    }

    public static func write(_ data: Data, to url: URL) throws {
        let manager = FileManager.default
        try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString)")
        guard manager.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path])
        }
        // rename 是原子的：断电或崩溃时要么是旧内容，要么是新内容。
        guard rename(temporary.path, url.path) == 0 else {
            let code = errno
            try? manager.removeItem(at: temporary)
            throw LinkError.socket(String(localized: "写入 \(url.lastPathComponent)"), code)
        }
    }
}

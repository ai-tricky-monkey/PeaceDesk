import CryptoKit
import PeaceDeskCore
import PeaceDeskLink
import Foundation
import LocalAuthentication
import Security
import Synchronization

/// 登录远程终端用的私钥，和设备身份分开。
///
/// 在安全芯片里生成，导不出来，而且使用时要求人在场：同一账号下别的程序读到密钥文件，也不能悄悄签名。
/// 每次启动应用后第一次用要指纹或登录密码，之后不再问。
public final class TerminalKey: Sendable {
    typealias Signer = (Data) throws -> P256.Signing.ECDSASignature

    /// `ecdsa-sha2-nistp256 <base64>`，交给被控端授权免密登录。
    public let publicKeyLine: String
    let publicKeyBlob: Data
    /// 弹一次认证，返回的函数带着这次认证的结果，反复用不会再弹。
    private let unlock: @Sendable () throws -> Signer
    private let unlocked = Mutex<Signer?>(nil)
    private let refusals = Atomic(0)

    /// 读出已有的密钥，没有就新建。这里不弹认证，第一次签名时才弹。
    public static func loadOrCreate(at url: URL) throws -> TerminalKey {
        let stored: Data
        do { stored = try Data(contentsOf: url) } catch CocoaError.fileReadNoSuchFile { stored = try create(at: url) }
        // 打不开就报错，不悄悄换新：换了钥匙，免密登录会莫名失效。
        guard let publicKey = try? SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: stored).publicKey else {
            throw LinkError.identity(String(localized: "终端密钥打不开，文件可能损坏，或来自另一台 Mac：\(url.path)。删掉它会重新生成，之后要重新授权免密登录"))
        }
        return TerminalKey(publicKey: publicKey) {
            let context = LAContext()
            context.localizedReason = String(localized: "登录远程终端")
            let key = try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: stored, authenticationContext: context)
            return { data in try withExtendedLifetime(context) { try key.signature(for: data) } }
        }
    }

    /// 只给测试用：软件密钥，不弹认证。
    static func temporary() -> TerminalKey {
        let key = P256.Signing.PrivateKey()
        return TerminalKey(publicKey: key.publicKey) { { try key.signature(for: $0) } }
    }

    init(publicKey: P256.Signing.PublicKey, unlock: @escaping @Sendable () throws -> Signer) {
        var blob = SSHWriter()
        blob.string(Data(Self.type.utf8))
        blob.string(Data("nistp256".utf8))
        blob.string(publicKey.x963Representation)
        publicKeyBlob = blob.data
        publicKeyLine = "\(Self.type) \(blob.data.base64EncodedString())"
        self.unlock = unlock
    }

    private static let type = "ecdsa-sha2-nistp256"

    private static func create(at url: URL) throws -> Data {
        guard SecureEnclave.isAvailable else { throw LinkError.identity(String(localized: "这台 Mac 没有可用的安全芯片")) }
        // 已经认证过的情况下，锁着屏断线也要能自动重连，所以不用「仅解锁时可用」。
        guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly, [.privateKeyUsage, .userPresence], nil) else {
            throw LinkError.identity(String(localized: "无法创建访问规则"))
        }
        let stored = try SecureEnclave.P256.Signing.PrivateKey(accessControl: access).dataRepresentation
        try PrivateFile.write(stored, to: url)
        return stored
    }

    /// 签名，返回 SSH 协议里的签名格式（RFC 5656 §3.1.2）。可能停下来等用户按指纹，不要在主线程调用。
    func sign(_ data: Data) throws -> Data {
        let refusalsBefore = refusals.load(ordering: .relaxed)
        let raw = try unlocked.withLock { signer in
            // 几个标签页同时要签名时在这里排队。用户取消了前一个，后面的一起作罢，不再接着弹。
            guard refusals.load(ordering: .relaxed) == refusalsBefore else { throw LinkError.identity(String(localized: "已取消")) }
            if let current = signer {
                do { return try current(data).rawRepresentation } catch {
                    // 不是用户的决定，就是上次的认证过期了，往下重新问一次。
                    signer = nil
                    if Self.isDecision(of: error) { refusals.add(1, ordering: .relaxed); throw error }
                }
            }
            do {
                let fresh = try unlock(), signature = try fresh(data)
                signer = fresh
                return signature.rawRepresentation
            } catch {
                refusals.add(1, ordering: .relaxed)
                throw error
            }
        }
        var numbers = SSHWriter(), signature = SSHWriter()
        numbers.integer(raw.prefix(32))
        numbers.integer(raw.suffix(32))
        signature.string(Data(Self.type.utf8))
        signature.string(numbers.data)
        return signature.data
    }

    private static func isDecision(of error: Error) -> Bool {
        switch (error as? LAError)?.code {
        case .userCancel, .userFallback, .systemCancel, .appCancel, .authenticationFailed: true
        default: false
        }
    }
}

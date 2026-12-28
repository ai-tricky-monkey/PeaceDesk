import CryptoKit
import PeaceDeskCore
import PeaceDeskLink
import Foundation
import LocalAuthentication
import Security
import Synchronization

/// 本人刚按过指纹，或者输过这台 Mac 的登录密码。拿着它去用要指纹的钥匙，不会再问一次。
struct OwnerConfirmation: @unchecked Sendable {
    /// 验证完了才交出来，之后只拿它去用钥匙。
    let context: LAContext
    var at = ContinuousClock.now
}

/// 封好的密码。没有本人的指纹打不开，拷到别的机器上也打不开。
struct SealedPassword: Codable, Equatable, Sendable {
    /// 安全芯片里那把钥匙的凭据，只有造它的那块芯片认得。
    var key: Data
    /// 封的那一次临时用的公钥。和上面那把合起来，才算得出密文的钥匙。
    var temporaryKey: Data
    var box: Data
}

/// 存在这台 Mac 里的、那几台 Mac 的登录密码，一台一个文件，取消配对时删掉它就什么都不剩。
///
/// 每台一把安全芯片里的钥匙：存只用公钥，不弹指纹；取要用私钥，每次都得本人按指纹。全程不碰钥匙串。
final class SavedPasswords: Sendable {
    /// 一台 Mac 存着什么，问过什么。不按指纹也看得到，所以密码只有封好的那一份。
    struct Record: Codable, Equatable, Sendable {
        /// 那台 Mac 上哪个账号的密码。
        var userName: String?
        var password: SealedPassword?
        /// 真的用它解开过。没锁着的时候存的，还不知道对不对。
        var isProven = false
        /// 那台 Mac 说它不对，先停用。等人自己解开以后问要不要更新，说不用就接着用它。
        var wasRejected = false
        /// 没存的时候，人自己输密码解锁过几次。
        var unlocksByHand = 0
        /// 问过要不要记住了，以后不再主动问。存过的也算。
        var wasAsked = false
    }

    struct Trouble: LocalizedError { var errorDescription: String? }

    /// 钥匙和指纹。测试时换成软件钥匙，不碰安全芯片，也不弹指纹。
    struct System: Sendable {
        /// 新建一把用的时候要指纹的钥匙。建它和用它的公钥都不弹。
        var makeKey: @Sendable () throws -> (key: Data, publicKey: P256.KeyAgreement.PublicKey)
        var agree: @Sendable (_ key: Data, _ temporaryKey: P256.KeyAgreement.PublicKey, _ confirmation: OwnerConfirmation) throws -> SharedSecret
        /// 弹指纹框，人刚点过才能调。取消这个任务，框就收起来。
        var confirmOwner: @Sendable (_ reason: String) async throws -> OwnerConfirmation
    }

    private let folder: URL
    private let system: System
    private let lastConfirmation = Mutex<OwnerConfirmation?>(nil)

    /// - Parameter folder: 应用自己的数据目录。
    init(folder: URL, system: System = .live) {
        self.folder = folder.appending(path: "passwords")
        self.system = system
    }

    // MARK: 记着什么

    /// 读不出来就当没存过，最坏是人再记一次。
    func record(of host: DeviceID) -> Record {
        (try? PrivateFile.read(from: file(of: host))).flatMap { try? JSONDecoder().decode(Record.self, from: $0) } ?? Record()
    }

    func save(_ record: Record, of host: DeviceID) throws { try PrivateFile.write(JSONEncoder().encode(record), to: file(of: host)) }

    /// 取消配对时调：密码、钥匙、问过什么，一起删掉。
    func forget(_ host: DeviceID) throws {
        do { try FileManager.default.removeItem(at: file(of: host)) } catch CocoaError.fileNoSuchFile {}
    }

    private func file(of host: DeviceID) -> URL { folder.appending(path: host.raw.map { String(format: "%02x", $0) }.joined()) }

    // MARK: 封好和打开

    /// 不弹指纹，也不写文件。
    func seal(_ password: HostPassword, of userName: String, on host: DeviceID) async throws -> SealedPassword {
        try await Self.offTheMainThread { [system] in
            let (key, publicKey) = try system.makeKey(), temporary = P256.KeyAgreement.PrivateKey(), owner = Self.owner(userName, on: host)
            var text = password.padded()
            defer { text.wipe() }
            let box = try AES.GCM.seal(text, using: Self.key(from: temporary.sharedSecretFromKeyAgreement(with: publicKey), for: owner), authenticating: owner)
            guard let box = box.combined else { throw Trouble(errorDescription: String(localized: "没能加密")) }
            return SealedPassword(key: key, temporaryKey: temporary.publicKey.x963Representation, box: box)
        }
    }

    /// - Parameter earlier: 刚才连接时按过的那次指纹。给了它就绝不再弹框，用不上就算了；没给就弹一次。
    func open(_ sealed: SealedPassword, of userName: String, on host: DeviceID, reason: String, earlier: OwnerConfirmation? = nil) async throws -> HostPassword {
        let confirmation = if let earlier { earlier } else { try await system.confirmOwner(reason) }
        return try await Self.offTheMainThread { [system] in
            confirmation.context.interactionNotAllowed = earlier != nil
            // 连接用的身份也还拿着它，不能留着这个限制。
            defer { confirmation.context.interactionNotAllowed = false }
            let owner = Self.owner(userName, on: host), secret = try system.agree(sealed.key, P256.KeyAgreement.PublicKey(x963Representation: sealed.temporaryKey), confirmation)
            var text = try AES.GCM.open(AES.GCM.SealedBox(combined: sealed.box), using: Self.key(from: secret, for: owner), authenticating: owner)
            defer { text.wipe() }
            guard let password = HostPassword(padded: text) else { throw Trouble(errorDescription: String(localized: "存着的密码是空的")) }
            return password
        }
    }

    /// 哪台 Mac 的哪个账号。算进钥匙和密文里，挪到别的 Mac 名下就解不开，密码不会被送错地方。
    private static func owner(_ userName: String, on host: DeviceID) -> Data {
        let userName = Data(userName.utf8)
        return Data([UInt8(clamping: userName.count)]) + userName + host.raw
    }

    private static func key(from secret: SharedSecret, for owner: Data) -> SymmetricKey {
        secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data("peacedesk.unlock.v1".utf8), sharedInfo: owner, outputByteCount: 32)
    }

    /// 芯片要几十毫秒，不能占着主线程和协作线程。一个接一个来：两处同时用同一次指纹的话，一处放开了弹框，另一处就可能弹出来。
    private static func offTheMainThread<Value: Sendable>(_ work: @escaping @Sendable () throws -> Value) async throws -> Value {
        try await withCheckedThrowingContinuation { done in queue.async { done.resume(with: Result(catching: work)) } }
    }

    private static let queue = DispatchQueue(label: "peacedesk.passwords", qos: .userInitiated)

    // MARK: 连接时按的指纹

    /// 连接时按过一次指纹。
    func ownerConfirmed(_ confirmation: OwnerConfirmation) { lastConfirmation.withLock { $0 = confirmation } }

    /// 从这时起按过的那一次。过了一分钟就不算了。
    func confirmation(since start: ContinuousClock.Instant) -> OwnerConfirmation? {
        lastConfirmation.withLock { $0 }.flatMap { $0.at >= start && .now - $0.at < .seconds(60) ? $0 : nil }
    }
}

extension SavedPasswords.System {
    static let live = Self(
        makeKey: {
            guard SecureEnclave.isAvailable else { throw SavedPasswords.Trouble(errorDescription: String(localized: "这台 Mac 没有可用的安全芯片")) }
            // 只在这台 Mac 解了锁、人就在前面的时候才用得上。
            guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, [.privateKeyUsage, .userPresence], nil) else {
                throw SavedPasswords.Trouble(errorDescription: String(localized: "没能给钥匙加上指纹这一关"))
            }
            let key = try SecureEnclave.P256.KeyAgreement.PrivateKey(accessControl: access)
            return (key.dataRepresentation, key.publicKey)
        },
        agree: { key, temporaryKey, confirmation in
            try SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: key, authenticationContext: confirmation.context).sharedSecretFromKeyAgreement(with: temporaryKey)
        },
        confirmOwner: { reason in
            nonisolated(unsafe) let context = LAContext()
            let isOwner = try await withTaskCancellationHandler { try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) } onCancel: { context.invalidate() }
            guard isOwner else { throw LAError(.authenticationFailed) }
            return OwnerConfirmation(context: context)
        })
}

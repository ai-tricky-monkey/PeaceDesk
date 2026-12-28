import PeaceDeskCore
import PeaceDeskLink
import Foundation
import LocalAuthentication

/// 要本人按触控 ID 或输密码才拿得到的东西。还能用就重复用，几处同时要时只弹一次。
actor OwnerConfirmed<Value: Sendable> {
    private let isUsable: @Sendable (Value) -> Bool
    private let obtain: @Sendable () async throws -> Value
    private var value: Value?
    private var obtaining: Task<Value, Error>?

    init(isUsable: @escaping @Sendable (Value) -> Bool, obtain: @escaping @Sendable () async throws -> Value) {
        self.isUsable = isUsable
        self.obtain = obtain
    }

    /// 不打扰人就能用的那一份。
    var ready: Value? { value.flatMap { isUsable($0) ? $0 : nil } }

    func current() async throws -> Value {
        if let ready { return ready }
        let task = obtaining ?? Task { [obtain] in try await obtain() }
        obtaining = task
        defer { obtaining = nil }
        let fresh = try await task.value
        value = fresh
        return fresh
    }
}

extension OwnerConfirmed where Value == ConnectionIdentity {
    /// 连接用的证书只放在内存里，半天有效，快过期时重新签一张。
    static func connection(issue: @escaping @Sendable () async throws -> ConnectionIdentity) -> OwnerConfirmed {
        OwnerConfirmed(isUsable: { $0.validUntil.timeIntervalSinceNow > 600 }, obtain: issue)
    }
}

/// 解锁过的长期身份，过几分钟就要重新确认。
struct UnlockedIdentity: Sendable {
    var identity: DeviceIdentity
    var at = ContinuousClock.now
}

extension OwnerConfirmed where Value == UnlockedIdentity {
    /// 刚确认过的几分钟内不再问，配对完接着连接不用按两次。
    static func identity(lasting: Duration = .seconds(300), unlock: @escaping @Sendable () async throws -> DeviceIdentity) -> OwnerConfirmed {
        OwnerConfirmed(isUsable: { ContinuousClock.now - $0.at < lasting }, obtain: { UnlockedIdentity(identity: try await unlock()) })
    }
}

extension LinkError {
    /// 弹了框，人没有确认。
    static let ownerDeclined = LinkError.identity(String(localized: "没有确认是你本人"))
    /// 要弹框才能接着做，可是没有人点，所以没弹。
    static let ownerNeeded = LinkError.identity(String(localized: "连了半天，要再确认一次是你本人。重新连接一次就好"))
}

extension DeviceIdentity {
    /// 主控端取出自己的长期身份，第一次用时新建。
    /// - Parameter onConfirmed: 刚按完指纹就调。那台 Mac 正锁着的话，同一次指纹还能拿来解锁。
    static func unlock(at url: URL, onConfirmed: (OwnerConfirmation) -> Void = { _ in }) async throws -> DeviceIdentity {
        let context = LAContext()
        do {
            guard try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: String(localized: "连接你的另一台 Mac")) else { throw LinkError.ownerDeclined }
        } catch let error as LAError {
            throw switch error.code {
            case .userCancel, .userFallback, .systemCancel, .appCancel, .authenticationFailed: LinkError.ownerDeclined
            default: LinkError.identity(error.localizedDescription)
            }
        }
        onConfirmed(OwnerConfirmation(context: context))
        return try loadOrReplace(at: url, authentication: context)
    }

    /// 存着的身份在这台 Mac 上用不了，就换一个新的。留着它，哪一台都连不上，也配不了对；换了以后，它们会说要重新配对。
    static func loadOrReplace(at url: URL, requiresPresence: Bool = true, authentication: LAContext? = nil) throws -> DeviceIdentity {
        func load(_ url: URL) throws -> DeviceIdentity { try loadOrCreate(at: url, requiresPresence: requiresPresence, authentication: authentication) }
        do { return try load(url) } catch let error as LinkError where error == .foreignIdentity(at: url) {
            let next = url.appendingPathExtension("new")
            defer { try? FileManager.default.removeItem(at: next) }
            let fresh = try load(next)
            // 新的签得了名，原来的再试一次还是不行，才是真的用不了。换错了，每一台都要重新配对。
            if let stored = try? load(url) { return stored }
            try PrivateFile.write(Data(contentsOf: next), to: url)
            return fresh
        }
    }
}

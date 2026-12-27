import CryptoKit
@testable import PeaceDeskControlKit
import Foundation
import LocalAuthentication
import Synchronization

/// 安全芯片和指纹框的替身：钥匙是软件的，什么框都不弹，只数问了本人几次。
final class StandInOwner: Sendable {
    private struct State {
        var timesAsked = 0, timesOpened = 0
        var refusal: LAError.Code?, isAway = false, isForgotten = false
    }
    private let state = Mutex(State())

    /// 弹过几次指纹框。
    var timesAsked: Int { state.withLock { $0.timesAsked } }
    /// 用私钥取过几次密码。
    var timesOpened: Int { state.withLock { $0.timesOpened } }
    /// 弹出框以后不按指纹，点了别的。
    var refusal: LAError.Code? {
        get { state.withLock { $0.refusal } }
        set { state.withLock { $0.refusal = newValue } }
    }
    /// 框一直开着，没有人理。
    var isAway: Bool {
        get { state.withLock { $0.isAway } }
        set { state.withLock { $0.isAway = newValue } }
    }
    /// 连接时按的那次指纹，取密码时系统不认。
    var isForgotten: Bool {
        get { state.withLock { $0.isForgotten } }
        set { state.withLock { $0.isForgotten = newValue } }
    }

    var system: SavedPasswords.System {
        .init(makeKey: {
            let key = P256.KeyAgreement.PrivateKey()
            return (key.rawRepresentation, key.publicKey)
        }, agree: { [self] key, temporaryKey, confirmation in
            if confirmation.context.interactionNotAllowed, isForgotten { throw LAError(.notInteractive) }
            state.withLock { $0.timesOpened += 1 }
            return try P256.KeyAgreement.PrivateKey(rawRepresentation: key).sharedSecretFromKeyAgreement(with: temporaryKey)
        }, confirmOwner: { [self] _ in
            state.withLock { $0.timesAsked += 1 }
            while isAway { do { try await Task.sleep(for: .milliseconds(5)) } catch { throw LAError(.appCancel) } }
            if let refusal { throw LAError(refusal) }
            return OwnerConfirmation(context: LAContext())
        })
    }
}

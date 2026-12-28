import PeaceDeskCore
import SwiftUI

/// 遮住那台 Mac 的屏幕：现在遮着没有，以后连上要不要自动遮。
public struct RemoteScreenCover: Equatable, Sendable {
    /// 它说现在遮着。
    public var isOn = false
    /// 以后每次连上都自动遮，按那台 Mac 记着。nil 是一次都没遮成过。
    public var isAutomatic: Bool?
    /// 人刚点了要遮，它还没说成没成。
    public var isAwaited = false
    /// 人要它遮着，它为什么没遮住。遮上了，或者人说不用遮了，才没有。
    public var failure: ScreenCoverFailure?
    /// 人点过几次要遮。它自己重试的不算。
    var requests = 0

    public init() {}
}

extension RemoteSessionModel {
    /// 人点的。成没成，等那台 Mac 说。
    public func coverScreen(_ covers: Bool) {
        screenCover.isAwaited = covers
        if covers {
            screenCover.requests += 1
        } else {
            screenCover.failure = nil
            coverAutomatically(false)
        }
        perform(.coverScreen(covers))
    }

    /// 那台 Mac 说遮着没有。刚连上时说一次，以后变了再说。
    func screenCoverChanged(to state: ScreenCoverState) {
        let wasOn = screenCover.isOn, isAwaited = screenCover.isAwaited
        screenCover.isOn = state == .on
        // 刚连上，或者断线那会儿撤掉的：人要它遮着，就再遮上。人自己关掉的，两样都不是。
        if state == .off, isAwaited || screenCover.isAutomatic == true {
            screenCover.isAwaited = true
            return perform(.coverScreen(true))
        }
        screenCover.isAwaited = false
        switch state {
        case .on:
            screenCover.failure = nil
            if !wasOn { notice = screenCover.isAutomatic == nil ? String(localized: "那边的人看到黑屏，按不动键盘鼠标；断开后会锁屏。") : String(localized: "那台 Mac 的屏幕遮住了") }
            if isAwaited { coverAutomatically(true) }
        // 别的主控端遮的，这边只是接着用。
        case .off: if wasOn, screenCover.isAutomatic == nil { coverFailed(.interrupted) }
        case .takenBack: coverFailed(.takenBackRecently)
        case .failed(let failure): coverFailed(failure)
        }
    }

    /// 人以为它遮着，其实敞着：一直说到遮上，或者人关掉。没遮上也不改「以后自动遮」，人没说不要。
    private func coverFailed(_ failure: ScreenCoverFailure) {
        screenCover.failure = failure
        // 小窗里不说要人动手的事，可盯着小窗的人也该知道。
        if isMini { notice = RemoteTip.notCovered }
    }

    private func coverAutomatically(_ isAutomatic: Bool) {
        guard screenCover.isAutomatic != isAutomatic else { return }
        screenCover.isAutomatic = isAutomatic
        perform(.rememberScreenCover(isAutomatic))
    }
}

extension RemoteTip {
    static let notCovered = String(localized: "那台 Mac 的屏幕没遮住")

    /// 人要它遮着，它没遮住。没这回事就是 nil。
    @MainActor init?(aboutCoverOf model: RemoteSessionModel) {
        let cover = model.screenCover
        guard let failure = cover.failure else { return nil }
        self.init(id: .screenNotCovered(cover.requests), symbol: "eye.trianglebadge.exclamationmark", title: Self.notCovered,
                  detail: cover.isAwaited ? String(localized: "正在再试…") : failure.explanation(onHost: model.hostSystem, controlsOnlyChosenApps: model.controlsOnlyChosenApps),
                  // 没锁着，桌面正敞着，等不得。
                  cutsIn: model.screen == .unlocked,
                  // 刚被收回的过一阵才行，现在点了也没用。
                  buttons: cover.isAwaited || failure == .takenBackRecently ? [] : [RemoteStatus.Button(title: String(localized: "再试一次")) { model.coverScreen(true) }])
    }
}

private extension ScreenCoverFailure {
    /// 为什么没遮住，怎么才行。说不出原因的是 nil。
    /// - Parameter system: 那台 Mac 报来的「Mac mini · macOS 26.4」。
    func explanation(onHost system: String, controlsOnlyChosenApps: Bool) -> String? {
        switch self {
        case .passwordNotImmediate: String(localized: "它锁屏后不会马上要密码。在它的「系统设置 → 锁定屏幕」里把「需要密码」改成「立即」。")
        case .passwordUnknown: String(localized: "没查到它锁屏后要不要密码。")
        case .accessibilityDenied: String(localized: "\(Wording.howToAllowControl(onHost: system, controlsOnlyChosenApps: controlsOnlyChosenApps))。")
        case .inputNotBlocked: String(localized: "挡不住它的键盘鼠标。")
        case .pictureNotExcluded: String(localized: "遮上的话，这边也只看得到黑屏。")
        case .takenBackRecently: String(localized: "那边的人刚把屏幕收回去，过 10 分钟才能再遮。")
        default: nil
        }
    }
}

/// 「更多」里的一项。勾着就是现在遮着，点了没成的话勾不上，另外说为什么。
struct ScreenCoverToggle: View {
    let model: RemoteSessionModel

    var body: some View {
        if model.abilities.contains(.coversScreen) {
            Toggle("遮住那台 Mac 的屏幕", isOn: Binding { model.screenCover.isOn } set: { model.coverScreen($0) })
            // 一直遮不上的话，上面那一项总是没勾着，点它只会再试一次。得有地方说「算了」。
            if model.screenCover.isAutomatic == true, model.screenCover.failure != nil {
                Button("连上时不再自动遮") { model.coverScreen(false) }
            }
        }
    }
}

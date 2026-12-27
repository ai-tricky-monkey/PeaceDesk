import AppKit
import PeaceDeskLink
import Observation

/// 从一台 Mac 的「⋯」里打开的小窗口。
enum HostSheet: Hashable, Identifiable {
    case rename(DeviceID), addresses(DeviceID), emergency(DeviceID)
    /// 这一张是系统的提醒。
    case remove(DeviceID)
    /// 那台上的 PeaceDeskHost 旧了，从这边更新不了。
    case howToUpdate
    var id: Self { self }
}

/// 「我的 Mac」窗口里现在摆的是哪一页。
enum DevicesPage {
    /// 一台都没有。
    case searching
    /// 只有一台，放在正中间。
    case card
    case list
    /// 配对，一步一步走。
    case pairing
}

/// 「我的 Mac」窗口自己的状态，模型里没有的那些。
@MainActor @Observable final class DevicesWindowState {
    let model: ControllerModel
    private let isAppInFront: () -> Bool
    var sheet: HostSheet?
    /// 配对停在填地址这一步。之后走到哪看 `model.pairing`。
    private(set) var isAskingAddress = false
    var typedAddress = ""
    /// 从附近挑来配对的那台。用地址配对时，数字出来之前不知道是谁。
    private(set) var chosen: NearbyHost?
    /// 这台 Mac 自己连没连着私有网络。窗口到最前面时看一眼。
    var isOnPrivateNetwork = true
    /// 刚点的快捷网址为什么没连上。人看过、切走了就收起来。
    var linkProblem: String?

    init(model: ControllerModel, isAppInFront: @escaping () -> Bool = { NSApp.isActive }) {
        self.model = model
        self.isAppInFront = isAppInFront
    }

    /// 附近还没配对过的。同一台可能从两块网卡上各报来一次，只算一台。
    var strangers: [NearbyHost] {
        var seen = Set(model.hosts.map(\.id))
        return model.nearby.filter { seen.insert($0.id).inserted }
    }

    func isNearby(_ id: DeviceID) -> Bool { model.nearby.contains { $0.id == id } }

    func standing(of host: SavedHost) -> HostStanding { HostStanding(host, session: model.sessions[host.id], isNearby: isNearby(host.id), reach: model.reach[host.id]) }

    var page: DevicesPage {
        if isAskingAddress || model.pairing != .notStarted { return .pairing }
        return switch (model.hosts.count, strangers.count) {
        case (0, 0): .searching
        case (1, _), (0, 1): .card
        default: .list
        }
    }

    /// 和附近的一台配对，不用填地址。
    func pair(with neighbour: NearbyHost) {
        (chosen, isAskingAddress) = (neighbour, false)
        model.perform(.startPairingNearby(neighbour.id))
    }

    /// 它没在附近出现，只能填地址。
    func pairByAddress(_ address: String = "") {
        closePairing()
        (typedAddress, isAskingAddress) = (address, true)
    }

    /// 每次配对只能试一次，没成就要重新来。
    func pairAgain() {
        if let chosen { pair(with: chosen) } else { pairByAddress(typedAddress) }
    }

    /// 那台一直没开始配对，再等一轮。
    func keepWaiting() {
        if let chosen { pair(with: chosen) } else { model.perform(.startPairing(address: typedAddress)) }
    }

    /// 两边都点过「一致」，人还在用这个应用：他要的就是连上，不用再点一次。应用不在最前面时，留一页等他回来点。
    func connectIfPairedInFront() {
        if case .paired(let id, _) = model.pairing, isAppInFront() { connect(toPaired: id) }
    }

    func connect(toPaired id: DeviceID) {
        closePairing()
        model.perform(.connect(id))
    }

    /// 配好了，或者不配了。
    func closePairing() {
        (chosen, isAskingAddress) = (nil, false)
        if model.pairing != .notStarted { model.perform(.closePairing) }
    }
}

import PeaceDeskCore
import PeaceDeskLink
import Foundation
import Network

/// 主控端的配对：连上被控机打开的配对窗口，核对数字，两边都点了一致才记住它。
@MainActor final class ControllerPairingDesk {
    /// 那台还没开始配对时连不上，隔一会儿再试。
    struct Patience {
        var betweenAttempts = Duration.seconds(2)
        var untilGivingUp = Duration.seconds(600)
    }

    private let name: String
    /// 取出长期身份。要本人按触控 ID。
    private let identity: @Sendable () async throws -> DeviceIdentity
    private let port: UInt16
    private let patience: Patience
    private let onChange: (ControllerPairing) -> Void
    private let onPaired: (PairedPeer, _ address: String) throws -> Void

    private(set) var state = ControllerPairing.notStarted { didSet { if state != oldValue { onChange(state) } } }
    /// 正在反复试的那条连接。
    private var reaching: Task<PairingAttempt, Error>?
    private var attempt: PairingAttempt?
    private var address = ""
    private var round = 0

    init(name: String, port: UInt16 = LinkPorts.pairing, patience: Patience = .init(), identity: @escaping @Sendable () async throws -> DeviceIdentity,
         onChange: @escaping (ControllerPairing) -> Void, onPaired: @escaping (PairedPeer, _ address: String) throws -> Void) {
        self.name = name
        self.port = port
        self.patience = patience
        self.identity = identity
        self.onChange = onChange
        self.onPaired = onPaired
    }

    /// - Parameter typed: 人填的，或附近那台 Mac 自己报的。它没报、或刚从列表里消失时是 nil。
    func start(address typed: String?) async {
        close()
        let round = round
        guard let typed else { return fail(String(localized: "不知道它的地址。照那台 Mac 上显示的地址填一个")) }
        guard let host = HostAddress(typed), host.port == nil else { return fail(String(localized: "地址写得不对。填 IP、「名字.local」或私有网络里的名字，后面不带冒号和数字")) }
        // 自己和自己配成了会马上连过去：鼠标一进画面就被甩到屏幕边上，点一下点到了别处，按一个键没完没了地重复。
        guard !LocalNetwork.addresses().contains(host.host) else { return fail(String(localized: "这是这台 Mac 自己的地址。在另一台 Mac 上装 PeaceDeskHost，再填那台显示的地址")) }
        let endpoint = host.endpoint(defaultPort: port)
        address = host.host
        state = .confirmingOwner
        do {
            let identity = try await identity()
            // 等指纹的时候可能已经点了取消。配对窗口只能用一次，不能再连过去把它用掉。
            guard round == self.round else { return }
            state = .connecting(address: address)
            // 人多半正往那台走。这台没人碰，过两分钟自己睡了，那边开始了也接不上。
            let awake = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: String(localized: "正在等另一台 Mac 开始配对"))
            defer { ProcessInfo.processInfo.endActivity(awake) }
            let reaching = Task { [name, patience] in
                try await PairingAttempt.start(to: endpoint, identity: identity, name: name, waitingUpTo: patience.untilGivingUp, retryingEvery: patience.betweenAttempts)
            }
            self.reaching = reaching
            let attempt = try await reaching.value
            guard round == self.round else { return attempt.cancel() }
            self.attempt = attempt
            state = .comparing(code: attempt.code.digits, hostName: attempt.peer.name)
        } catch {
            guard round == self.round else { return }
            switch error {
            case LinkError.localNetworkDenied, LinkError.identity: fail(error.localizedDescription)
            case LinkError.notListening: finish(.gaveUpWaiting)
            // 还没连过去，比如硬盘满了，新的身份存不下来。
            case _ where state == .confirmingOwner: fail(String(localized: "取不出这台 Mac 的身份：\(error.localizedDescription)"))
            default: fail(String(localized: "连到一半断开了，没有配对"))
            }
        }
    }

    func answer(matches: Bool) async {
        guard case .comparing(_, let host) = state, let attempt else { return }
        let round = round
        if matches { state = .waitingForOther(hostName: host) }
        let isAgreed = (try? await attempt.confirm(matches)) ?? false
        guard round == self.round else { return }
        guard matches else { return fail(String(localized: "数字不一致，没有配对。如果两边看到的数字确实不同，说明有别的机器夹在中间，换个网络再配对")) }
        guard isAgreed else { return fail(String(localized: "那台 Mac 上没有确认，没有配对")) }
        do { try onPaired(attempt.peer, address) } catch { return fail(String(localized: "配对成功但没能保存：\(error.localizedDescription)")) }
        // 配好就要连过去。
        await attempt.waitUntilRemembered()
        guard round == self.round else { return }
        finish(.paired(attempt.peer.id, hostName: host))
    }

    func close() { finish(.notStarted) }

    private func fail(_ reason: String) { finish(.failed(reason: reason)) }

    private func finish(_ last: ControllerPairing) {
        round += 1
        reaching?.cancel()
        reaching = nil
        attempt?.cancel()
        attempt = nil
        state = last
    }
}

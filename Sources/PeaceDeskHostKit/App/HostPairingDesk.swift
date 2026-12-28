import PeaceDeskCore
import PeaceDeskLink
import PeaceDeskListener
import Foundation

/// 被控端的配对：打开一个两分钟的窗口，和第一台连进来的 Mac 核对数字，两边都点了一致才记住它。
@MainActor final class HostPairingDesk {
    static let openFor: TimeInterval = 120

    private let identity: DeviceIdentity
    private let peers: PeerStore
    private let name: String
    private let port: UInt16
    private let isLoopbackOnly: Bool
    private let onChange: (HostPairing) -> Void

    private(set) var state = HostPairing.closed { didSet { if state != oldValue { onChange(state) } } }
    private var window: PairingWindow?
    private var attempt: PairingAttempt?
    private var deadline: Task<Void, Never>?
    /// 每次打开加一，上一次窗口迟到的结果据此作废。
    private var round = 0

    init(identity: DeviceIdentity, peers: PeerStore, name: String, port: UInt16 = LinkPorts.pairing, isLoopbackOnly: Bool = false, onChange: @escaping (HostPairing) -> Void) {
        self.identity = identity
        self.peers = peers
        self.name = name
        self.port = port
        self.isLoopbackOnly = isLoopbackOnly
        self.onChange = onChange
    }

    /// 返回实际监听的端口。
    @discardableResult
    func open(for duration: TimeInterval = openFor) async -> UInt16? {
        close()
        round += 1
        let round = round
        do {
            let window = try PairingWindow(identity: identity, name: name, port: port, loopbackOnly: isLoopbackOnly)
            self.window = window
            let port = try await window.open { [weak self] result in Task { @MainActor in self?.met(result, round: round, answeredWithin: duration) } }
            guard round == self.round else { return nil }
            state = .waiting(until: Date(timeIntervalSinceNow: duration))
            giveUp(after: duration)
            return port
        } catch {
            if round == self.round { fail(String(localized: "现在开始不了：\(error.localizedDescription)")) }
            return nil
        }
    }

    func answer(matches: Bool) async {
        guard case .comparing(_, let device) = state, let attempt else { return }
        let round = round
        if matches { state = .waitingForOther(deviceName: device) }
        let isAgreed = (try? await attempt.confirm(matches)) ?? false
        guard round == self.round else { return }
        guard matches else { return fail(String(localized: "数字不一致，没有配对。两边看到的数字要是真的不同，说明中间有别人，换个网络再配对。")) }
        guard isAgreed else { return fail(String(localized: "那台 Mac 没有点「一致」。")) }
        do {
            try peers.add(attempt.peer)
            finish(.paired(deviceName: device))
        } catch { fail(String(localized: "配对成功了，但没能存下来：\(error.localizedDescription)")) }
    }

    func close() { finish(.closed) }

    private func met(_ result: Result<PairingAttempt, Error>, round: Int, answeredWithin duration: TimeInterval) {
        guard round == self.round, case .waiting = state else {
            if case .success(let late) = result { late.cancel() }
            return
        }
        switch result {
        case .success(let attempt):
            self.attempt = attempt
            state = .comparing(code: attempt.code.digits, deviceName: attempt.peer.name)
            // 快等满了才连上的，也要来得及在两台上都点。窗口这时已经关了，没有多给别人机会。
            giveUp(after: duration)
        case .failure:
            fail(String(localized: "有一台连了上来，但没有配完。"))
        }
    }

    private func giveUp(after duration: TimeInterval) {
        deadline?.cancel()
        deadline = Task { [weak self] in
            try? await Task.sleep(for: .seconds(duration))
            guard !Task.isCancelled else { return }
            self?.timeOut()
        }
    }

    private func timeOut() {
        if case .waiting = state { finish(.nobodyCame) } else { fail(String(localized: "等得太久，没有确认。")) }
    }

    private func fail(_ reason: String) { finish(.failed(reason: reason)) }

    private func finish(_ last: HostPairing) {
        round += 1
        deadline?.cancel()
        deadline = nil
        window?.close()
        window = nil
        attempt?.cancel()
        attempt = nil
        state = last
    }
}

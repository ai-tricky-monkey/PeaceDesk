import PeaceDeskLink
import Foundation
import Network

/// 同时试一台被控机的所有地址，先通的先用。同一局域网的优先：绕私有网络会慢，还可能被限速。
struct HostDialer: Sendable {
    struct Candidate: Equatable, Sendable {
        var endpoint: NWEndpoint
        /// 在局域网里发现的，不是手填的。
        var isNearby: Bool
    }

    /// 别的地址先通了，再等局域网这么久。
    var nearbyHeadStart = Duration.milliseconds(200)
    var dial: @Sendable (NWEndpoint) async throws -> SecureChannel
    /// 一个都没连上时，各个地址分别是为什么。
    var onFailure: @Sendable ([NWEndpoint: LinkError]) -> Void = { _ in }

    func connect(to candidates: [Candidate]) async throws -> SecureChannel {
        guard !candidates.isEmpty else { throw LinkError.closed }
        return try await withThrowingTaskGroup(of: Event.self) { group in
            for candidate in candidates {
                group.addTask { [dial] in
                    do { return .connected(try await dial(candidate.endpoint), isNearby: candidate.isNearby) } catch {
                        return .failed(error as? LinkError ?? .closed, candidate)
                    }
                }
            }
            var fallback: SecureChannel?, failures: [NWEndpoint: LinkError] = [:]
            var nearbyLeft = candidates.filter(\.isNearby).count
            func finish(with channel: SecureChannel) async -> SecureChannel {
                group.cancelAll()
                if let fallback, fallback !== channel { fallback.close() }
                // 几乎同时连上的也要关掉，否则被控端会以为又来了一次会话。
                while let event = try? await group.next() { if case .connected(let extra, _) = event { extra.close() } }
                return channel
            }
            while let event = try await group.next() {
                switch event {
                case .connected(let channel, let isNearby):
                    if isNearby || nearbyLeft == 0 { return await finish(with: channel) }
                    guard fallback == nil else {
                        channel.close()
                        continue
                    }
                    fallback = channel
                    group.addTask { [nearbyHeadStart] in
                        try? await Task.sleep(for: nearbyHeadStart)
                        return .headStartOver
                    }
                case .failed(let error, let candidate):
                    failures[candidate.endpoint] = error
                    if candidate.isNearby { nearbyLeft -= 1 }
                    if nearbyLeft == 0, let fallback { return await finish(with: fallback) }
                case .headStartOver:
                    if let fallback { return await finish(with: fallback) }
                }
            }
            onFailure(failures)
            throw Self.mostTelling(Array(failures.values))
        }
    }

    private enum Event: Sendable {
        case connected(SecureChannel, isNearby: Bool)
        case failed(LinkError, Candidate)
        case headStartOver
    }

    /// 几个地址失败的原因不同时，说最能指导人怎么做的那个。
    static func mostTelling(_ failures: [LinkError]) -> LinkError {
        func rank(_ error: LinkError) -> Int {
            switch error {
            case .refused: 0
            case .localNetworkDenied: 1
            case .wrongDevice: 2
            case .notListening: 3
            case .timedOut: 4
            default: 5
            }
        }
        return failures.min { rank($0) < rank($1) } ?? .closed
    }
}

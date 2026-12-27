import PeaceDeskMedia
import Foundation
import Synchronization

/// 一个远程窗口的声音。打开声音设备可能要几百毫秒，所以在自己的队列上开关，不卡住界面。
final class RemoteSound: Sendable {
    private let player: AudioStreamPlayer
    private let onFailure: @Sendable (any Error) -> Void
    private let queue = DispatchQueue(label: "peacedesk.sound.switch", qos: .userInitiated)
    private let isWanted = Mutex(false)

    init(player: AudioStreamPlayer, onFailure: @escaping @Sendable (any Error) -> Void) {
        self.player = player
        self.onFailure = onFailure
    }

    /// 任何线程都能调。
    func receive(_ packet: [UInt8], at time: UInt64) { player.receive(packet, at: time) }

    /// 可以反复调，没变化就什么都不做。打不开时算作没开，下次再调会重试。
    func setPlaying(_ wanted: Bool) {
        guard isWanted.withLock({ exchange(&$0, with: wanted) }) != wanted else { return }
        queue.async { [self] in
            guard wanted else { return player.stop() }
            do { try player.start() } catch {
                isWanted.withLock { $0 = false }
                onFailure(error)
            }
        }
    }

    /// 声音到达后大约隔多久放出来，没在放时是 nil。
    var bufferedMilliseconds: Double? {
        let buffered = player.stats.bufferedMilliseconds
        return buffered > 0 ? buffered : nil
    }
}

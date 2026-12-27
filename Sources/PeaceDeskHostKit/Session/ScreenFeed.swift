import PeaceDeskCore
import PeaceDeskLink
import PeaceDeskListener
import PeaceDeskMedia
import Foundation
import Synchronization

/// 多看的一块屏，只送画面。键鼠、光标、声音、锁屏和虚拟屏都归主会话，所以它怎么结束都不用锁屏、不用松键。
final class ScreenFeed: Sendable {
    private enum Event: Sendable {
        case request(StreamRequest)
        /// 定时看一眼，或者发送端想要的尺寸和帧率变了。
        case check
        case capture(CaptureState)
        case encoderFailed
        case channelClosed
    }

    private let services: HostServices
    private let session: HostSession
    private let patience: HostSession.Patience
    /// 实时线程写，这里读。
    private let heardAt: Atomic<UInt64>

    init(services: HostServices, session: HostSession, patience: HostSession.Patience) {
        (self.services, self.session, self.patience) = (services, session, patience)
        heardAt = Atomic(patience.now())
    }

    /// 一直送到通道关了，或者对方安静太久。返回时采集和编码都已经停下。
    func serve(_ channel: SecureChannel, _ opening: StreamRequest) async {
        // 端口由系统分。约定的那个归主会话，前后两次会话交替、它正好空着的时候也不能占。
        guard let display = opening.display, let local = channel.localAddress(port: 0) else { return }
        let remote = channel.remoteAddress(port: 0), secret = RealtimeLink.makeSecret(), isSameNetwork = remote.map(LocalNetwork.contains) ?? false
        guard let link = try? RealtimeLink.host(on: local, from: remote, secret: secret) else { return }
        defer { link.close() }
        guard (try? await channel.send(json: ScreenWelcome(realtimePort: link.localPort, realtimeSecret: secret))) != nil else { return }

        let (events, post) = AsyncStream<Event>.makeStream()
        let sender = VideoSender(link: link, settings: HostSession.settings(for: opening, isSameNetwork: isSameNetwork), makeEncoder: services.makeVideoEncoder,
                                 onDemand: { _ in post.yield(.check) }, onProblem: { _ in post.yield(.encoderFailed) })
        defer { sender.stop() }
        let capture = services.makeScreenCapture({ sender.submit($0) }, { state in
            if state != .running { sender.forgetPicture() }
            post.yield(.capture(state))
        })
        defer { capture.stop() }
        link.start { packet in
            self.heardAt.store(self.patience.now(), ordering: .relaxed)
            sender.handle(packet)
        }
        let reading = Task {
            while case .message(let data)? = try? await channel.receive() {
                if let request = SessionCoding.decode(StreamRequest.self, from: data) { post.yield(.request(request)) }
            }
            // 会话一结束就关通道。下面的循环可能正忙着，不等它，一张画面都不再送出去。
            link.close()
            post.yield(.channelClosed)
        }
        let ticking = Task { [patience] in
            while !Task.isCancelled {
                post.yield(.check)
                try? await Task.sleep(for: patience.checkInterval * 4)
            }
        }
        defer {
            reading.cancel()
            ticking.cancel()
        }

        var request = opening, target: CaptureTarget?, encodedFrames = 0
        var captureProblem: HostProblem?, isEncoderFailing = false, reported: [HostProblem] = []
        for await event in events {
            switch event {
            case .channelClosed:
                return
            case .request(let new):
                request = new
                sender.apply(HostSession.settings(for: new, isSameNetwork: isSameNetwork))
            case .capture(let state):
                captureProblem = switch state {
                case .running: nil
                case .recovering: .pictureRecovering
                case .failed(let problem): problem
                case .stoppedByPerson: .captureFailed
                }
            case .encoderFailed:
                isEncoderFailing = true
            case .check:
                if patience.now() >= heardAt.load(ordering: .relaxed) &+ patience.untilLost { return }
                let statistics = sender.statistics, now = LinkClock.now()
                if statistics.frames > encodedFrames { isEncoderFailing = false }
                if let since = statistics.encodingSince, now > since, now - since >= patience.untilEncoderStuck { isEncoderFailing = true }
                encodedFrames = statistics.frames
            }

            // 锁屏熄灭时可能一块屏都没有，等它回来接着送。真拔掉了，由主控端来关。
            let screen = services.displays.displays().first { $0.id == display }, demand = sender.captureDemand
            let wanted: CaptureTarget? = if request.isWatching, !session.isResting, let screen {
                CaptureTarget(display: display, maxWidth: demand.maxWidth, framesPerSecond: demand.framesPerSecond, wantsHDR: request.wantsHDR && screen.supportsHDR,
                              drawsCursor: session.drawsCursor.load(ordering: .relaxed))
            } else { nil }
            if wanted != target {
                target = wanted
                if let wanted {
                    capture.capture(wanted)
                } else {
                    capture.stop()
                    sender.forgetPicture()
                }
            }

            var problems: [HostProblem] = []
            if screen == nil { problems = [.noDisplay] } else if wanted == nil { captureProblem = nil } else {
                if let captureProblem { problems.append(captureProblem) }
                if isEncoderFailing { problems.append(.encoderFailed) }
            }
            guard problems != reported else { continue }
            reported = problems
            try? await channel.send(json: HostMessage.problems(problems))
        }
    }
}

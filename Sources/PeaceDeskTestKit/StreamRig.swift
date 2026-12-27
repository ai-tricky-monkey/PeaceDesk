import CoreVideo
import PeaceDeskControlKit
import PeaceDeskCore
import PeaceDeskHostKit
import PeaceDeskLink
import PeaceDeskListener
import PeaceDeskMedia
import Foundation
import Synchronization

/// 在本机把被控端和主控端的画面、键鼠链路接起来，中间夹一层假网络。画面是合成的，不录屏；键鼠交给替身，不真的注入。
public final class StreamRig: Sendable {
    public struct Options: Sendable {
        public var framesPerSecond: Int
        public var isLocal: Bool
        public var network: WeakNetwork.Conditions
        public var seed: UInt64
        /// 键鼠送到被控端之后交给谁。
        public var injector: (any InputInjecting)?

        public init(framesPerSecond: Int = 60, isLocal: Bool = true, network: WeakNetwork.Conditions = .init(), seed: UInt64 = 1, injector: (any InputInjecting)? = nil) {
            self.framesPerSecond = framesPerSecond
            self.isLocal = isLocal
            self.network = network
            self.seed = seed
            self.injector = injector
        }
    }

    /// 解码出来的一张画面。
    public struct Shown: Sendable {
        public var marker: Int
        public var at: UInt64
        /// 从送进发送端到解码完成。重复送的静止画面没有意义，为 nil。
        public var latency: UInt64?
        public var width: Int
    }

    public let network: WeakNetwork
    public let sender: VideoSender
    public let receiver: VideoReceiver
    public let input: InputSender
    private let hostLink: RealtimeLink
    private let controllerLink: RealtimeLink
    private let activity = LowLatencyActivity(reason: "画面链路测试")
    private let log: Log

    private final class Log: Sendable {
        struct State {
            var submitted: [Int: (at: UInt64, offset: Int)] = [:]
            var latest = 0
            var shown: [Shown] = []
            var lastPicture: CVPixelBuffer?
            var sent: Set<Int> = []
        }
        let state = Mutex(State())
    }

    public init(_ options: Options) throws {
        let secret = RealtimeLink.makeSecret(), log = Log()
        self.log = log
        hostLink = try RealtimeLink.host(on: SocketAddress(host: "127.0.0.1", port: 0)!, secret: secret)
        network = try WeakNetwork(to: hostLink.localPort, conditions: options.network, seed: options.seed)
        controllerLink = try RealtimeLink.controller(to: SocketAddress(host: "127.0.0.1", port: network.port)!, secret: secret)
        let sender = VideoSender(link: hostLink, settings: .init(framesPerSecond: options.framesPerSecond, isLocal: options.isLocal))
        let receiver = VideoReceiver(link: controllerLink, isLocal: options.isLocal) { picture in
            let marker = SyntheticScreen.marker(in: picture.frame.pixels)
            log.state.withLock { state in
                let isFirst = state.sent.insert(marker).inserted
                let submitted = state.submitted[marker]?.at
                state.shown.append(Shown(marker: marker, at: picture.decodedAt, latency: isFirst ? submitted.map { picture.decodedAt - $0 } : nil, width: picture.frame.width))
                state.lastPicture = picture.frame.pixels
            }
        }
        let input = InputSender(link: controllerLink), inputReceiver = options.injector.map { [hostLink] in InputReceiver(link: hostLink, injector: $0) }
        (self.sender, self.receiver, self.input) = (sender, receiver, input)
        hostLink.start { if !sender.handle($0) { _ = inputReceiver?.handle($0) } }
        controllerLink.start { if !receiver.handle($0) { input.handle($0) } }
    }

    public func stop() {
        input.stop()
        sender.stop()
        receiver.stop()
        network.stop()
        hostLink.close()
        controllerLink.close()
    }

    /// 送一帧。`marker` 每次换新画面加一。
    public func submit(_ screen: SyntheticScreen, offset: Int, changedShare: Double = 1) {
        let now = LinkClock.now()
        let marker = log.state.withLock { state -> Int in
            state.latest += 1
            state.submitted[state.latest] = (now, offset)
            return state.latest
        }
        var frame = screen.frame(offset: offset, marker: marker, capturedAt: now)
        frame.changedShare = changedShare
        sender.submit(frame)
    }

    /// 按固定帧率送画面。`motion` 返回滚动到哪一行，nil 表示这一刻画面没变。
    ///
    /// 给了几种尺寸时和真的采集一样，按发送端此刻的要求挑一种。从大到小排。
    public func play(_ screens: SyntheticScreen..., seconds: Double, framesPerSecond: Int = 60, motion: (_ index: Int, _ time: Double) -> Int?) {
        PreciseTiming.makeCurrentThreadRealtime()
        let start = LinkClock.now(), interval = 1_000_000 / Double(framesPerSecond)
        for index in 0..<Int(seconds * Double(framesPerSecond)) {
            PreciseTiming.sleep(until: start + UInt64(Double(index) * interval))
            guard let offset = motion(index, Double(index) / Double(framesPerSecond)) else { continue }
            let limit = screens.count > 1 ? sender.captureDemand.maxWidth ?? .max : .max, screen = screens.first { $0.width <= limit } ?? screens[screens.count - 1]
            submit(screen, offset: offset % max(1, screen.maxOffset))
        }
        PreciseTiming.sleep(until: start + UInt64(seconds * 1_000_000))
    }

    public var latestMarker: Int { log.state.withLock { $0.latest } }
    public var shown: [Shown] { log.state.withLock { $0.shown } }

    /// 屏幕上此刻这张画面和原图有多接近。
    public func currentQuality(comparedTo screen: SyntheticScreen) -> Double? {
        let (picture, marker, offset) = log.state.withLock { state -> (CVPixelBuffer?, Int, Int?) in
            let marker = state.shown.last?.marker ?? 0
            return (state.lastPicture, marker, state.submitted[marker]?.offset)
        }
        guard let picture, let offset else { return nil }
        return PictureQuality.luma(screen.frame(offset: offset, marker: marker, capturedAt: 0).pixels, picture)
    }

    /// 出现过的错误画面：编号没送过，或者比之前显示过的还旧。
    public var wrongPictures: Int {
        log.state.withLock { state in
            var newest = 0, wrong = 0
            for picture in state.shown {
                if state.submitted[picture.marker] == nil || picture.marker < newest { wrong += 1 }
                newest = max(newest, picture.marker)
            }
            return wrong
        }
    }

    /// 相邻两次「内容变了的画面」之间隔了多久，毫秒。
    public func gapsBetweenNewPictures(from start: UInt64 = 0) -> [Double] {
        var gaps: [Double] = [], newest = -1, last: UInt64?
        for picture in shown where picture.at >= start && picture.marker > newest {
            if let last { gaps.append(Double(picture.at - last) / 1_000) }
            last = picture.at
            newest = picture.marker
        }
        return gaps
    }
}

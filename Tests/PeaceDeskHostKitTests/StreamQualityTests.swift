import CoreVideo
import PeaceDeskCore
@testable import PeaceDeskHostKit
import PeaceDeskLink
@testable import PeaceDeskMedia
import Synchronization
import XCTest

/// 发送端按画质和网络换编码方式。编码器是替身，只记下每个会话按什么设置开的。
final class StreamQualityTests: XCTestCase {
    func testOnlyAHandPickedEconomicalIsKept() {
        for quality in StreamQuality.allCases {
            for isSameNetwork in [true, false] {
                let settings = HostSession.settings(for: StreamRequest(quality: quality), isSameNetwork: isSameNetwork)
                XCTAssertEqual(settings.staysEconomical, quality == .economical, "\(quality)")
            }
        }
    }

    /// 几块屏一起看时，前面的窗口最多 60 帧，后面的 30 帧。份额是对方说的，再离谱也不能把码率算到零或者撑破线路。
    func testFrameRateAndShareAreLimitedWhenSeveralScreensAreWatched() {
        func settings(_ framesPerSecond: Int, _ share: Double?) -> VideoSender.Settings {
            HostSession.settings(for: StreamRequest(framesPerSecond: framesPerSecond, share: share), isSameNetwork: true)
        }
        XCTAssertEqual(settings(120, nil), .init(framesPerSecond: 120, isLocal: true), "只看一块屏时和以前一样")
        XCTAssertEqual(settings(120, 0.7), .init(framesPerSecond: 60, isLocal: true, share: 0.7))
        XCTAssertEqual(settings(60, 0.3), .init(framesPerSecond: 30, isLocal: true, share: 0.3))
        XCTAssertEqual(settings(30, 0.7).framesPerSecond, 30, "人选了 30 就是 30")
        XCTAssertEqual([-1, 0, 0.01, 5, 1e300].map { settings(60, $0).share }, [0.1, 0.1, 0.1, 1, 1])
    }

    /// 占着七成的局域网也还是局域网：节奏照局域网的来，码率按份额算，换份额时不从头来。
    func testAShareOfTheLocalNetworkIsStillPacedLikeTheLocalNetwork() throws {
        let stream = try SenderRig(frameBytes: 100_000)
        stream.change(share: 0.7)
        XCTAssertTrue(stream.run { stream.sender.statistics.bitsPerSecond <= 56_000_000 && stream.spreads.count >= 5 })
        let front = stream.sender.statistics.bitsPerSecond
        XCTAssertGreaterThan(front, 30_000_000)
        let seen = stream.spreads.count
        XCTAssertTrue(stream.run { stream.spreads.count >= seen + 10 })
        XCTAssertLessThan(try XCTUnwrap(stream.spreads.dropFirst(seen).min()), 8_000, "100 KB 按在外面的节奏要发十几毫秒")
        stream.change(share: 0.3)
        XCTAssertTrue(stream.run { stream.sender.statistics.bitsPerSecond <= 24_000_000 })
        XCTAssertGreaterThan(stream.sender.statistics.bitsPerSecond, 12_000_000, "不能掉到下限再爬")
        XCTAssertEqual(stream.sessions.count, 1, "只换份额不用换会话，换一次就要发一张关键帧")
    }

    /// 在外面用「自动」时，发送端拿到的设置以前和「省流」一模一样。自动换成清晰以后再选「省流」，它以为什么都没变。
    func testChoosingEconomicalTakesEffectWithoutReconnecting() throws {
        let stream = try SenderRig()
        XCTAssertFalse(stream.sender.statistics.toleratesLoss)
        stream.chooseEconomical()
        XCTAssertTrue(stream.run { stream.sender.statistics.toleratesLoss })
        XCTAssertEqual(stream.sender.captureDemand.maxWidth, 2_560)
    }

    /// 同一局域网，但 Wi-Fi 弱到只剩几兆。换成省流以后还按局域网的下限 8 Mbps 发，线路一直是满的，一滚动画面就停住。
    func testEconomicalOnTheLocalNetworkGoesBelowTheLocalFloor() throws {
        let stream = try SenderRig()
        stream.chooseEconomical()
        XCTAssertTrue(stream.run { stream.sender.statistics.toleratesLoss })
        stream.flow = FlowReport(received: 30, lost: 15, queueDelay: 300_000, deliveredBitsPerSecond: 4_500_000)
        XCTAssertTrue(stream.run { stream.sender.statistics.bitsPerSecond < 5_000_000 }, "停在 \(stream.sender.statistics.bitsPerSecond)")
    }

    /// 弱 Wi-Fi 的缓冲装不下一口气发来的整张画面。换成省流以后要摊开来发，不能还用局域网的节奏。
    func testEconomicalOnTheLocalNetworkSpreadsEachPictureOut() throws {
        let stream = try SenderRig(frameBytes: 100_000)
        stream.chooseEconomical()
        XCTAssertTrue(stream.run { stream.spreads.count >= 5 })
        XCTAssertGreaterThan(try XCTUnwrap(stream.spreads.min()), 10_000, "100 KB 按 32 Mbps 发要二十几毫秒")
    }

    /// 码控和尺寸一起变，新尺寸的画面却要晚几十毫秒才到。以前先换码控、再换尺寸，连着发两张整屏的关键帧，头一张马上作废，弱线路上白卡一下。
    func testRateControlAndSizeAreSwitchedTogether() throws {
        // 机器太忙时，几张旧画面就把等的时间用完了，那一次不算。
        for _ in 0..<5 {
            let stream = try SenderRig(resizesAfter: 4)
            XCTAssertTrue(stream.run { stream.sessions.count == 1 })
            stream.chooseEconomical()
            XCTAssertTrue(stream.run { stream.sessions.last?.width == SenderRig.small.width })
            guard stream.resizing < .milliseconds(200) else { continue }
            XCTAssertEqual(stream.sessions.map(\.rateControl), [.fast, .lossTolerant])
            return
        }
        XCTFail("五次都太忙")
    }

    /// 被控机的屏幕本来就比要求的小时，不会有新尺寸的画面来。
    func testRateControlDoesNotWaitForeverForANewSize() throws {
        let stream = try SenderRig()
        XCTAssertTrue(stream.run { stream.sessions.count == 1 })
        stream.chooseEconomical()
        XCTAssertTrue(stream.run { stream.sessions.count == 2 })
        XCTAssertEqual(stream.sessions.last, EncoderSettings(width: SenderRig.large.width, height: SenderRig.large.height, framesPerSecond: 60, rateControl: .lossTolerant))
    }

    /// 那边正缺画面，反正要发一张关键帧，就马上用新的码控发，不等尺寸。
    func testMissingPictureIsNotKeptWaitingForANewSize() throws {
        let stream = try SenderRig(resizesAfter: 4)
        XCTAssertTrue(stream.run { stream.sessions.count == 1 })
        stream.need = .keyFrame(since: FrameID(0))
        stream.chooseEconomical()
        XCTAssertTrue(stream.run { stream.sessions.count == 2 })
        XCTAssertEqual(stream.sessions.last?.width, SenderRig.large.width)
        XCTAssertEqual(stream.sessions.last?.rateControl, .lossTolerant)
    }
}

/// 一个发送端，加上不断给它画面和回报的两头。
private final class SenderRig: @unchecked Sendable {
    static let large = (width: 64, height: 40), small = (width: 48, height: 30)

    let sender: VideoSender
    var flow = FlowReport(received: 40, lost: 0, queueDelay: 0, deliveredBitsPerSecond: 50_000_000)
    var need = RecoveryNeed.nothing
    /// 从要求换尺寸到新尺寸的画面送进来，过了多久。
    private(set) var resizing = Duration.zero

    private let host: RealtimeLink, controller: RealtimeLink, record: SessionRecord, arrivals: Arrivals
    private let resizesAfter: Int?
    private var oldFrames = 0, askedAt: ContinuousClock.Instant?

    /// - Parameter resizesAfter: 采集端再送几张旧尺寸的画面才跟上。nil 表示一直不变。
    init(resizesAfter: Int? = nil, frameBytes: Int = 400) throws {
        let secret = RealtimeLink.makeSecret(), record = SessionRecord(frameBytes: frameBytes), arrivals = Arrivals()
        host = try RealtimeLink.host(on: XCTUnwrap(SocketAddress(host: "127.0.0.1", port: 0)), secret: secret)
        controller = try RealtimeLink.controller(to: XCTUnwrap(SocketAddress(host: "127.0.0.1", port: host.localPort)), secret: secret)
        (self.record, self.arrivals, self.resizesAfter) = (record, arrivals, resizesAfter)
        let sender = VideoSender(link: host, settings: .init(framesPerSecond: 60, isLocal: true), makeEncoder: { settings, _ in record.open(settings) })
        self.sender = sender
        controller.start { arrivals.note($0) }
        host.start { sender.handle($0) }
    }

    deinit {
        sender.stop()
        controller.close()
        host.close()
    }

    var sessions: [EncoderSettings] { record.sessions }
    /// 收齐的每张画面，头一个包到最后一个包隔了多久，微秒。
    var spreads: [UInt64] { arrivals.spreads }

    func chooseEconomical() { sender.apply(.init(framesPerSecond: 60, isLocal: true, staysEconomical: true)) }
    func change(share: Double) { sender.apply(.init(framesPerSecond: 60, isLocal: true, share: share)) }

    /// 每 10 毫秒一张画面、一份回报，直到条件成立。
    func run(until isDone: () -> Bool) -> Bool {
        let deadline = Date(timeIntervalSinceNow: 5)
        while !isDone() {
            guard Date() < deadline else { return false }
            controller.send(.feedback(.init(epoch: UInt8(sessions.count), decoded: nil, need: need, flow: flow)))
            sender.submit(nextFrame())
            usleep(10_000)
        }
        return true
    }

    private func nextFrame() -> VideoFrame {
        var size = Self.large
        if let resizesAfter, sender.captureDemand.maxWidth != nil {
            if askedAt == nil { askedAt = .now }
            oldFrames += 1
            if oldFrames > resizesAfter {
                size = Self.small
                if oldFrames == resizesAfter + 1 { resizing = .now - askedAt! }
            }
        }
        var pixels: CVPixelBuffer?
        CVPixelBufferCreate(nil, size.width, size.height, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, nil, &pixels)
        return VideoFrame(pixels: pixels!, capturedAt: LinkClock.now())
    }
}

private final class Arrivals: Sendable {
    private struct Picture { var first: UInt64, packets = 0 }
    private struct State { var arriving: [FrameID: Picture] = [:], spreads: [UInt64] = [] }
    private let state = Mutex(State())
    var spreads: [UInt64] { state.withLock { $0.spreads } }

    func note(_ packet: RealtimeLink.Packet) {
        guard let header = packet.payload.withUnsafeBytes({ VideoPacketHeader($0) }) else { return }
        state.withLock {
            var picture = $0.arriving[header.frame] ?? Picture(first: packet.receivedAt)
            picture.packets += 1
            $0.arriving[header.frame] = picture
            if picture.packets == Int(header.dataShards) + Int(header.parityShards) { $0.spreads.append(packet.receivedAt - picture.first) }
        }
    }
}

private final class SessionRecord: Sendable {
    private let frameBytes: Int
    private let opened = Mutex<[EncoderSettings]>([])
    init(frameBytes: Int) { self.frameBytes = frameBytes }
    var sessions: [EncoderSettings] { opened.withLock { $0 } }

    func open(_ settings: EncoderSettings) -> any VideoEncoding {
        opened.withLock { $0.append(settings) }
        return HollowEncoder(settings: settings, frameBytes: frameBytes)
    }
}

/// 吐出来的每一帧都是空壳。
private struct HollowEncoder: VideoEncoding {
    let settings: EncoderSettings, frameBytes: Int
    func setBitRate(_ bitsPerSecond: Int) {}
    func encode(_ frame: VideoFrame, request: VideoEncoder.Request, completion: @escaping @Sendable (VideoEncoder.Output) -> Void) {
        let isRecovery = request.recovery != .none
        completion(.frame(EncodedVideo(bytes: [UInt8](repeating: 0, count: frameBytes), isKeyFrame: isRecovery, isRecoveryPoint: isRecovery, referenceToken: nil)))
    }
    func finish() {}
}

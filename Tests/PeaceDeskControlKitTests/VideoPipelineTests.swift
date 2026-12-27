import PeaceDeskControlKit
import PeaceDeskCore
import PeaceDeskHostKit
import PeaceDeskLink
import PeaceDeskListener
import PeaceDeskTestKit
import Synchronization
import XCTest

/// 整条画面链路：编码、切包、加密 UDP、假网络、组帧、解码。阈值放得很宽，严格的数字由 peacedesk-bench 负责。
final class VideoPipelineTests: XCTestCase {
    private static let screen = SyntheticScreen(width: 1_280, height: 800, pages: 4)

    private func makeRig(isLocal: Bool = true, network: WeakNetwork.Conditions = .init(), seed: UInt64 = 1) throws -> StreamRig {
        let rig = try StreamRig(.init(isLocal: isLocal, network: network, seed: seed))
        addTeardownBlock { rig.stop() }
        return rig
    }

    private func scroll(_ index: Int, _ time: Double) -> Int? { (index * 12) % Self.screen.maxOffset }

    private func wait(upTo seconds: Double, until condition: () -> Bool) -> Bool {
        let deadline = LinkClock.now() + UInt64(seconds * 1_000_000)
        while LinkClock.now() < deadline {
            if condition() { return true }
            usleep(5_000)
        }
        return condition()
    }

    func testCleanLinkShowsAlmostEveryPictureInOrder() throws {
        let rig = try makeRig()
        rig.play(Self.screen, seconds: 2, motion: scroll)
        XCTAssertTrue(wait(upTo: 1) { rig.shown.last?.marker == rig.latestMarker }, "最后一帧必须到")
        XCTAssertEqual(rig.wrongPictures, 0)
        // 机器很忙时来不及每张都编，但编出来的都要显示。
        let shown = Set(rig.shown.map(\.marker)).count, statistics = rig.sender.statistics
        XCTAssertGreaterThan(shown, 60)
        XCTAssertGreaterThanOrEqual(Double(shown), Double(statistics.frames - statistics.repeats) * 0.95)
        XCTAssertEqual(statistics.keyFrames, 1)
        XCTAssertEqual(rig.receiver.statistics.lostFrames, 0)
    }

    /// 只送一帧就停：系统不会再给新帧，画面要自己变清楚，变清楚后就不该再占用编码器和网络。
    func testStillPictureBecomesSharpThenGoesQuiet() throws {
        let rig = try makeRig()
        rig.submit(Self.screen, offset: 0)
        XCTAssertTrue(wait(upTo: 4) { (rig.currentQuality(comparedTo: Self.screen) ?? 0) > 40 }, "\(rig.currentQuality(comparedTo: Self.screen) ?? 0) dB")
        XCTAssertTrue(wait(upTo: 4) {
            let before = rig.sender.statistics.frames
            usleep(200_000)
            return rig.sender.statistics.frames == before
        })
    }

    /// 外出时整屏换内容要压低画质，好快点发完；打一个字这样的小改动不压，不然每个字都会先糊一下。
    func testOnlyLargeChangesAreMadeCoarseOnSlowLinks() throws {
        let rig = try makeRig(isLocal: false, network: .init(roundTrip: 40))
        rig.submit(Self.screen, offset: 0)
        func settle() -> Bool {
            wait(upTo: 5) {
                let before = rig.sender.statistics.frames
                usleep(200_000)
                return rig.shown.last?.marker == rig.latestMarker && rig.sender.statistics.frames == before
            }
        }
        XCTAssertTrue(settle())
        let first = rig.sender.statistics.coarse
        XCTAssertGreaterThan(first, 0, "第一张整屏都是新的")
        rig.submit(Self.screen, offset: 0, changedShare: 0.001)
        XCTAssertTrue(settle())
        XCTAssertEqual(rig.sender.statistics.coarse, first)
        rig.submit(Self.screen, offset: 900)
        XCTAssertTrue(settle())
        XCTAssertGreaterThan(rig.sender.statistics.coarse, first)
        XCTAssertGreaterThan(try XCTUnwrap(rig.currentQuality(comparedTo: Self.screen)), 40, "停下来以后要补清楚")
    }

    /// A8 的缩小版：停在哪一帧，对面就必须显示哪一帧。
    func testPictureNeverStaysOnAnOldFrameUnderLoss() throws {
        for (index, isLocal) in [true, false].enumerated() {
            let rig = try makeRig(isLocal: isLocal, network: .init(roundTrip: isLocal ? 4 : 40, loss: 0.05), seed: UInt64(index) + 7)
            for round in 0..<4 {
                rig.play(Self.screen, seconds: 0.4) { index, _ in ((round * 30 + index) * 12) % Self.screen.maxOffset }
                XCTAssertTrue(wait(upTo: 1) { rig.shown.last?.marker == rig.latestMarker }, "isLocal \(isLocal) 第 \(round) 次停在 \(rig.shown.last?.marker ?? 0)，应为 \(rig.latestMarker)")
            }
            XCTAssertEqual(rig.wrongPictures, 0)
        }
    }

    /// 线路突然变窄时会一下子缺几十个包。先回报再要重发，对方才来得及降速；反过来的话重发的包又会丢掉一半。
    func testFloodIsReportedBeforeAskingForResends() throws {
        for round in 0..<4 {
            let secret = RealtimeLink.makeSecret(), heard = Mutex<[RealtimeMessage]>([])
            let host = try RealtimeLink.host(on: XCTUnwrap(SocketAddress(host: "127.0.0.1", port: 0)), secret: secret)
            let controller = try RealtimeLink.controller(to: XCTUnwrap(SocketAddress(host: "127.0.0.1", port: host.localPort)), secret: secret)
            let receiver = VideoReceiver(link: controller, isLocal: false) { _ in }
            defer {
                receiver.stop()
                host.close()
                controller.close()
            }
            host.start { packet in if let message = try? RealtimeMessage(packet.payload) { heard.withLock { $0.append(message) } } }
            controller.start { receiver.handle($0) }
            XCTAssertTrue(wait(upTo: 2) { heard.withLock { $0.count > 3 } })
            // 错开和定时回报的相对位置。
            usleep(UInt32(round) * 12_000)
            let frame = OutgoingFrame(epoch: 1, id: FrameID(0), isRecoveryPoint: true, isKeyFrame: true, capturedAt: 0, bytes: [UInt8](repeating: 1, count: 120_000))
            let burst = try XCTUnwrap(FramePacketizer.packetize(frame, expectedLoss: 0))
            for index in 0..<5 { burst.withPacket(index) { _ = host.send($0) } }
            host.send(.ping(sentAt: LinkClock.now(), latestFrame: FrameID(0), epoch: 1))
            func firstRequest() -> (at: Int, all: [RealtimeMessage])? {
                heard.withLock { all in all.firstIndex { if case .resend = $0 { true } else { false } }.map { ($0, all) } }
            }
            XCTAssertTrue(wait(upTo: 1) { firstRequest() != nil })
            let request = try XCTUnwrap(firstRequest())
            let reported = request.all[..<request.at].reduce(0) { if case .feedback(let feedback) = $1 { $0 + Int(feedback.flow.received) } else { $0 } }
            XCTAssertEqual(reported, 6, "第 \(round) 次：要重发之前就该把收到的包都回报过")
        }
    }

    /// 被控端是真的，正在发一张静止的画面；主控端由测试一句一句地说，它自己只回探测包。
    private func makeStillSender(isLocal: Bool, deliver: @escaping @Sendable (RealtimeLink.Packet, VideoSender) -> Void = { $1.handle($0) }) throws
        -> (sender: VideoSender, report: (RecoveryNeed) -> Void, controller: RealtimeLink) {
        let secret = RealtimeLink.makeSecret()
        let host = try RealtimeLink.host(on: XCTUnwrap(SocketAddress(host: "127.0.0.1", port: 0)), secret: secret)
        let controller = try RealtimeLink.controller(to: XCTUnwrap(SocketAddress(host: "127.0.0.1", port: host.localPort)), secret: secret)
        let sender = VideoSender(link: host, settings: .init(framesPerSecond: 60, isLocal: isLocal))
        addTeardownBlock {
            sender.stop()
            host.close()
            controller.close()
        }
        host.start { deliver($0, sender) }
        controller.start { packet in
            guard case .ping(let sentAt, _, _)? = try? RealtimeMessage(packet.payload) else { return }
            controller.send(.pong(pingSentAt: sentAt, receivedAt: packet.receivedAt, sentAt: LinkClock.now()))
        }
        func report(_ need: RecoveryNeed) {
            controller.send(.feedback(.init(epoch: 1, decoded: nil, need: need, flow: .init(received: 1, lost: 0, queueDelay: 0, deliveredBitsPerSecond: 0))))
        }
        report(.nothing)
        sender.submit(Self.screen.frame(offset: 0, marker: 1, capturedAt: LinkClock.now()))
        XCTAssertTrue(wait(upTo: 2) { sender.statistics.keyFrames == 1 })
        return (sender, report, controller)
    }

    /// 原始像素的关键帧有两三 MB，丢掉一截的话重发也要几十毫秒。对方还在要缺的包就是没放弃，这时再补一张，一次丢包就换来连着两三张。
    func testKeyFrameStillBeingCompletedIsNotSentAgain() throws {
        // 机器很忙时这些包自己就会晚到几十毫秒，那时补一张没有错，所以最多试三次。
        for attempt in 1...3 {
            let (sender, report, controller) = try makeStillSender(isLocal: true)
            PreciseTiming.makeCurrentThreadRealtime()
            let start = LinkClock.now()
            for index in 0..<40 as Range<UInt64> {
                controller.send(.resend(epoch: 1, [ResendRequest(frame: FrameID(0), shards: [0, 1])]))
                report(.keyFrame(since: FrameID(0)))
                PreciseTiming.sleep(until: start + (index + 1) * 5_000)
            }
            let sent = sender.statistics.keyFrames
            if sent > 1, attempt < 3 { continue }
            XCTAssertEqual(sent, 1)
            XCTAssertTrue(wait(upTo: 1) {
                report(.keyFrame(since: FrameID(0)))
                return sender.statistics.keyFrames > sent
            }, "不再要缺的包，还说解不开，就是放弃了，要马上补一张")
            return
        }
    }

    /// 断档后补的那一帧照着更早的画面编，会让已经补清楚的静止画面糊回去（实测 2560 宽、5 Mbps 一直停在 35.7 dB）。要重新补，补完照样停下来。
    func testStillPictureIsRefinedAgainAfterARecovery() throws {
        for isLocal in [true, false] {
            let (sender, report, _) = try makeStillSender(isLocal: isLocal)
            func goesQuiet() -> Bool {
                var frames = 0, since: UInt64 = 0
                return wait(upTo: 5) {
                    report(.nothing)
                    if sender.statistics.frames != frames { (frames, since) = (sender.statistics.frames, LinkClock.now()) }
                    return LinkClock.now() > since + 200_000
                }
            }
            XCTAssertTrue(goesQuiet())
            let before = sender.statistics.frames
            XCTAssertTrue(wait(upTo: 1) {
                report(.refresh(since: FrameID(UInt32(before))))
                return sender.statistics.frames > before
            })
            XCTAssertTrue(goesQuiet(), "isLocal \(isLocal)")
            XCTAssertGreaterThan(sender.statistics.frames, before + 30, "isLocal \(isLocal)")
        }
    }

    /// 画面停着时的一份回报：没丢包，收到的很少。
    private func stillFeedback(queueDelay: UInt32, deliveredBitsPerSecond: UInt32 = 200_000) -> RealtimeMessage {
        .feedback(.init(epoch: 1, decoded: nil, need: .nothing, flow: .init(received: 3, lost: 0, queueDelay: queueDelay, deliveredBitsPerSecond: deliveredBitsPerSecond)))
    }

    /// 画面停着时网络抖了半秒，码率要马上回来，不然接着滚动的十几秒都是糊的。
    func testStillPictureGetsItsBitrateBackRightAfterADelaySpike() throws {
        let (sender, _, controller) = try makeStillSender(isLocal: true)
        // 只有打字那么多。再少的话排队就不算我们的，码率本来就不会大降。
        func report(queueDelay: UInt32, seconds: Double) {
            for _ in 0..<Int(seconds * 20) {
                controller.send(stillFeedback(queueDelay: queueDelay, deliveredBitsPerSecond: 800_000))
                usleep(50_000)
            }
        }
        report(queueDelay: 0, seconds: 2)
        let before = sender.statistics.bitsPerSecond
        report(queueDelay: 120_000, seconds: 0.5)
        XCTAssertLessThan(sender.statistics.bitsPerSecond, before / 2, "要真的降过，否则什么也没测到")
        report(queueDelay: 0, seconds: 1.5)
        XCTAssertGreaterThan(sender.statistics.bitsPerSecond, before * 4 / 5)
    }

    /// 路由从绕远的中继换成直连时，后发的回报会先到。迟到的那份说「正在排队」，说的是以前的路，照它降码率，画面就白白糊上一阵。
    func testReportOvertakenByANewerOneIsIgnored() throws {
        let late = Mutex<RealtimeLink.Packet?>(nil), isSwapped = Mutex(false)
        let (sender, _, controller) = try makeStillSender(isLocal: true) { packet, sender in
            if case .feedback(let feedback)? = try? RealtimeMessage(packet.payload), feedback.flow.queueDelay > 0 { return late.withLock { $0 = packet } }
            sender.handle(packet)
            guard let overtaken = late.withLock({ $0.take() }) else { return }
            sender.handle(overtaken)
            isSwapped.withLock { $0 = true }
        }
        let before = sender.statistics.bitsPerSecond
        controller.send(stillFeedback(queueDelay: 120_000))
        controller.send(stillFeedback(queueDelay: 0))
        XCTAssertTrue(wait(upTo: 1) { isSwapped.withLock { $0 } })
        // 统计每 50 ms 才刷新一次，马上去看，看到的还是以前的数。
        usleep(150_000)
        XCTAssertEqual(sender.statistics.bitsPerSecond, before)
    }

    /// 配过对的一方能送来任何数字。被控端因此崩掉的话，人在外面就断线了。
    func testAbsurdNumbersFromTheControllerDoNotCrashTheSender() throws {
        let numbers: [UInt32] = [0, 1, 1 << 31, .max], times: [UInt64] = [0, 3 << 61, 1 << 63, .max]
        for isLocal in [true, false] {
            let (sender, report, controller) = try makeStillSender(isLocal: isLocal)
            for number in numbers {
                for other in numbers {
                    let flow = FlowReport(received: number, lost: other, queueDelay: number, deliveredBitsPerSecond: other)
                    controller.send(.feedback(.init(epoch: 1, decoded: DecodedFrames(latest: FrameID(number), earlier: .max), need: .nothing, flow: flow)))
                    controller.send(.resend(epoch: 1, [ResendRequest(frame: FrameID(number), shards: [0, .max])]))
                }
            }
            for time in times { for other in times { controller.send(.pong(pingSentAt: time, receivedAt: other, sentAt: other)) } }
            XCTAssertTrue(wait(upTo: 2) {
                report(.keyFrame(since: FrameID(UInt32(sender.statistics.frames))))
                return sender.statistics.keyFrames > 1
            }, "isLocal \(isLocal)")
        }
    }

    func testPictureComesBackAfterAnOutage() throws {
        let rig = try makeRig(isLocal: false, network: .init(roundTrip: 40))
        rig.play(Self.screen, seconds: 1, motion: scroll)
        rig.network.conditions.isDown = true
        rig.play(Self.screen, seconds: 1, motion: scroll)
        try rig.network.changeControllerAddress()
        rig.network.conditions.isDown = false
        let back = LinkClock.now()
        rig.play(Self.screen, seconds: 1.5, motion: scroll)
        let first = try XCTUnwrap(rig.shown.first { $0.at > back }, "恢复后一直没有画面")
        XCTAssertLessThan(Double(first.at - back) / 1_000, 1_000)
        XCTAssertEqual(rig.wrongPictures, 0)
    }

    /// 局域网断了一下，重发补不回来。为恢复发的第一张画面就要能解开，不能先浪费一个来回。
    func testClearModeRecoversWithTheFirstFrameItSends() throws {
        let rig = try makeRig(network: .init(roundTrip: 4))
        for round in 0..<3 {
            rig.play(Self.screen, seconds: 0.4) { index, _ in ((round * 40 + index) * 12) % Self.screen.maxOffset }
            rig.network.conditions.isDown = true
            rig.play(Self.screen, seconds: 0.15) { index, _ in ((round * 40 + 24 + index) * 12) % Self.screen.maxOffset }
            rig.network.conditions.isDown = false
        }
        rig.play(Self.screen, seconds: 0.4, motion: scroll)
        XCTAssertTrue(wait(upTo: 1) { rig.shown.last?.marker == rig.latestMarker }, "最后一帧必须到")
        XCTAssertGreaterThan(rig.receiver.statistics.lostFrames, 0, "要真的丢掉过帧，否则什么也没测到")
        XCTAssertGreaterThan(rig.sender.statistics.keyFrames, 1)
        XCTAssertEqual(rig.receiver.statistics.decodeErrors, 0)
        XCTAssertEqual(rig.wrongPictures, 0)
    }

    func testChangingSizeSwitchesToTheNewPicture() throws {
        let rig = try makeRig(), small = SyntheticScreen(width: 960, height: 600, pages: 3)
        rig.play(Self.screen, seconds: 0.5, motion: scroll)
        rig.play(small, seconds: 0.5) { index, _ in (index * 12) % small.maxOffset }
        rig.play(Self.screen, seconds: 0.5, motion: scroll)
        XCTAssertTrue(wait(upTo: 1) { rig.shown.last?.marker == rig.latestMarker })
        XCTAssertEqual(Set(rig.shown.map(\.width)), [960, 1_280])
        XCTAssertEqual(rig.wrongPictures, 0)
        XCTAssertEqual(rig.receiver.statistics.decodeErrors, 0)
    }

    /// 120 帧时编码器里能有两帧。换了尺寸的那张要等前一张先出来，等的时候不能把它忘了：屏幕之后不再变的话，对面就一直停在旧画面上。
    func testThePictureAfterAResizeArrivesAt120FramesPerSecond() throws {
        let large = SyntheticScreen(width: 3_840, height: 2_160, pages: 1), small = SyntheticScreen(width: 1_920, height: 1_200, pages: 1)
        PreciseTiming.makeCurrentThreadRealtime()
        // 撞不撞得上要看编码多快，所以多试几次。
        for round in 1...6 {
            let rig = try StreamRig(.init(framesPerSecond: 120, isLocal: true))
            defer { rig.stop() }
            rig.submit(large, offset: 0)
            XCTAssertTrue(wait(upTo: 6) {
                let before = rig.sender.statistics.frames
                usleep(200_000)
                return !rig.shown.isEmpty && rig.sender.statistics.frames == before
            }, "要等它补清楚、不再发帧")
            let next = rig.latestMarker + 1
            var first = large.frame(offset: 0, marker: next, capturedAt: LinkClock.now()), second = small.frame(offset: 0, marker: next + 1, capturedAt: LinkClock.now() + 1)
            // 前一张只变了一点点，像光标闪了一下。
            (first.changedShare, second.changedShare) = (0.0005, 1)
            let start = LinkClock.now()
            rig.sender.submit(first)
            PreciseTiming.sleep(until: start + 6_500)
            rig.sender.submit(second)
            XCTAssertTrue(wait(upTo: 2) { rig.shown.last?.marker == next + 1 }, "第 \(round) 次停在第 \(rig.shown.last?.marker ?? 0) 张，应为第 \(next + 1) 张")
        }
    }

    /// 外出模式丢帧时应当用小的刷新帧恢复，而不是一次次发关键帧。
    func testTolerantModeRecoversWithoutKeyFrames() throws {
        let rig = try makeRig(isLocal: false, network: .init(roundTrip: 40, fade: (milliseconds: 150, share: 0.1)), seed: 3)
        rig.play(Self.screen, seconds: 5, motion: scroll)
        let sent = rig.sender.statistics
        XCTAssertTrue(sent.toleratesLoss)
        XCTAssertGreaterThan(rig.receiver.statistics.lostFrames, 0, "这组条件要真的丢掉过帧，否则什么也没测到")
        XCTAssertGreaterThan(sent.refreshes, 0)
        XCTAssertLessThan(sent.keyFrames, 6)
        XCTAssertEqual(rig.wrongPictures, 0)
        XCTAssertGreaterThan(Set(rig.shown.map(\.marker)).count, 120)
    }
}

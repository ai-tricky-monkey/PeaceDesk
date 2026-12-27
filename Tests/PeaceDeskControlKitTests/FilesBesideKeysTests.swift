import PeaceDeskControlKit
import PeaceDeskCore
@testable import PeaceDeskHostKit
import PeaceDeskLink
@testable import PeaceDeskShare
import PeaceDeskTestKit
import Foundation
import Synchronization
import XCTest

/// 一边看画面、打字，一边和那台 Mac 传文件：三样挤在同一条线路上排队，按下的键多久有回音，画面最长停多久。
///
/// 一条线路要跑一两分钟，平时跳过。要量时设 `PEACEDESK_MEASURE=1` 再跑，写几就量几遍，结果打印在日志里。同一个网络里每批传多少字节，由 `PEACEDESK_MEASURE_BYTES` 定。
/// 线路是假的，画面是软件编的：这些数只用来比较改之前和改之后，不等于真机上的。
final class FilesBesideKeysTests: XCTestCase {
    private var rounds = 1, batch = 100_000_000

    override func setUpWithError() throws {
        let environment = ProcessInfo.processInfo.environment, asked = environment["PEACEDESK_MEASURE"].flatMap(Int.init)
        try XCTSkipIf(asked == nil, "没设 PEACEDESK_MEASURE")
        rounds = asked ?? rounds
        batch = environment["PEACEDESK_MEASURE_BYTES"].flatMap(Int.init) ?? batch
    }

    // MARK: 私有网络，往返 40 毫秒，一直往那边传

    func testKeysOnTenMegabits() async throws { try await measureWithoutEnd(megabits: 10) }
    func testKeysOnTwentyMegabits() async throws { try await measureWithoutEnd(megabits: 20) }
    func testKeysOnAHundredMegabits() async throws { try await measureWithoutEnd(megabits: 100) }

    private func measureWithoutEnd(megabits: Double) async throws {
        for round in 1...rounds {
            let result = try await measure(Line(megabits: megabits, roundTrip: 40, isLocal: false), batches: [.max], seconds: 55, round)
            XCTAssertLessThan(share(0.95, of: result.keys.filter { $0.at >= 10 }), 150)
            XCTAssertGreaterThan(result.used, 0.6)
        }
    }

    // MARK: 同一个网络，往返 4 毫秒，100 MB 一批，隔两三秒再传一批

    func testSameNetworkAtAGigabit() async throws {
        for result in try await measureTwoBatches(megabits: 1_000) {
            XCTAssertLessThan(result.batches.map(\.seconds).max() ?? .infinity, 5)
            XCTAssertGreaterThan(result.batches.last?.start ?? 0, FileSpeedWhileWatching.Ramp.sameNetwork.start)
        }
    }

    func testSameNetworkAtAHundredMegabits() async throws { _ = try await measureTwoBatches(megabits: 100) }
    func testSameNetworkAtTwentyMegabits() async throws { _ = try await measureTwoBatches(megabits: 20) }

    /// 每条线路先照以前的量一遍：像私有网络那样慢慢来，每一批都从头爬。快了几倍，按键不能跟着慢。
    private func measureTwoBatches(megabits: Double) async throws -> [Outcome] {
        let line = Line(megabits: megabits, roundTrip: 4, isLocal: true), batches = [batch, batch]
        var results: [Outcome] = []
        for round in 1...rounds {
            for isFetching in [false, true] {
                let before = try await measure(line, isFetching: isFetching, isCareful: true, batches: batches, seconds: 110, round)
                let result = try await measure(line, isFetching: isFetching, batches: batches, seconds: 110, round)
                XCTAssertLessThan(share(0.95, of: result.keys), share(0.95, of: before.keys) + 5)
                results.append(result)
            }
        }
        return results
    }

    /// 几 MB 的传不到「稳下来」那一步，起步那一两秒占了大半。
    func testSmallFilesOnANarrowSameNetwork() async throws {
        for round in 1...rounds {
            for (megabits, bytes) in [(20.0, 5_000_000), (50, 20_000_000), (100, 20_000_000)] {
                for isCareful in [true, false] {
                    _ = try await measure(Line(megabits: megabits, roundTrip: 4, isLocal: true), isCareful: isCareful, batches: Array(repeating: bytes, count: 4), seconds: 60, round)
                }
            }
        }
    }

    // MARK: 量

    private struct Line { var megabits: Double, roundTrip: Double, isLocal: Bool }

    private typealias Key = (at: Double, milliseconds: Double)

    private struct Outcome {
        /// 传文件的时候按下的键，从按下到知道那边收到了。
        var keys: [Key]
        /// 每一批从每秒多少字节起步，传了几秒。
        var batches: [(start: Int, seconds: Double)]
        /// 传文件的时候，文件用掉了线路的几成。
        var used: Double
    }

    /// 三样都在这条线路上来回，跑完打印一行。
    /// - Parameters:
    ///   - isCareful: 同一个网络也像私有网络那样慢慢来，每一批都从头爬。
    ///   - batches: 每一批多少字节。
    private func measure(_ line: Line, isFetching: Bool = false, isCareful: Bool = false, batches: [Int], seconds: Double, _ round: Int) async throws -> Outcome {
        let secret = RealtimeLink.makeSecret(), host = try RealtimeLink.host(on: SocketAddress(host: "127.0.0.1", port: 0)!, secret: secret)
        let network = try WeakNetwork(to: host.localPort, conditions: .init(roundTrip: line.roundTrip, bitsPerSecond: line.megabits * 1_000_000), seed: UInt64(round))
        let controller = try RealtimeLink.controller(to: SocketAddress(host: "127.0.0.1", port: network.port)!, secret: secret)
        let keys = Keys(), sender = InputSender(link: controller), injecting = InputReceiver(link: host, injector: keys)
        let pictures = Mutex<[UInt64]>([]), watching = VideoReceiver(link: controller, isLocal: line.isLocal) { picture in pictures.withLock { $0.append(picture.decodedAt) } }
        // 硬件编码器崩过，这里只用软件的。
        let showing = VideoSender(link: host, settings: .init(framesPerSecond: 60, isLocal: line.isLocal), makeEncoder: FakeHostMachine().services().makeVideoEncoder)
        host.start { if !showing.handle($0) { _ = injecting.handle($0) } }
        controller.start {
            if case .inputAck(let next)? = try? RealtimeMessage($0.payload) { keys.answered(upTo: next, at: $0.receivedAt) }
            if !watching.handle($0) { sender.handle($0) }
        }
        defer {
            sender.stop()
            showing.stop()
            watching.stop()
            network.stop()
            host.close()
            controller.close()
        }

        let awake = LowLatencyActivity(reason: "量按键往返"), screen = SyntheticScreen(width: 960, height: 600), isOver = Atomic(false), began = LinkClock.now()
        async let drawn: Void = Self.onRealtimeThread {
            var index = 0
            while !isOver.load(ordering: .relaxed) {
                showing.submit(screen.scrolling(index, capturedAt: LinkClock.now()))
                index += 1
                PreciseTiming.sleep(until: began + UInt64(index) * 1_000_000 / 60)
            }
        }
        let start = Files(over: line, network: network, isFetching: isFetching, isCareful: isCareful, batches: batches, watching: watching, random: UInt64(round))
        let files = await Self.onRealtimeThread {
            var files = start, nextKey = 0.5
            while true {
                let now = LinkClock.now(), elapsed = Double(now - began) / 1_000_000
                guard elapsed < seconds, !files.isDone else { break }
                files.advance(at: now, elapsed)
                // 打字：平均每 100 毫秒一下，间隔有长有短。
                if elapsed >= nextKey {
                    keys.press(sender)
                    nextKey = elapsed + files.random.next(in: 0.04...0.16)
                }
                PreciseTiming.sleep(until: now + 300)
            }
            isOver.store(true, ordering: .relaxed)
            return files
        }
        await drawn
        let deadline = LinkClock.now() + 3_000_000
        while !keys.isEveryKeyAnswered, LinkClock.now() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(keys.isEveryKeyAnswered, "少到一个，后面的就都对错了")
        withExtendedLifetime(awake) {}

        let every = keys.delays.map { (at: Double($0.at - began) / 1_000_000, milliseconds: $0.milliseconds) }
        let shown = pictures.withLock { $0.map { Double($0 - began) / 1_000_000 } }
        /// 这几段里，画面最长停了多少毫秒，从第几秒停起。
        func pause(in spans: [ClosedRange<Double>]) -> (milliseconds: Double, at: Double) {
            var longest = (milliseconds: 0.0, at: 0.0)
            for (last, next) in zip(shown, shown.dropFirst()) where (next - last) * 1_000 > longest.milliseconds {
                if spans.contains(where: { $0.overlaps(last...next) }) { longest = ((next - last) * 1_000, last) }
            }
            return longest
        }
        let calm = 1...files.spans[0].lowerBound, idle = every.filter { calm.contains($0.at) }, busy = files.spans.reduce(0) { $0 + $1.upperBound - $1.lowerBound }
        let longest = pause(in: files.spans)
        let result = Outcome(keys: every.filter { key in files.spans.contains { $0.contains(key.at) } }, batches: files.finished,
                             used: Double(files.arrived) * 8 / busy / line.megabits / 1_000_000)
        print(String(format: "【%@%@ %.0f Mbps 第 %d 遍%@】", line.isLocal ? "同一网络" : "私有网络", isFetching ? "取回" : "发送", line.megabits, round, isCareful ? "，慢慢来" : "")
            + String(format: "按键往返 P50 %.1f，P95 %.1f，P99 %.0f，最慢 %.0f ms", share(0.5, of: result.keys), share(0.95, of: result.keys), share(0.99, of: result.keys), share(1, of: result.keys))
            + String(format: "（没传时 P95 %.1f）；画面最长停 %.0f ms（从第 %.1f 秒起；没传时 %.0f），", share(0.95, of: idle), longest.milliseconds, longest.at, pause(in: [calm]).milliseconds)
            + String(format: "每秒 %.0f 张；文件用掉 %.0f%%，", Double(shown.count) / (shown.last ?? 1), result.used * 100)
            + files.finished.map { String(format: "%.1f 秒（从 %.1f MB/s 起）", $0.seconds, Double($0.start) / 1_000_000) }.joined(separator: "、"))
        fflush(nil)
        return result
    }

    /// 从快到慢排，排在这个比例上的是多少毫秒。
    private func share(_ share: Double, of keys: [Key]) -> Double {
        let sorted = keys.map(\.milliseconds).sorted()
        return sorted.isEmpty ? .infinity : sorted[min(sorted.count - 1, Int(Double(sorted.count) * share))]
    }

    /// 没人用这台 Mac 时，普通的等待会被系统拉长好几倍，量出来就不作数了。
    private static func onRealtimeThread<Value: Sendable>(_ work: @escaping @Sendable () -> Value) async -> Value {
        await withCheckedContinuation { done in
            let thread = Thread {
                PreciseTiming.makeCurrentThreadRealtime()
                done.resume(returning: work())
            }
            thread.qualityOfService = .userInteractive
            thread.start()
        }
    }

    /// 记下每个键什么时候按、什么时候知道那边收到了。
    private final class Keys: InputInjecting {
        private let times = Mutex<(pressed: [UInt64], answered: [UInt64])>(([], []))
        func press(_ sender: InputSender) {
            let count = times.withLock { times in
                times.pressed.append(LinkClock.now())
                return times.pressed.count
            }
            // 同一个键按下、松开各一次：没按下过就松开的，那边会略过，后面就对不上了。
            sender.send(.key(code: UInt16((count - 1) / 2 % 50), isDown: count % 2 == 1, isRepeat: false, flags: []))
        }
        /// - Parameter next: 那边在等第几个，从 0 数起，所以前面这么多个都收到了。
        func answered(upTo next: UInt32, at now: UInt64) {
            times.withLock { times in while times.answered.count < min(Int(next), times.pressed.count) { times.answered.append(now) } }
        }
        func inject(_ event: InputEvent) {}
        func aim(at display: UInt32) {}
        func movePointer(to position: PointerPosition, heldButtons: [UInt8]) {}
        func cancelDrag(releasingAt start: PointerPosition) {}
        var delays: [(at: UInt64, milliseconds: Double)] { times.withLock { times in zip(times.pressed, times.answered).map { ($0, Double($1 &- $0) / 1_000) } } }
        var isEveryKeyAnswered: Bool { times.withLock { $0.answered.count >= $0.pressed.count } }
    }

    // MARK: 文件

    /// 一批接一批地传，每秒照刚量到的往返和丢包调一次快慢，和远程窗口里一样。
    private struct Files {
        private let line: Line, network: WeakNetwork, isFetching: Bool, isCareful: Bool, watching: VideoReceiver, throttle = TransferThrottle()
        private var waiting: [Int], speed: FileSpeedWhileWatching, before: VideoReceiver.Statistics
        /// 正在传的：还有多少没领额度，领到的要到什么时候才能再领。
        private var flow: Flow?, left = 0, busyUntil: UInt64 = 0
        private var used = 0, nextTick = 0.0, nextBatch: Double, skipped = Duration.zero
        var random: Dice
        private(set) var arrived = 0, spans: [ClosedRange<Double>] = [], finished: [(start: Int, seconds: Double)] = []
        var isDone: Bool { waiting.isEmpty && flow == nil }

        init(over line: Line, network: WeakNetwork, isFetching: Bool, isCareful: Bool, batches: [Int], watching: VideoReceiver, random seed: UInt64) {
            (self.line, self.network, self.isFetching, self.isCareful, self.watching, waiting, before) = (line, network, isFetching, isCareful, watching, batches, watching.statistics)
            speed = FileSpeedWhileWatching(isLocal: line.isLocal && !isCareful)
            random = Dice(seed)
            // 开始传的时候，离下一次调快慢还有多久，每一遍都不一样。
            nextBatch = random.next(in: 4...5)
            throttle.bytesPerSecond = speed.bytesPerSecond
        }

        mutating func advance(at now: UInt64, _ elapsed: Double) {
            if flow == nil, elapsed >= nextBatch, !waiting.isEmpty {
                flow = Flow(over: network, direction: isFetching ? 1 : 0, roundTrip: UInt64(line.roundTrip * 1_000), segment: line.megabits > 200 ? 11_584 : 1_448)
                (left, busyUntil) = (waiting.removeFirst(), now)
                finished.append((speed.bytesPerSecond, .infinity))
                spans.append(elapsed...elapsed)
            }
            if var current = flow {
                let more = current.run(at: now)
                arrived += more
                if isFetching { used += more }
                // 额度和 `TransferThrottle` 一样算：晚了最多补回十分之一秒的。它自己的等待在没人用电脑时不准，不能拿来量。
                while left > 0, busyUntil <= now, current.room >= throttle.pieceSize {
                    let piece = min(throttle.pieceSize, left)
                    busyUntil = max(busyUntil, now - 100_000) + UInt64(Double(piece) * 1_000_000 / Double(speed.bytesPerSecond))
                    left -= piece
                    if !isFetching { used += piece }
                    current.send(piece)
                }
                flow = current
                spans[spans.count - 1] = spans[spans.count - 1].lowerBound...elapsed
                if left == 0, current.isEmpty {
                    (flow, nextBatch) = (nil, elapsed + random.next(in: 2...3))
                    finished[finished.count - 1].seconds = elapsed - spans[spans.count - 1].lowerBound
                    // 过了十分钟就不记得上次多快了。
                    if isCareful { skipped += .seconds(600) }
                }
            }
            if elapsed >= nextTick {
                let measured = watching.statistics, received = measured.receivedPackets - before.receivedPackets, lost = measured.lostPackets - before.lostPackets
                speed.update(roundTrip: Double(measured.roundTrip) / 1_000, loss: received + lost == 0 ? 0 : Double(lost) / Double(received + lost), used: used, at: ContinuousClock.now + skipped)
                throttle.bytesPerSecond = speed.bytesPerSecond
                (before, used, nextTick) = (measured, 0, elapsed + random.next(in: 1...1.1))
            }
        }
    }

    /// 传一批文件的那条 TCP，只算它怎么占着线路：拿到额度的先进系统的发送缓冲，再照拥塞窗口发。没丢就把窗口放大，丢了就缩小、补发。
    ///
    /// 真的文件通道是后台等级，排起队来系统会先让一步，比这里温和。
    private struct Flow {
        private let network: WeakNetwork, direction: Int, roundTrip: UInt64
        /// 一段多大。线路快的时候几段并成一段算，不然算不过来。
        private let segment: Int
        private var window = 14_480.0, limit = Double.infinity, waiting = 0, inFlight = 0, shrunkAt: UInt64 = 0
        /// 发出去还没有回音的：什么时候发的，什么时候知道到没到。
        private var unanswered: ArraySlice<(sentAt: UInt64, at: UInt64, bytes: Int, isLost: Bool)> = []

        init(over network: WeakNetwork, direction: Int, roundTrip: UInt64, segment: Int) {
            (self.network, self.direction, self.roundTrip, self.segment) = (network, direction, roundTrip, segment)
        }

        /// 发送缓冲里还放得下多少。系统让它跟着窗口一起变大。
        var room: Int { max(128 * 1_024, 2 * Int(window)) - waiting - inFlight }
        var isEmpty: Bool { waiting == 0 && inFlight == 0 }

        mutating func send(_ bytes: Int) { waiting += bytes }

        /// 返回这一会儿又到了多少字节。
        mutating func run(at now: UInt64) -> Int {
            var arrived = 0
            while let answer = unanswered.first, answer.at <= now {
                unanswered.removeFirst()
                let isWindowFull = Double(inFlight) >= window / 2
                inFlight -= answer.bytes
                if answer.isLost {
                    waiting += answer.bytes
                    // 同一阵丢的只缩一次。
                    if answer.sentAt >= shrunkAt {
                        limit = max(window * 0.7, 2 * 1_448)
                        (window, shrunkAt) = (limit, now)
                    }
                } else {
                    arrived += answer.bytes
                    // 没用满窗口时系统不放大它。
                    if isWindowFull { window += window < limit ? Double(answer.bytes) : 1_448 * Double(answer.bytes) / window }
                }
            }
            while waiting > 0, inFlight < Int(window) {
                let bytes = min(waiting, segment), arrives = network.occupy(bytes, direction: direction, at: now)
                // 丢了的，要等排在它前面的都有了回音才知道。
                unanswered.append((now, arrives.map { $0 + roundTrip / 2 } ?? max(unanswered.last?.at ?? 0, now + roundTrip), bytes, arrives == nil))
                (waiting, inFlight) = (waiting - bytes, inFlight + bytes)
            }
            return arrived
        }
    }

    /// 每一遍的随机都能重来。
    private struct Dice {
        private var state: UInt64
        init(_ seed: UInt64) { state = seed &* 0x9E37_79B9_7F4A_7C15 | 1 }
        mutating func next(in range: ClosedRange<Double>) -> Double {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            return range.lowerBound + Double(state >> 11) / Double(1 << 53) * (range.upperBound - range.lowerBound)
        }
    }
}

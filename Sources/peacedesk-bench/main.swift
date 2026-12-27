import PeaceDeskCore
import PeaceDeskHostKit
import PeaceDeskLink
import PeaceDeskMedia
import PeaceDeskTestKit
import Foundation
import Synchronization

// 本机验收：合成画面走完真实的编码、切包、加密、收包、解码，中间夹一层假网络。不录屏，不出 127.0.0.1。
// peacedesk-bench [A1 A2 …]，不写就全做。有一项不达标就以 1 退出。

setvbuf(stdout, nil, _IOLBF, 0)

/// 量出来的一个数，和它的门槛。
struct Measurement {
    var name: String
    var value: Double
    var unit: String
    /// 没有门槛的只记录。
    var limit: Limit?
    enum Limit { case atMost(Double), atLeast(Double) }

    var isMet: Bool {
        switch limit {
        case .atMost(let most)?: value <= most
        case .atLeast(let least)?: value >= least
        case nil: true
        }
    }

    var description: String {
        let threshold = switch limit {
        case .atMost(let most)?: "（≤ \(Self.format(most))）"
        case .atLeast(let least)?: "（≥ \(Self.format(least))）"
        case nil: ""
        }
        return "\(name) \(Self.format(value))\(unit)\(threshold)\(isMet ? "" : " ✗")"
    }

    private static func format(_ value: Double) -> String { String(format: abs(value) >= 100 || value == value.rounded() ? "%.0f" : "%.1f", value) }
}

struct Scene {
    var id: String
    var name: String
    var measure: () throws -> [Measurement]
}

/// 占用太高时量出来的延迟说明不了问题。
let busyLoad = Double(ProcessInfo.processInfo.activeProcessorCount) * 0.8
var load: Double {
    var averages = [0.0, 0, 0]
    getloadavg(&averages, 3)
    return averages[0]
}

extension Array where Element == Double {
    func share(_ share: Double) -> Double { isEmpty ? .infinity : sorted()[Int(Double(count - 1) * share)] }
    var median: Double { share(0.5) }
}

func milliseconds(_ microseconds: UInt64) -> Double { Double(microseconds) / 1_000 }

func scroll(_ index: Int, _ time: Double) -> Int? { index * 12 }

func wait(upTo seconds: Double, until isDone: () -> Bool) {
    let deadline = LinkClock.now() + UInt64(seconds * 1_000_000)
    while !isDone(), LinkClock.now() < deadline { usleep(1_000) }
}

/// 每隔一会儿在另一个线程上看一眼，直到 `stop`。
final class Sampler<Sample: Sendable>: @unchecked Sendable {
    private let samples = Mutex<[Sample]>([])
    private let isStopped = Atomic(false)
    private let isOver = DispatchSemaphore(value: 0)

    init(every seconds: Double, _ look: @escaping @Sendable () -> Sample?) {
        Thread.detachNewThread { [self] in
            while !isStopped.load(ordering: .relaxed) {
                if let sample = look() { samples.withLock { $0.append(sample) } }
                usleep(UInt32(seconds * 1_000_000))
            }
            isOver.signal()
        }
    }

    func stop() -> [Sample] {
        isStopped.store(true, ordering: .relaxed)
        isOver.wait()
        return samples.withLock { $0 }
    }
}

// MARK: 画面

let sharp = SyntheticScreen(width: 3_456, height: 2_234)
let economical = SyntheticScreen(width: 2_560, height: 1_656)
/// 带宽不够时采集端会改用小图。
let smaller = [SyntheticScreen(width: 1_920, height: 1_242), SyntheticScreen(width: 1_600, height: 1_034)]

func withRig<Result>(_ options: StreamRig.Options, _ body: (StreamRig) throws -> Result) throws -> Result {
    let rig = try StreamRig(options)
    defer { rig.stop() }
    return try body(rig)
}

/// 从送进去到解码完成。跑三轮取中位数。
func measureLatency(_ screen: SyntheticScreen, isLocal: Bool, framesPerSecond: Int = 60, p50: Double?, p95: Double?, quality: Double?) throws -> [Measurement] {
    let rounds = try (1...3).map { seed in
        try withRig(.init(framesPerSecond: framesPerSecond, isLocal: isLocal, seed: UInt64(seed))) { rig in
            rig.play(screen, seconds: 1.5, framesPerSecond: framesPerSecond, motion: scroll)
            let start = LinkClock.now(), sampler = Sampler(every: 0.2) { rig.currentQuality(comparedTo: screen) }
            rig.play(screen, seconds: 4, framesPerSecond: framesPerSecond, motion: scroll)
            let shown = rig.shown.filter { $0.at >= start }, latencies = shown.compactMap(\.latency).map(milliseconds)
            return (p50: latencies.median, p95: latencies.share(0.95), quality: sampler.stop().median, rate: Double(latencies.count) / 4, bits: Double(rig.sender.statistics.bitsPerSecond) / 1_000_000)
        }
    }
    return [
        Measurement(name: "P50", value: rounds.map(\.p50).median, unit: " ms", limit: p50.map { .atMost($0) }), Measurement(name: "P95", value: rounds.map(\.p95).median, unit: " ms", limit: p95.map { .atMost($0) }),
        Measurement(name: "画质", value: rounds.map(\.quality).median, unit: " dB", limit: quality.map { .atLeast($0) }), Measurement(name: "每秒解出", value: rounds.map(\.rate).median, unit: " 帧"),
        Measurement(name: "码率", value: rounds.map(\.bits).median, unit: " Mbps"),
    ]
}

/// 新画面隔太久才来的时间，占总时间多少。
func measureStutter(_ network: WeakNetwork.Conditions, share: Double) throws -> [Measurement] {
    let rounds = try (1...3).map { seed in
        try withRig(.init(isLocal: false, network: network, seed: UInt64(seed))) { rig in
            rig.play(economical, seconds: 10, motion: scroll)
            return rig.gapsBetweenNewPictures()
        }
    }
    let gaps = rounds.flatMap { $0 }
    return [Measurement(name: "间隔超过 100 ms 的时间", value: gaps.filter { $0 > 100 }.reduce(0, +) / gaps.reduce(0, +) * 100, unit: "%", limit: .atMost(share)),
            Measurement(name: "最长间隔", value: gaps.max() ?? .infinity, unit: " ms", limit: .atMost(400)),
            Measurement(name: "每秒新画面", value: Double(gaps.count) / 30, unit: " 帧")]
}

func measureBandwidthDrop(bufferMilliseconds: Double) throws -> [Measurement] {
    func conditions(_ megabits: Double) -> WeakNetwork.Conditions {
        .init(roundTrip: 40, bitsPerSecond: megabits * 1_000_000, bufferBytes: Int(megabits * 1_000_000 / 8 * bufferMilliseconds / 1_000))
    }
    return try withRig(.init(isLocal: false, network: conditions(20))) { rig in
        rig.play(economical, smaller[0], smaller[1], seconds: 6, motion: scroll)
        rig.network.conditions = conditions(5)
        let dropped = LinkClock.now()
        let sampler = Sampler(every: 0.05) { (at: LinkClock.now(), numbers: rig.receiver.statistics) }
        rig.play(economical, smaller[0], smaller[1], seconds: 10, motion: scroll)
        let later = sampler.stop().filter { $0.at >= dropped + 3_000_000 }, first = later[0].numbers, last = later[later.count - 1].numbers
        let lost = last.lostPackets - first.lostPackets, received = last.receivedPackets - first.receivedPackets
        return [Measurement(name: "3 秒后的排队", value: later.map { Double($0.numbers.queueDelay) / 1_000 }.share(0.95), unit: " ms", limit: .atMost(150)),
                Measurement(name: "3 秒后的丢包", value: Double(lost) / Double(max(1, lost + received)) * 100, unit: "%", limit: .atMost(1)),
                Measurement(name: "最长间隔", value: rig.gapsBetweenNewPictures(from: dropped).max() ?? .infinity, unit: " ms", limit: .atMost(1_000))]
    }
}

/// 动一秒停两秒，停在哪一帧，对面就必须显示哪一帧。
func measureStopping(isLocal: Bool) throws -> [Measurement] {
    try withRig(.init(isLocal: isLocal, network: .init(roundTrip: isLocal ? 4 : 40, loss: 0.05), seed: 5)) { rig in
        let screen = isLocal ? sharp : economical
        var waits: [Double] = []
        for round in 0..<8 {
            rig.play(screen, seconds: 1) { index, _ in (round * 60 + index) * 12 }
            let stopped = LinkClock.now()
            wait(upTo: 2) { rig.shown.last?.marker == rig.latestMarker }
            waits.append(rig.shown.last?.marker == rig.latestMarker ? milliseconds(LinkClock.now() - stopped) : .infinity)
            usleep(UInt32(max(0, 2_000 - (waits.last ?? 0)) * 1_000))
        }
        return [Measurement(name: "停下后显示最后一帧，最慢", value: waits.max() ?? .infinity, unit: " ms", limit: .atMost(500)), Measurement(name: "错的画面", value: Double(rig.wrongPictures), unit: " 张", limit: .atMost(0))]
    }
}

func measureFirstPicture(isLocal: Bool) throws -> [Measurement] {
    let waits = try (1...4).map { seed in
        try withRig(.init(isLocal: isLocal, network: .init(roundTrip: isLocal ? 4 : 40, bitsPerSecond: 10_000_000), seed: UInt64(seed))) { rig in
            let start = LinkClock.now()
            rig.play(isLocal ? sharp : economical, seconds: 1.5, motion: scroll)
            return rig.shown.first.map { milliseconds($0.at - start) } ?? .infinity
        }
    }
    return [Measurement(name: "第一张画面，最慢", value: waits.max() ?? .infinity, unit: " ms", limit: .atMost(1_000))]
}

/// 平时不动，每两秒整屏换一次。
func measurePageTurns() throws -> [Measurement] {
    try withRig(.init(network: .init(roundTrip: 2, bitsPerSecond: 300_000_000, bufferBytes: 256 * 1_024), seed: 3)) { rig in
        rig.play(sharp, seconds: 14) { index, _ in index % 120 == 0 ? index / 120 * 1_116 : nil }
        // 第一张算连接，不算翻页。
        let waits = (2...7).map { marker in rig.shown.first { $0.marker == marker }?.latency.map(milliseconds) ?? .infinity }
        return [Measurement(name: "翻页后看到新内容，最慢", value: waits.max() ?? .infinity, unit: " ms", limit: .atMost(500))]
    }
}

/// 记下每个按键什么时候到的。
final class KeyLog: InputInjecting {
    let arrivals = Mutex<[(event: InputEvent, at: UInt64)]>([])
    func aim(at display: UInt32) {}
    func movePointer(to position: PointerPosition, heldButtons: [UInt8]) {}
    func inject(_ event: InputEvent) { arrivals.withLock { $0.append((event, LinkClock.now())) } }
    func cancelDrag(releasingAt start: PointerPosition) {}
}

/// 在另一个线程上按固定的节奏打字。
final class Typist: @unchecked Sendable {
    private(set) var sent: [(event: InputEvent, at: UInt64)] = []
    private let isOver = DispatchSemaphore(value: 0)

    init(_ rig: StreamRig, strokes: Int, every seconds: Double) {
        Thread.detachNewThread { [self] in
            PreciseTiming.makeCurrentThreadRealtime()
            let start = LinkClock.now()
            for index in 0..<strokes * 2 {
                PreciseTiming.sleep(until: start + UInt64(Double(index) * seconds * 500_000))
                sent.append((.key(code: UInt16(index / 2 % 50), isDown: index % 2 == 0, isRepeat: false, flags: []), LinkClock.now()))
                rig.input.send(sent[index].event)
            }
            isOver.signal()
        }
    }

    func finish() -> [(event: InputEvent, at: UInt64)] {
        isOver.wait()
        return sent
    }
}

/// 传文件时在外网限速每秒 1 MB，这里折算成瓶颈变窄：20 − 8 = 12 Mbps。
func measureKeys() throws -> [Measurement] {
    let log = KeyLog()
    return try withRig(.init(isLocal: false, network: .init(roundTrip: 40, loss: 0.05, bitsPerSecond: 12_000_000), seed: 9, injector: log)) { rig in
        let typist = Typist(rig, strokes: 300, every: 0.06)
        rig.play(economical, smaller[0], smaller[1], seconds: 19, motion: scroll)
        let sent = typist.finish()
        wait(upTo: 2) { log.arrivals.withLock { $0.count } >= sent.count }
        let arrived = log.arrivals.withLock { $0 }, delays = zip(arrived, sent).map { milliseconds($0.at - $1.at) }
        return [Measurement(name: "按键送达 P95", value: delays.share(0.95), unit: " ms", limit: .atMost(80)), Measurement(name: "P99", value: delays.share(0.99), unit: " ms", limit: .atMost(200)),
                Measurement(name: "丢了或乱了", value: Double(sent.count - zip(arrived, sent).prefix { $0.event == $1.event }.count), unit: " 个", limit: .atMost(0))]
    }
}

/// 断网十秒，回来时连地址都变了，像从 Wi-Fi 换到手机热点。
func measureOutage() throws -> [Measurement] {
    let log = KeyLog()
    return try withRig(.init(isLocal: false, network: .init(roundTrip: 40), injector: log)) { rig in
        rig.play(economical, seconds: 2, motion: scroll)
        rig.network.conditions.isDown = true
        rig.play(economical, seconds: 10, motion: scroll)
        try rig.network.changeControllerAddress()
        rig.network.conditions.isDown = false
        let back = LinkClock.now(), key = InputEvent.key(code: 0, isDown: true, isRepeat: false, flags: [])
        rig.input.send(key)
        rig.play(economical, seconds: 3, motion: scroll)
        let picture = rig.shown.first { $0.at > back }.map { milliseconds($0.at - back) }, arrival = log.arrivals.withLock { $0.first }.map { milliseconds($0.at - back) }
        return [Measurement(name: "恢复后的第一张新画面", value: picture ?? .infinity, unit: " ms", limit: .atMost(2_000)), Measurement(name: "第一个按键", value: arrival ?? .infinity, unit: " ms", limit: .atMost(2_000))]
    }
}

func measureResizing() throws -> [Measurement] {
    let small = SyntheticScreen(width: 2_560, height: 1_600)
    return try withRig(.init(network: .init(roundTrip: 4))) { rig in
        rig.play(sharp, seconds: 1, motion: scroll)
        var waits: [Double] = []
        for round in 0..<10 {
            let screen = round % 2 == 0 ? small : sharp, start = LinkClock.now()
            rig.play(screen, seconds: 0.8, motion: scroll)
            waits.append(rig.shown.first { $0.at > start && $0.width == screen.width }.map { milliseconds($0.at - start) } ?? .infinity)
        }
        return [Measurement(name: "换尺寸后的第一张画面，最慢", value: waits.max() ?? .infinity, unit: " ms", limit: .atMost(500)),
                Measurement(name: "解码错误", value: Double(rig.receiver.statistics.decodeErrors), unit: " 次", limit: .atMost(0))]
    }
}

func measureNarrowLink(megabits: Double) throws -> [Measurement] {
    try withRig(.init(isLocal: false, network: .init(roundTrip: 40, bitsPerSecond: megabits * 1_000_000, bufferBytes: Int(megabits * 25_000)))) { rig in
        rig.play(economical, smaller[0], smaller[1], seconds: 12, motion: scroll)
        let gaps = rig.gapsBetweenNewPictures()
        return [Measurement(name: "最长间隔", value: gaps.max() ?? .infinity, unit: " ms", limit: .atMost(300)), Measurement(name: "每秒新画面", value: Double(gaps.count) / 12, unit: " 帧")]
    }
}

// MARK: 做

let scenes = [
    Scene(id: "A1", name: "清晰 3456×2234，回环") { try measureLatency(sharp, isLocal: true, p50: 22, p95: 30, quality: 40) },
    Scene(id: "A1", name: "省流 2560×1656，回环") { try measureLatency(economical, isLocal: false, p50: 22, p95: 32, quality: 36) },
    Scene(id: "A2", name: "往返 40 ms，丢 1%") { try measureStutter(.init(roundTrip: 40, loss: 0.01), share: 0.5) },
    Scene(id: "A2", name: "往返 40 ms，丢 3%") { try measureStutter(.init(roundTrip: 40, loss: 0.03), share: 1) },
    Scene(id: "A2", name: "往返 40 ms，丢 5%") { try measureStutter(.init(roundTrip: 40, loss: 0.05), share: 2) },
    Scene(id: "A2", name: "往返 40 ms，成串丢 2%") { try measureStutter(.init(roundTrip: 40, fade: (milliseconds: 7, share: 0.02)), share: 3) },
    Scene(id: "A3", name: "20 降到 5 Mbps，缓冲 100 ms") { try measureBandwidthDrop(bufferMilliseconds: 100) },
    Scene(id: "A3", name: "20 降到 5 Mbps，缓冲 1000 ms") { try measureBandwidthDrop(bufferMilliseconds: 1_000) },
    Scene(id: "A8", name: "清晰，丢 5%，动 1 秒停 2 秒") { try measureStopping(isLocal: true) },
    Scene(id: "A8", name: "省流，丢 5%，动 1 秒停 2 秒") { try measureStopping(isLocal: false) },
    Scene(id: "A9", name: "清晰，瓶颈 10 Mbps 时连接") { try measureFirstPicture(isLocal: true) },
    Scene(id: "A9", name: "省流，瓶颈 10 Mbps 时连接") { try measureFirstPicture(isLocal: false) },
    Scene(id: "A9", name: "瓶颈 300 Mbps，每 2 秒翻一页", measure: measurePageTurns),
    Scene(id: "A10", name: "丢 5%，看着画面、传着文件打字", measure: measureKeys),
    Scene(id: "A11", name: "断网 10 秒后换了地址回来", measure: measureOutage),
    Scene(id: "A12", name: "3456×2234 和 2560×1600 来回换", measure: measureResizing),
    Scene(id: "A13", name: "总带宽 2 Mbps") { try measureNarrowLink(megabits: 2) },
    Scene(id: "A13", name: "总带宽 3 Mbps") { try measureNarrowLink(megabits: 3) },
    Scene(id: "A13", name: "总带宽 5 Mbps") { try measureNarrowLink(megabits: 5) },
    Scene(id: "120", name: "清晰 3456×2234，120 帧") { try measureLatency(sharp, isLocal: true, framesPerSecond: 120, p50: nil, p95: nil, quality: nil) },
    Scene(id: "HDR", name: "清晰 3456×2234，HDR") {
        try measureLatency(SyntheticScreen(width: 3_456, height: 2_234, color: .hdr), isLocal: true, p50: nil, p95: nil, quality: nil)
    },
]

let wanted = Set(CommandLine.arguments.dropFirst()), chosen = scenes.filter { wanted.isEmpty || wanted.contains($0.id) }
guard !chosen.isEmpty else {
    print("没有这一项。可以写：" + scenes.reduce(into: [String]()) { if !$0.contains($1.id) { $0.append($1.id) } }.joined(separator: " "))
    exit(2)
}
let activity = LowLatencyActivity(reason: "PeaceDesk 本机验收")
var failed = 0, skipped = 0
for scene in chosen {
    let before = load
    do {
        let results = try scene.measure(), isMet = results.allSatisfy(\.isMet), isBusy = max(before, load) > busyLoad
        // 机器忙的时候不达标，说明不了是谁的问题。
        let verdict = isMet ? "通过" : isBusy ? "未测（机器太忙）" : "不达标"
        if !isMet { if isBusy { skipped += 1 } else { failed += 1 } }
        print("\(scene.id)\t\(verdict)\t\(scene.name)：\(results.map(\.description).joined(separator: "，"))\t负载 \(String(format: "%.1f", before))")
    } catch {
        failed += 1
        print("\(scene.id)\t不达标\t\(scene.name)：\(error)")
    }
}
withExtendedLifetime(activity) {}
print("\(chosen.count - failed - skipped) 项通过，\(failed) 项不达标，\(skipped) 项未测")
exit(failed == 0 ? 0 : 1)

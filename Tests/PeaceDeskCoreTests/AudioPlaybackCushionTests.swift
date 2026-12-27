import XCTest
@testable import PeaceDeskCore

/// 一块假声卡和一个假解码线程，只算数量，不处理声音。
final class AudioPlaybackCushionTests: XCTestCase {
    /// 声卡一次要多少差别很大，还可能紧挨着要好几次（采样率不同时系统要转换），都要很快适应。
    func testAdaptsToHoweverTheDeviceAsks() {
        for burst in [[128], [512], [4_096], [512, 512, 512], [471, 470], [64, 1_024, 7]] {
            var device = FakeDevice()
            for _ in 0..<5 { device.ask(burst) }
            let before = device.shortfalls, need = burst.reduce(0, +)
            for _ in 0..<2_000 { device.ask(burst) }
            XCTAssertEqual(device.shortfalls, before, "\(burst)")
            XCTAssertLessThanOrEqual(before, 3, "\(burst)")
            XCTAssertLessThan(device.cushion.size, max(752, need + 240 + 480) + 100, "\(burst) 备得太多，白白增加延迟")
        }
    }

    /// 本机忙的时候解码线程会醒得晚：断过一次就多备一些，之后慢慢收回来。
    func testGrowsAfterALateWakeUpAndSlowlyShrinksBack() {
        var device = FakeDevice()
        for _ in 0..<200 { device.ask([512]) }
        let normal = device.cushion.size
        device.ask([512, 512, 512, 512])
        let raised = device.cushion.size
        XCTAssertGreaterThan(raised, normal + 500)
        for _ in 0..<190 { device.ask([512]) }
        XCTAssertGreaterThan(device.cushion.size, (raised + normal) / 2, "2 秒内不急着收，很可能还会再来")
        for _ in 0..<6_000 { device.ask([512]) }
        XCTAssertEqual(device.cushion.size, normal, accuracy: 100)
    }

    func testNeverAsksForMoreThanTheRingHolds() {
        var cushion = AudioPlaybackCushion()
        for time in 0..<100 as Range<UInt64> { cushion.adjust(lowest: -100_000, at: time) }
        XCTAssertLessThanOrEqual(cushion.size, AudioPlaybackRing.capacity - 960)
    }
}

private struct FakeDevice {
    var cushion = AudioPlaybackCushion()
    private(set) var shortfalls = 0
    private var filled = 0
    private var clock = 0.0

    /// 声卡连着来取几次，取完解码线程才醒。
    mutating func ask(_ burst: [Int]) {
        while filled < cushion.size { filled += 480 }
        var lowest = Int.max
        for frames in burst {
            lowest = min(lowest, filled - frames)
            filled = max(0, filled - frames)
        }
        if lowest < 0 { shortfalls += 1 }
        clock += Double(burst.reduce(0, +)) / 0.048
        cushion.adjust(lowest: lowest, at: UInt64(clock))
    }
}

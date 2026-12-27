import Synchronization
import XCTest
@testable import PeaceDeskHostKit

/// 全部用替身，不改这台机器的音量。
final class SystemVolumeTests: SystemTestCase {
    private struct Speaker: Equatable {
        var isMuted: Bool? = false
        var volume: Float? = 0.6
        /// 收下静音命令，实际不起作用。有些 USB 声卡是这样。
        var ignoresMute = false
    }

    private final class FakeAudio: Sendable {
        struct State {
            var connected: [String: Speaker]
            var current: String?
            var changes = 0
            var onDefaultChange: (@Sendable () -> Void)?
        }
        let state: Mutex<State>
        init(_ speakers: [String: Speaker] = ["内建": Speaker()], current: String = "内建") { state = Mutex(State(connected: speakers, current: current)) }

        subscript(_ id: String) -> Speaker? { state.withLock { $0.connected[id] } }
        var changes: Int { state.withLock { $0.changes } }

        /// 拔插或切换默认输出，系统随后发一次通知。
        func rearrange(_ body: (inout State) -> Void) {
            let notify = state.withLock { state in
                body(&state)
                return state.onDefaultChange
            }
            notify?()
        }

        var system: HostVolumeKeeper.System {
            .init(
                defaultOutput: { self.state.withLock { state in state.current.map { .init(id: $0, name: "\($0)扬声器") } } },
                isConnected: { id in self[id] != nil },
                isMuted: { id in self[id]?.isMuted },
                setMuted: { muted, id in self.change(id) { if !$0.ignoresMute { $0.isMuted = muted } } },
                volume: { id in self[id]?.volume },
                setVolume: { volume, id in self.change(id) { $0.volume = volume } },
                observeDefaultOutput: { queue, onChange in
                    self.state.withLock { $0.onDefaultChange = { queue.async(execute: onChange) } }
                    return { self.state.withLock { $0.onDefaultChange = nil } }
                }
            )
        }

        private func change(_ id: String, _ body: (inout Speaker) -> Void) -> Bool {
            state.withLock { state in
                guard var speaker = state.connected[id] else { return false }
                body(&speaker)
                state.connected[id] = speaker
                state.changes += 1
                return true
            }
        }
    }

    private lazy var record = temporaryDirectory().appendingPathComponent("volume.json")

    private func keeper(_ audio: FakeAudio) -> HostVolumeKeeper { HostVolumeKeeper(system: audio.system, recordURL: record) }

    func testSilencesDuringTheSessionAndRestoresAfterwards() async {
        let audio = FakeAudio(), keeper = keeper(audio)
        var effect = await keeper.effect()
        XCTAssertEqual(effect, .notRequested)
        effect = await keeper.silence()
        XCTAssertEqual(effect, .silent(device: "内建扬声器"))
        XCTAssertEqual(audio["内建"], Speaker(isMuted: true, volume: 0.6), "能静音就不动音量")
        effect = await keeper.restore()
        XCTAssertEqual(effect, .notRequested)
        XCTAssertEqual(audio["内建"], Speaker())
    }

    func testRepeatedCallsKeepTheOriginal() async {
        let audio = FakeAudio(["内建": Speaker(isMuted: nil)]), keeper = keeper(audio)
        for _ in 0..<3 { _ = await keeper.silence() }
        XCTAssertEqual(audio["内建"]?.volume, 0)
        for _ in 0..<3 { _ = await keeper.restore() }
        XCTAssertEqual(audio["内建"]?.volume, 0.6, "不能把自己调成的 0 当成原来的音量")
        XCTAssertEqual(audio.changes, 2)
    }

    /// 会话中崩溃：静音留在设备上，进程里的记录全没了，只剩盘上那份。
    func testAbnormalExitIsUndoneAtTheNextLaunch() async {
        for original in [Speaker(), Speaker(isMuted: nil), Speaker(ignoresMute: true)] {
            let audio = FakeAudio(["内建": original])
            _ = await keeper(audio).silence()
            XCTAssertNotEqual(audio["内建"], original)
            _ = await keeper(audio).effect()
            XCTAssertEqual(audio["内建"], original)
            // 恢复过了就不再管：之后你自己静的音不能在下次启动时被解除。
            audio.rearrange { $0.connected["内建"] = Speaker(isMuted: true, volume: 0) }
            _ = await keeper(audio).effect()
            XCTAssertEqual(audio["内建"], Speaker(isMuted: true, volume: 0))
        }
    }

    func testWhatWasAlreadySilentStaysSilent() async {
        for original in [Speaker(isMuted: true), Speaker(isMuted: nil, volume: 0), Speaker(isMuted: false, volume: 0)] {
            let audio = FakeAudio(["内建": original]), keeper = keeper(audio)
            let effect = await keeper.silence()
            XCTAssertEqual(effect, .silent(device: "内建扬声器"))
            _ = await keeper.restore()
            XCTAssertEqual(audio["内建"], original)
            XCTAssertEqual(audio.changes, 0)
        }
    }

    func testFallsBackToVolumeWhenMutingHasNoEffect() async {
        let audio = FakeAudio(["内建": Speaker(ignoresMute: true)]), keeper = keeper(audio)
        let effect = await keeper.silence()
        XCTAssertEqual(effect, .silent(device: "内建扬声器"))
        XCTAssertEqual(audio["内建"]?.volume, 0)
        _ = await keeper.restore()
        XCTAssertEqual(audio["内建"]?.volume, 0.6)
    }

    func testDeviceThatCannotBeSilencedIsReported() async {
        let audio = FakeAudio(["内建": Speaker(isMuted: nil, volume: nil)])
        let effect = await keeper(audio).silence()
        XCTAssertEqual(effect, .audible(device: "内建扬声器"), "还在外放就要说出来，不能只显示开关开着")
    }

    /// 会话中戴上耳机再摘掉。
    func testSilenceFollowsTheDefaultOutput() async {
        let audio = FakeAudio(["内建": Speaker(volume: 0.3), "耳机": Speaker(isMuted: nil, volume: 0.8)]), keeper = keeper(audio)
        _ = await keeper.silence()
        audio.rearrange { $0.current = "耳机" }
        var effect = await keeper.effect()
        XCTAssertEqual(effect, .silent(device: "耳机扬声器"))
        XCTAssertEqual(audio["耳机"]?.volume, 0)
        XCTAssertEqual(audio["内建"], Speaker(volume: 0.3), "换走之后原来那台要马上恢复")
        audio.rearrange { $0.current = "内建" }
        effect = await keeper.effect()
        XCTAssertEqual(effect, .silent(device: "内建扬声器"))
        XCTAssertEqual(audio["耳机"]?.volume, 0.8)
        _ = await keeper.restore()
        XCTAssertEqual(audio["内建"], Speaker(volume: 0.3))
    }

    func testChangesAreReported() async throws {
        let audio = FakeAudio(["内建": Speaker(), "显示器": Speaker(isMuted: nil, volume: nil)]), seen = Mutex<[HostVolumeKeeper.Effect]>([])
        let keeper = HostVolumeKeeper(system: audio.system, recordURL: record) { effect in seen.withLock { $0.append(effect) } }
        _ = await keeper.silence()
        for current in ["显示器", nil] {
            audio.rearrange { $0.current = current }
            _ = await keeper.effect()
        }
        XCTAssertEqual(seen.withLock { $0 }, [.audible(device: "显示器扬声器"), .noOutput], "换设备是系统发起的，调用方只能从这里知道")
    }

    /// 静音着的耳机没电断开，会话结束了、甚至重启过了才再连上。
    func testAbsentDeviceIsRestoredWhenItReturns() async {
        let audio = FakeAudio(["内建": Speaker(), "耳机": Speaker()], current: "耳机"), first = keeper(audio)
        _ = await first.silence()
        let absent = audio["耳机"]
        audio.rearrange { $0.connected["耳机"] = nil; $0.current = "内建" }
        _ = await first.restore()
        XCTAssertEqual(audio["内建"], Speaker())

        let second = keeper(audio)
        _ = await second.effect()
        audio.rearrange { $0.connected["耳机"] = absent; $0.current = "耳机" }
        _ = await second.effect()
        XCTAssertEqual(audio["耳机"], Speaker())
        withExtendedLifetime((first, second)) {}
    }

    /// 上次崩溃时静音的耳机，在新的会话里又成了默认输出：它现在的静音是我们留下的，不是你原来的设置。
    func testLeftoverSilenceIsNotMistakenForTheOriginal() async {
        let audio = FakeAudio(["内建": Speaker(), "耳机": Speaker()], current: "耳机")
        _ = await keeper(audio).silence()
        let absent = audio["耳机"]
        audio.rearrange { $0.connected["耳机"] = nil; $0.current = "内建" }

        let keeper = keeper(audio)
        _ = await keeper.silence()
        audio.rearrange { $0.connected["耳机"] = absent; $0.current = "耳机" }
        let effect = await keeper.effect()
        XCTAssertEqual(effect, .silent(device: "耳机扬声器"))
        _ = await keeper.restore()
        XCTAssertEqual(audio["耳机"], Speaker())
        XCTAssertEqual(audio["内建"], Speaker())
    }

    func testYourOwnChangesDuringTheSessionWin() async {
        let audio = FakeAudio(["内建": Speaker(isMuted: nil)]), keeper = keeper(audio)
        _ = await keeper.silence()
        // 按音量键不会引起换设备的通知。
        audio.state.withLock { $0.connected["内建"]?.volume = 0.2 }
        let effect = await keeper.effect()
        XCTAssertEqual(effect, .audible(device: "内建扬声器"), "又出声了要如实显示，也不和你抢")
        _ = await keeper.restore()
        XCTAssertEqual(audio["内建"]?.volume, 0.2)
    }

    /// 记录先落盘，再动设备。存不下来就不动：崩溃之后没人记得原来是什么样。
    func testNothingIsTouchedWhenTheOriginalCannotBeSaved() async throws {
        try Data().write(to: record.deletingLastPathComponent())
        let audio = FakeAudio()
        let effect = await keeper(audio).silence()
        XCTAssertEqual(effect, .audible(device: "内建扬声器"))
        XCTAssertEqual(audio.changes, 0)
    }

    func testDamagedRecordIsIgnored() async throws {
        try FileManager.default.createDirectory(at: record.deletingLastPathComponent(), withIntermediateDirectories: true)
        for text in ["", "{", "[1]", #"{"内建":{"volume":"x"}}"#, #"{"内建":{"wasUnmuted":false,"volume":9}}"#] {
            try Data(text.utf8).write(to: record)
            let audio = FakeAudio(["内建": Speaker(isMuted: nil, volume: 0)])
            _ = await keeper(audio).effect()
            XCTAssertLessThanOrEqual(audio["内建"]?.volume ?? 0, 1, text)
        }
        let audio = FakeAudio(), keeper = keeper(audio)
        _ = await keeper.silence()
        _ = await keeper.restore()
        XCTAssertEqual(audio["内建"], Speaker())
    }

    /// 只读：默认输出设备的名字和状态。
    func testRealDefaultOutputIsReadable() throws {
        let system = HostVolumeKeeper.System.live
        let output = try XCTUnwrap(system.defaultOutput())
        XCTAssertFalse(output.id.isEmpty || output.name.isEmpty)
        XCTAssertTrue(system.isConnected(output.id))
        XCTAssertFalse(system.isConnected("没有这台设备"))
        if let volume = system.volume(output.id) { XCTAssertTrue((0...1).contains(volume)) }
        XCTAssertNil(system.isMuted("没有这台设备"))
    }
}

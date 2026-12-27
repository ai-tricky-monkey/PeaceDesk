import AppKit
import PeaceDeskCore
import Synchronization
import XCTest
@testable import PeaceDeskHostKit

/// 假的显示器配置，由测试改。
private final class FakeDesk: Sendable {
    struct State {
        var screens: [DisplayList.Screen] = []
        var details: [UInt32: DisplayList.Details] = [:]
        var observers: [UUID: @Sendable () -> Void] = [:]
    }

    let state = Mutex(State())
    var observers: Int { state.withLock { $0.observers.count } }

    func list(isVirtualVendor: @escaping @Sendable (UInt32) -> Bool = { _ in false }) -> DisplayList {
        DisplayList(isVirtualVendor: isVirtualVendor, system: DisplayList.System(
            screens: { self.state.withLock { $0.screens } },
            details: { self.state.withLock { $0.details } },
            observeChanges: { notify in
                let id = UUID()
                self.state.withLock { $0.observers[id] = notify }
                return { self.state.withLock { $0.observers[id] = nil } }
            }
        ), mergeInterval: 0.02)
    }

    func set(_ screens: [DisplayList.Screen], _ details: [UInt32: DisplayList.Details] = [:]) { state.withLock { ($0.screens, $0.details) = (screens, details) } }
    func change() { state.withLock { $0.observers }.values.forEach { $0() } }
}

final class CaptureDisplayListTests: XCTestCase {
    private let desk = FakeDesk()

    private func screen(_ id: UInt32, vendor: UInt32 = 0x610, isMain: Bool = false, refreshRate: Double = 60) -> DisplayList.Screen {
        DisplayList.Screen(id: id, vendor: vendor, model: 1, isMain: isMain, points: CGSize(width: 1_728, height: 1_117), scale: 2, refreshRate: refreshRate)
    }

    private func wait(_ message: String, for isDone: () -> Bool) {
        let deadline = Date.now + 5
        while !isDone(), Date.now < deadline { RunLoop.main.run(until: .now + 0.005) }
        XCTAssertTrue(isDone(), message)
    }

    // MARK: 列出来的内容

    func testDescribesScreensInPixelsWithTheMainOneFirst() {
        desk.set([screen(7, refreshRate: 144), screen(3, isMain: true, refreshRate: 120)],
                 [3: .init(name: "内建", refreshRate: 120, supportsHDR: true), 7: .init(name: "外接", refreshRate: 144, supportsHDR: false)])
        XCTAssertEqual(desk.list().displays(), [
            DisplayInfo(id: 3, name: "内建", width: 3_456, height: 2_234, refreshRate: 120, scale: 2, isMain: true, isVirtual: false, supportsHDR: true),
            DisplayInfo(id: 7, name: "外接", width: 3_456, height: 2_234, refreshRate: 144, scale: 2, isMain: false, isVirtual: false, supportsHDR: false),
        ])
    }

    func testMarksVirtualDisplaysByVendor() {
        desk.set([screen(1, isMain: true), screen(2, vendor: 0xDE5C)])
        XCTAssertEqual(desk.list { $0 == 0xDE5C }.displays().map(\.isVirtual), [false, true])
    }

    /// 屏幕全熄了时系统会放一块假的占位屏，列得出来却采不了。
    func testLeavesOutThePlaceholderOfASleepingMac() {
        desk.set([DisplayList.Screen(id: 9, vendor: 0x756E_6B6E, model: 0x7669_7274, isMain: true, points: CGSize(width: 1_920, height: 1_080), scale: 1, refreshRate: 60)])
        XCTAssertEqual(desk.list().displays(), [])
        desk.set([])
        XCTAssertEqual(desk.list().displays(), [])
    }

    func testFillsInWhatTheSystemDoesNotSay() {
        desk.set([screen(1, isMain: true, refreshRate: 0), screen(2, refreshRate: 0)], [1: .init(name: "内建", refreshRate: 120, supportsHDR: true)])
        let displays = desk.list().displays()
        XCTAssertEqual(displays.map(\.refreshRate), [120, 60])
        XCTAssertFalse(displays[1].name.isEmpty)
    }

    /// 名字只能在主线程读，别的线程要用时不能等主线程，也不能一直没有名字。
    func testNamesReachOtherThreadsWithoutWaitingForTheMainThread() {
        let list = desk.list()
        desk.set([screen(1, isMain: true)], [1: .init(name: "新接上的", refreshRate: 60, supportsHDR: false)])
        func nameElsewhere() -> String? {
            let name = Mutex<String?>(nil), done = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                name.withLock { $0 = list.displays().first?.name }
                done.signal()
            }
            // 主线程这时正堵着。
            XCTAssertEqual(done.wait(timeout: .now() + 5), .success)
            return name.withLock { $0 }
        }
        XCTAssertNotNil(nameElsewhere())
        wait("名字没有补上") { nameElsewhere() == "新接上的" }
    }

    /// 会话在自己的线程上读，头一次还没有名字，也不知道能不能 HDR。补上以后要说一声，不然主控端就一直这么显示。
    func testTellsWhenNamesArriveLate() {
        desk.set([screen(1, isMain: true)], [1: .init(name: "内建", refreshRate: 60, supportsHDR: true)])
        let list = desk.list(), seen = Mutex<[DisplayInfo]>([])
        let read = { @Sendable in
            DispatchQueue.global().async {
                let displays = list.displays()
                seen.withLock { $0 = displays }
            }
        }
        list.start(onChange: read)
        read()
        // 会话读完、名字还没补上的时候，界面在主线程上也读了一次。
        let deadline = Date.now + 5
        while seen.withLock({ $0.isEmpty }), Date.now < deadline { usleep(1_000) }
        XCTAssertEqual(list.displays().first?.name, "内建")
        wait("补上以后没有通知") { seen.withLock { $0.first?.name } == "内建" }
        XCTAssertEqual(seen.withLock { $0.first?.supportsHDR }, true)
    }

    /// 镜像出来的屏 AppKit 不列，名字永远补不上，不能因此没完没了地通知。
    func testScreenThatNeverGetsANameDoesNotKeepNotifying() {
        desk.set([screen(1, isMain: true)])
        let list = desk.list(), calls = Mutex(0)
        let read = { @Sendable in DispatchQueue.global().async { _ = list.displays() } }
        list.start {
            calls.withLock { $0 += 1 }
            read()
        }
        read()
        RunLoop.main.run(until: .now + 0.1)
        XCTAssertEqual(calls.withLock { $0 }, 0)
        desk.change()
        wait("真的变了还是要通知") { calls.withLock { $0 } > 0 }
        RunLoop.main.run(until: .now + 0.1)
        XCTAssertEqual(calls.withLock { $0 }, 1)
    }

    // MARK: 变化通知

    func testMergesABurstOfChangesIntoOneCall() {
        let list = desk.list(), calls = Mutex(0)
        list.start { calls.withLock { $0 += 1 } }
        for _ in 0..<10 { desk.change() }
        wait("没有通知") { calls.withLock { $0 } > 0 }
        RunLoop.main.run(until: .now + 0.06)
        XCTAssertEqual(calls.withLock { $0 }, 1)
        desk.change()
        wait("第二次变化没有通知") { calls.withLock { $0 } == 2 }
    }

    func testChangesAreReadableWhenTheCallArrives() {
        desk.set([screen(1, isMain: true)])
        let list = desk.list(), seen = Mutex<[DisplayInfo]>([])
        // 会话在自己的队列上读，不在主线程。
        list.start { DispatchQueue.global().async { seen.withLock { $0 = list.displays() } } }
        desk.set([screen(1, isMain: true), screen(2)], [2: .init(name: "新接上的", refreshRate: 60, supportsHDR: false)])
        desk.change()
        wait("没有通知") { !seen.withLock { $0.isEmpty } }
        XCTAssertEqual(seen.withLock { $0.last?.name }, "新接上的")
    }

    func testStopAndRestart() {
        let list = desk.list(), calls = Mutex<[Int]>([])
        list.start { calls.withLock { $0.append(1) } }
        desk.change()
        list.stop()
        XCTAssertEqual(desk.observers, 0)
        RunLoop.main.run(until: .now + 0.06)
        XCTAssertEqual(calls.withLock { $0 }, [], "停了以后，排着的那次也不报")
        list.start { calls.withLock { $0.append(2) } }
        list.start { calls.withLock { $0.append(3) } }
        XCTAssertEqual(desk.observers, 1)
        desk.change()
        wait("没有通知") { !calls.withLock { $0.isEmpty } }
        RunLoop.main.run(until: .now + 0.06)
        XCTAssertEqual(calls.withLock { $0 }, [3], "只认最后一次")
    }

    func testReleasingItStopsListening() {
        var list: DisplayList? = desk.list()
        list?.start {}
        XCTAssertEqual(desk.observers, 1)
        list = nil
        XCTAssertEqual(desk.observers, 0)
    }

    // MARK: 系统通知

    func testHearsAboutDisplaysButIgnoresTheAnnouncementBeforeTheChange() {
        let calls = Mutex(0), stop = ScreenChanges.observeDisplays { calls.withLock { $0 += 1 } }
        ScreenChanges.displaysChanged([.beginConfigurationFlag, .addFlag])
        XCTAssertEqual(calls.withLock { $0 }, 0, "这时看到的还是旧的")
        ScreenChanges.displaysChanged(.addFlag)
        XCTAssertEqual(calls.withLock { $0 }, 1)
        // 只在本进程里投递，不影响别的应用。
        for name in [NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification] {
            NSWorkspace.shared.notificationCenter.post(name: name, object: nil)
        }
        XCTAssertEqual(calls.withLock { $0 }, 3)
        stop()
        ScreenChanges.displaysChanged(.removeFlag)
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        XCTAssertEqual(calls.withLock { $0 }, 3)
    }

    func testCaptureAlsoHearsAboutSwitchingUsers() {
        let calls = Mutex(0), stop = ScreenChanges.observe { calls.withLock { $0 += 1 } }
        for name in [NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification, NSWorkspace.screensDidSleepNotification] {
            NSWorkspace.shared.notificationCenter.post(name: name, object: nil)
        }
        XCTAssertEqual(calls.withLock { $0 }, 3)
        stop()
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        XCTAssertEqual(calls.withLock { $0 }, 3)
    }

    /// 真的读一次本机的屏幕，只读不改。熄屏或没有图形会话时是空的。
    func testReadsTheRealDisplays() {
        for display in DisplayList().displays() {
            XCTAssertGreaterThan(display.width, 0)
            XCTAssertGreaterThan(display.height, 0)
            XCTAssertGreaterThan(display.refreshRate, 0)
            XCTAssertGreaterThanOrEqual(display.scale, 1)
            XCTAssertFalse(display.name.isEmpty)
        }
    }
}

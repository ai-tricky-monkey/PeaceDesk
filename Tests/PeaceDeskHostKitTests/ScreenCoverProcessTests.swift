import PeaceDeskCore
import Synchronization
import XCTest
@testable import PeaceDeskHostKit

/// 用 shell 脚本冒充遮屏的小进程，只试管道和进程。
final class ScreenCoverProcessTests: XCTestCase {
    func testCommandsAndRepliesTravelAsLines() throws {
        let helper = try launch(#"echo '{"placed":{"_0":[7,8]}}'; read line; [ "$line" = '{"show":{}}' ] && echo '{"shown":{}}'; read line; [ "$line" = '{"leave":{"locksFirst":true}}' ] && echo '{"takenBack":{}}'"#)
        try helper.expect(.reply(.placed([7, 8])))
        helper.child?.send(.show)
        try helper.expect(.reply(.shown))
        helper.child?.send(.leave(locksFirst: true))
        try helper.expect(.exited)
        XCTAssertEqual(helper.events, [.reply(.placed([7, 8])), .reply(.shown), .reply(.takenBack), .exited], "它的最后一句话要在它退出之前到")
    }

    /// 装了新版本以后，正在跑的和刚拉起来的可能不是同一版。
    func testUnknownRepliesAreSkipped() throws {
        let helper = try launch(#"echo 'hello'; echo '{"somethingNew":{}}'; echo '{"failed":{"_0":"somethingNew"}}'"#)
        try helper.expect(.exited)
        XCTAssertEqual(helper.events, [.reply(.failed(.init(rawValue: "somethingNew"))), .exited])
    }

    func testStubbornHelperIsKilled() throws {
        let helper = try launch("trap '' TERM INT HUP; echo '{\"shown\":{}}'; while :; do /bin/sleep 0.1; done")
        try helper.expect(.reply(.shown))
        XCTAssertFalse(helper.events.contains(.exited))
        helper.child?.kill()
        try helper.expect(.exited)
    }

    func testWritingToADeadHelperIsHarmless() throws {
        let helper = try launch("exit 1")
        try helper.expect(.exited)
        for _ in 0..<3 { helper.child?.send(.beat) }
        helper.child?.kill()
    }

    func testHelperNoticesTheHostIsGone() throws {
        let helper = try launch("/bin/cat > /dev/null; echo '{\"takenBack\":{}}'")
        helper.child?.send(.beat)
        helper.child = nil
        try helper.expect(.exited)
        XCTAssertEqual(helper.events, [.reply(.takenBack), .exited])
    }

    func testMissingExecutableIsAnError() {
        XCTAssertThrowsError(try ScreenCoverProcess.launch(executable: URL(filePath: "/nowhere/PeaceDeskHost"), arguments: []) { _ in })
    }

    // MARK: 工具

    private func launch(_ script: String) throws -> Launched {
        let launched = Launched()
        launched.child = try ScreenCoverProcess.launch(executable: URL(filePath: "/bin/sh"), arguments: ["-c", script]) { [record = launched.record] event in record.events.withLock { $0.append(event) } }
        return launched
    }

    private final class Record: Sendable { let events = Mutex<[ScreenCoverChildEvent]>([]) }

    private final class Launched {
        let record = Record()
        var child: ScreenCoverChild?
        var events: [ScreenCoverChildEvent] { record.events.withLock(\.self) }

        func expect(_ event: ScreenCoverChildEvent, line: UInt = #line) throws {
            let deadline = ContinuousClock.now + .seconds(10)
            while !events.contains(event) {
                guard .now < deadline else { return XCTFail("等不到，只收到 \(events)", line: line) }
                usleep(2_000)
            }
        }
    }
}

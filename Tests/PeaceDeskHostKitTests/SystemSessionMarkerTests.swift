import XCTest
@testable import PeaceDeskHostKit

final class SystemSessionMarkerTests: SystemTestCase {
    private lazy var url = temporaryDirectory().appendingPathComponent("session-active")

    func testCrashDuringASessionIsNoticedAtNextLaunch() throws {
        XCTAssertFalse(SessionMarker(url: url).hasUnfinishedSession)
        try SessionMarker(url: url).sessionStarted()
        // 换一个实例，等于进程没走到结尾就重启了。
        XCTAssertTrue(SessionMarker(url: url).hasUnfinishedSession)
    }

    func testNormalEndLeavesNothingBehind() throws {
        let marker = SessionMarker(url: url)
        try marker.sessionStarted()
        try marker.sessionStarted()
        marker.sessionEnded()
        XCTAssertFalse(marker.hasUnfinishedSession, "断线重连会重复报开始，一次结束就要清干净")
        marker.sessionEnded()
        XCTAssertFalse(marker.hasUnfinishedSession)
    }

    /// 写不了标记就没法在崩溃后补锁，要让调用方知道。
    func testFailureToMarkIsReported() throws {
        let blocked = url.deletingLastPathComponent()
        try Data().write(to: blocked)
        XCTAssertThrowsError(try SessionMarker(url: url).sessionStarted())
    }
}

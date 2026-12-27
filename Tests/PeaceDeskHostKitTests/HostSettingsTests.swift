import PeaceDeskLink
import XCTest
@testable import PeaceDeskHostKit

final class HostSettingsTests: SystemTestCase {
    /// 1.1 留下的文件里没有后来加的几项。少一项就整份读不出来的话，「已停止接受连接」会跟着丢掉，换个版本就自己又开了门。
    func testSettingsFromTheOldVersionAreStillRead() throws {
        let url = temporaryDirectory().appending(path: "settings.json")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"isAccepting":false,"locksWhenDisconnected":false,"lastConnectedAt":[],"lastPictureAt":788000000}"#.utf8).write(to: url)
        let settings = HostSettings.load(from: url)
        XCTAssertFalse(settings.isAccepting)
        XCTAssertFalse(settings.locksWhenDisconnected)
        XCTAssertNotNil(settings.lastPictureAt)
        XCTAssertNil(settings.recordingApproval)
        XCTAssertNil(settings.hasPaired)
    }

    /// 反过来，换回 1.1 也要读得出来：它只认自己的那几项，多出来的不管。
    func testWhatIsNotSetIsNotWritten() throws {
        let url = temporaryDirectory().appending(path: "settings.json")
        HostSettings(isAccepting: false).save(to: url)
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        XCTAssertEqual(Set(saved.keys), ["isAccepting", "locksWhenDisconnected", "lastConnectedAt"])
        XCTAssertEqual(HostSettings.load(from: url), HostSettings(isAccepting: false))
    }

    // MARK: 录屏授权

    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private func day(_ number: Double) -> Date { start + number * 86_400 }

    /// 先隔 30 天，再隔 90 天。
    func testApprovalRunsOutAfterThirtyThenNinetyDays() {
        var approval = RecordingApproval(confirmedAt: start)
        XCTAssertEqual(approval.expiresAt, day(30))
        approval.pictureTaken(at: day(29))
        XCTAssertEqual(approval, RecordingApproval(confirmedAt: start), "到期之前取到画面，说明不了什么")
        approval.pictureTaken(at: day(40))
        XCTAssertEqual(approval.expiresAt, day(120), "过了日子还取得到，说明当中确认过。哪天确认的不知道，往早了算")
        approval.pictureTaken(at: day(400))
        XCTAssertGreaterThan(approval.expiresAt, day(400))
        XCTAssertLessThanOrEqual(approval.expiresAt, day(490), "隔了很久没用，也不会算到很远以后")
    }

    func testRenewalIsMentionedAWeekAhead() {
        let approval = RecordingApproval(confirmedAt: start)
        XCTAssertFalse(approval.isExpiringSoon(at: day(22)))
        XCTAssertTrue(approval.isExpiringSoon(at: day(24)))
        XCTAssertTrue(approval.isExpiringSoon(at: day(31)))
    }
}

import PeaceDeskCore
import Foundation
import XCTest

final class ScreenCoverMessageTests: XCTestCase {
    func testMessagesSurviveTheTrip() throws {
        for message in [ControllerMessage.setScreenCover(isOn: true), .setScreenCover(isOn: false)] {
            XCTAssertEqual(SessionCoding.decode(ControllerMessage.self, from: try SessionCoding.encode(message)), message)
        }
        for state in [ScreenCoverState.on, .off, .takenBack, .failed(.passwordNotImmediate)] {
            XCTAssertEqual(SessionCoding.decode(HostMessage.self, from: try SessionCoding.encode(HostMessage.screenCover(state))), .screenCover(state))
        }
    }

    /// 以后多了新的原因，这一版说不出是什么，但要知道没遮住。
    func testReasonsFromLaterVersionsAreStillFailures() {
        let later = Data(#"{"screenCover":{"_0":{"failed":{"_0":"somethingNew"}}}}"#.utf8)
        XCTAssertEqual(SessionCoding.decode(HostMessage.self, from: later), .screenCover(.failed(ScreenCoverFailure(rawValue: "somethingNew"))))
    }

    /// 旧版的主控端读欢迎时，不能因为多了一种能力就读不出来。
    func testTheAbilityDoesNotBreakOlderControllers() throws {
        struct OldWelcome: Codable { var name: String, features: Set<HostFeature> }
        let new = HostWelcome(name: "书房", system: "Mac mini", realtimePort: 7_790, realtimeSecret: Data([1]), features: [.sound], abilities: [.coversScreen])
        XCTAssertEqual(SessionCoding.decode(OldWelcome.self, from: try SessionCoding.encode(new))?.features, [.sound])
        XCTAssertEqual(SessionCoding.decode(HostWelcome.self, from: try SessionCoding.encode(new))?.abilities, [.coversScreen])
    }
}

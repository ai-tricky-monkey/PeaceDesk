import PeaceDeskCore
import Foundation
import XCTest

final class SessionMessageTests: XCTestCase {
    func testMessagesSurviveTheTrip() throws {
        let display = DisplayInfo(id: 7, name: "内建显示器", width: 3_456, height: 2_234, refreshRate: 120, scale: 2, isMain: true, isVirtual: false, supportsHDR: true)
        let access = TerminalAccess(userName: "me", hostKeys: ["ssh-ed25519 AAAA"], isRemoteLoginOn: true, isKeyAuthorized: false)
        let fromHost: [HostMessage] = [
            .welcome(HostWelcome(name: "书房", system: "Mac mini", realtimePort: 7_790, realtimeSecret: Data([1, 2]), features: [.sound, .files])),
            .displays([display], showing: nil), .cursor(.hidden), .cursor(.shape(CursorShape(png: Data([9]), width: 16, height: 16, hotSpotX: 1, hotSpotY: 2))),
            .screen(.loginWindow), .problems([.noDisplay, .lockFailed]), .statistics(HostStatistics(width: 10)), .inputSource(name: "拼音"), .terminal(access),
            .goodbye(.takenOver(by: "另一台", address: "10.0.0.2", at: Date(timeIntervalSince1970: 5))), .addresses(["100.90.1.2"]), .lockDelay(seconds: 60),
            .power(.waitingForApps), .unlock(.rejected), .dragging(FileCopy(id: UUID(), count: 3, bytes: 5)), .dragging(FileCopy(id: UUID(), count: 1, bytes: nil)),
            .controlsOnlyChosenApps(true),
        ]
        for message in fromHost { XCTAssertEqual(SessionCoding.decode(HostMessage.self, from: try SessionCoding.encode(message)), message) }
        let request = StreamRequest(display: 7, quality: .sharp, framesPerSecond: 120, wantsHDR: true, virtualDisplay: VirtualDisplayShape(width: 1_728, height: 1_117, scale: 2))
        let fromController: [ControllerMessage] = [.show(request), .switchInputSource, .setLockDelay(seconds: 300), .power(.restart), .unlock(password: Data("a".utf8)), .takeDrag(UUID()), .goodbye]
        for message in fromController { XCTAssertEqual(SessionCoding.decode(ControllerMessage.self, from: try SessionCoding.encode(message)), message) }
    }

    /// 两台 Mac 不会同时更新。旧版发来的没有后来加的几项，照样要读得出来；旧版收到新的，也不能因为多了几项就读不出来。
    func testTheOneOneVersionIsStillUnderstood() throws {
        struct OldWelcome: Codable, Equatable {
            var name: String, system: String, realtimePort: UInt16, realtimeSecret: Data, features: Set<HostFeature>
        }
        struct OldRequest: Codable, Equatable {
            var quality: StreamQuality, framesPerSecond: Int, wantsHDR: Bool, playsSound: Bool, mutesHost: Bool, isWatching: Bool
        }
        let old = OldWelcome(name: "书房", system: "Mac mini", realtimePort: 7_790, realtimeSecret: Data([1]), features: [.sound])
        let read = try XCTUnwrap(SessionCoding.decode(HostWelcome.self, from: try SessionCoding.encode(old)))
        XCTAssertEqual(read, HostWelcome(name: "书房", system: "Mac mini", realtimePort: 7_790, realtimeSecret: Data([1]), features: [.sound]))
        XCTAssertNil(read.abilities)

        var new = read
        (new.model, new.appVersion, new.addresses, new.abilities) = ("Mac16,10", "1.2", ["100.90.1.2"], [.lockDelay])
        XCTAssertEqual(SessionCoding.decode(OldWelcome.self, from: try SessionCoding.encode(new)), old)

        let oldRequest = OldRequest(quality: .sharp, framesPerSecond: 30, wantsHDR: false, playsSound: true, mutesHost: false, isWatching: true)
        let request = try XCTUnwrap(SessionCoding.decode(StreamRequest.self, from: try SessionCoding.encode(oldRequest)))
        XCTAssertEqual(request, StreamRequest(quality: .sharp, framesPerSecond: 30, mutesHost: false, isFrameRateAutomatic: nil))
        XCTAssertEqual(SessionCoding.decode(OldRequest.self, from: try SessionCoding.encode(StreamRequest(framesPerSecond: 120, localShape: VirtualDisplayShape(width: 1, height: 1, scale: 1)))),
                       OldRequest(quality: .automatic, framesPerSecond: 120, wantsHDR: false, playsSound: true, mutesHost: true, isWatching: true))
    }

    /// 以后再加能力时，这一版不能因为不认识新名字就连不上。
    func testAbilitiesFromLaterVersionsDoNotBreakTheWelcome() throws {
        let later = Data(#"{"name":"书房","system":"Mac mini","realtimePort":7790,"realtimeSecret":"AQ==","features":["sound"],"abilities":["lockDelay","somethingNew"],"alsoNew":1}"#.utf8)
        let welcome = try XCTUnwrap(SessionCoding.decode(HostWelcome.self, from: later))
        XCTAssertEqual(welcome.abilities, [.lockDelay, HostAbility(rawValue: "somethingNew")])
    }

    /// 两台 Mac 不会同时更新，已经装出去的那一版要一直连得上。
    func testTheVersionAlreadyInstalledIsStillSupported() {
        XCTAssertTrue(SessionProtocol.supported.contains(1))
        XCTAssertEqual(SessionProtocol.supported.upperBound, SessionProtocol.version)
    }

    /// 旧版不认识拖文件的那几句，当没听见，不能断开。
    func testTheOneOneVersionSkipsWhatItDoesNotKnow() throws {
        enum OldHostMessage: Codable { case inputSource(name: String) }
        enum OldControllerMessage: Codable { case switchInputSource }
        XCTAssertNil(SessionCoding.decode(OldHostMessage.self, from: try SessionCoding.encode(HostMessage.dragging(FileCopy(id: UUID(), count: 1, bytes: 1)))))
        XCTAssertNil(SessionCoding.decode(OldControllerMessage.self, from: try SessionCoding.encode(ControllerMessage.takeDrag(UUID()))))
        XCTAssertNil(SessionCoding.decode(OldHostMessage.self, from: try SessionCoding.encode(HostMessage.controlsOnlyChosenApps(true))), "旧版照旧说没有授权")
    }

    /// 旧版说不出能不能转发端口。那就是不能，不是读不出来。
    func testTerminalAccessOfTheOneOneVersionIsStillUnderstood() throws {
        struct OldAccess: Codable, Equatable {
            var userName: String, port: UInt16, hostKeys: [String], isRemoteLoginOn: Bool, isKeyAuthorized: Bool
        }
        let old = OldAccess(userName: "me", port: 22, hostKeys: ["ssh-ed25519 AAAA"], isRemoteLoginOn: true, isKeyAuthorized: true)
        var access = try XCTUnwrap(SessionCoding.decode(TerminalAccess.self, from: try SessionCoding.encode(old)))
        XCTAssertEqual(access, TerminalAccess(userName: "me", hostKeys: ["ssh-ed25519 AAAA"], isRemoteLoginOn: true, isKeyAuthorized: true))
        XCTAssertNil(access.isForwardingAuthorized)
        access.isForwardingAuthorized = true
        XCTAssertEqual(SessionCoding.decode(OldAccess.self, from: try SessionCoding.encode(access)), old)
        XCTAssertEqual(SessionCoding.decode(TerminalAccess.self, from: try SessionCoding.encode(access)), access)
    }

    /// 旧版认不出「再看一块屏」，读不出来就关掉那一条通道，会话不受影响。份额它也不认识，读的时候当没有。
    func testWatchingAnotherScreenIsNewToTheOneOneVersion() throws {
        enum OldPurpose: Codable { case session, clipboard(toHost: Bool, toController: Bool), files }
        struct OldOpening: Codable { var version: Int, purpose: OldPurpose }
        struct OldRequest: Codable { var display: UInt32?, framesPerSecond: Int }
        let request = StreamRequest(display: 7, share: 0.3), opening = ChannelOpening(purpose: .screen(request))
        let sent = try SessionCoding.encode(opening)
        XCTAssertEqual(SessionCoding.decode(ChannelOpening.self, from: sent), opening)
        XCTAssertNil(SessionCoding.decode(OldOpening.self, from: sent))
        XCTAssertNotNil(SessionCoding.decode(OldOpening.self, from: try SessionCoding.encode(ChannelOpening(purpose: .files))))

        let read = try XCTUnwrap(SessionCoding.decode(OldRequest.self, from: try SessionCoding.encode(request)))
        XCTAssertEqual(read.display, 7)
        XCTAssertEqual(read.framesPerSecond, 60)
        XCTAssertFalse(String(decoding: try SessionCoding.encode(StreamRequest()), as: UTF8.self).contains("share"), "只看一块屏时，发出去的和以前一样")

        let welcome = ScreenWelcome(realtimePort: 50_123, realtimeSecret: Data([1, 2]))
        XCTAssertEqual(SessionCoding.decode(ScreenWelcome.self, from: try SessionCoding.encode(welcome)), welcome)
    }

    /// 再加一块屏也是后来才有的。旧版的被控端读要求时当没有这一项，主控端收到认不出的消息就跳过。
    func testAddedScreensAreNewToTheOneOneVersion() throws {
        enum OldMessage: Codable { case problems([HostProblem]), inputSource(name: String) }
        struct OldRequest: Codable { var display: UInt32?, framesPerSecond: Int }
        let request = StreamRequest(display: 7, addedScreens: [AddedScreen(slot: 2, shape: VirtualDisplayShape(width: 1_728, height: 1_117, scale: 2))])
        XCTAssertEqual(SessionCoding.decode(ControllerMessage.self, from: try SessionCoding.encode(ControllerMessage.show(request))), .show(request))
        XCTAssertEqual(SessionCoding.decode(OldRequest.self, from: try SessionCoding.encode(request))?.display, 7)
        XCTAssertFalse(String(decoding: try SessionCoding.encode(StreamRequest()), as: UTF8.self).contains("addedScreens"), "没加屏时，发出去的和以前一样")

        let message = HostMessage.addedScreens([AddedScreenState(slot: 1, display: nil), AddedScreenState(slot: 2, display: 9)])
        XCTAssertEqual(SessionCoding.decode(HostMessage.self, from: try SessionCoding.encode(message)), message)
        XCTAssertNil(SessionCoding.decode(OldMessage.self, from: try SessionCoding.encode(message)))
    }

    /// 「跟着窗口变」是后来加的。以前存下来的没有这一项；退回旧版时，它看到的就是一块普通的屏。
    func testFollowingTheWindowIsUnknownToOlderVersions() throws {
        struct OldShape: Codable, Equatable { var width: Int, height: Int, scale: Int }
        let shape = VirtualDisplayShape(width: 1_120, height: 704, scale: 2, followsWindow: true), old = OldShape(width: 1_120, height: 704, scale: 2)
        XCTAssertEqual(SessionCoding.decode(VirtualDisplayShape.self, from: try SessionCoding.encode(shape)), shape)
        XCTAssertEqual(SessionCoding.decode(OldShape.self, from: try SessionCoding.encode(shape)), old)
        XCTAssertEqual(SessionCoding.decode(VirtualDisplayShape.self, from: try SessionCoding.encode(old)), VirtualDisplayShape(width: 1_120, height: 704, scale: 2))
        XCTAssertFalse(String(decoding: try SessionCoding.encode(VirtualDisplayShape(width: 1, height: 1, scale: 1)), as: UTF8.self).contains("followsWindow"), "不跟着变时，发出去的和以前一样")
    }

    func testUnknownMessagesAreSkipped() {
        XCTAssertNil(SessionCoding.decode(HostMessage.self, from: Data(#"{"somethingNew":{}}"#.utf8)))
        XCTAssertNil(SessionCoding.decode(HostMessage.self, from: Data("garbage".utf8)))
    }

    func testOnlyAQuittingHostIsWorthReconnectingTo() {
        XCTAssertTrue(SessionEnding.hostQuit.allowsReconnecting)
        XCTAssertFalse(SessionEnding.takenOver(by: "", address: nil, at: .now).allowsReconnecting)
        XCTAssertFalse(SessionEnding.stoppedAtHost.allowsReconnecting)
    }
}

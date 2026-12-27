import PeaceDeskCore
import Foundation
import XCTest

/// 只打开一个应用时，两台 Mac 之间说的话。
final class AppWindowMessageTests: XCTestCase {
    private func window(_ id: UInt32, app: String = "备忘录", title: String = "", width: Int = 900, height: Int = 600) -> AppWindow {
        AppWindow(id: id, app: app, title: title, width: width, height: height)
    }

    func testMessagesSurviveTheTrip() throws {
        for message in [ControllerMessage.listAppWindows, .focusFrontWindow(display: 9)] { XCTAssertEqual(SessionCoding.decode(ControllerMessage.self, from: try SessionCoding.encode(message)), message) }
        let list = HostMessage.appWindows([window(7, title: "购物清单"), window(9, app: "终端")])
        XCTAssertEqual(SessionCoding.decode(HostMessage.self, from: try SessionCoding.encode(list)), list)
        let request = StreamRequest(addedScreens: [AddedScreen(slot: 1, shape: VirtualDisplayShape(width: 1_200, height: 832, scale: 2), window: 7, app: "备忘录")])
        XCTAssertEqual(SessionCoding.decode(StreamRequest.self, from: try SessionCoding.encode(request)), request)
        for problem in [nil, AddedScreenProblem.windowCannotMove, .windowClosed, AddedScreenProblem(rawValue: "somethingNew")] {
            let message = HostMessage.addedScreens([AddedScreenState(slot: 1, display: nil, problem: problem), AddedScreenState(slot: 2, display: 9, window: 8)])
            XCTAssertEqual(SessionCoding.decode(HostMessage.self, from: try SessionCoding.encode(message)), message)
        }
    }

    /// 两台 Mac 不会同时更新：旧版收到认不出的整条跳过，多出来的一项当没看见；它发来的没有这几项，也读得出来。
    func testOlderVersionsAreNotDisturbed() throws {
        enum OldControllerMessage: Codable { case switchInputSource }
        enum OldHostMessage: Codable { case inputSource(name: String), addedScreens([OldState]) }
        struct OldState: Codable, Equatable { var slot: Int, display: UInt32? }
        struct OldScreen: Codable, Equatable { var slot: Int, shape: VirtualDisplayShape }
        for message in [ControllerMessage.listAppWindows, .focusFrontWindow(display: 9)] { XCTAssertNil(SessionCoding.decode(OldControllerMessage.self, from: try SessionCoding.encode(message))) }
        XCTAssertNil(SessionCoding.decode(OldHostMessage.self, from: try SessionCoding.encode(HostMessage.appWindows([window(1)]))))

        let shape = VirtualDisplayShape(width: 1_200, height: 832, scale: 2)
        XCTAssertEqual(SessionCoding.decode(OldScreen.self, from: try SessionCoding.encode(AddedScreen(slot: 1, shape: shape, window: 7, app: "备忘录"))), OldScreen(slot: 1, shape: shape))
        XCTAssertEqual(SessionCoding.decode(AddedScreen.self, from: try SessionCoding.encode(OldScreen(slot: 1, shape: shape))), AddedScreen(slot: 1, shape: shape))
        XCTAssertEqual(SessionCoding.decode(OldState.self, from: try SessionCoding.encode(AddedScreenState(slot: 1, display: nil, problem: .windowClosed, window: 8))), OldState(slot: 1, display: nil))
        XCTAssertEqual(SessionCoding.decode(AddedScreenState.self, from: try SessionCoding.encode(OldState(slot: 2, display: 9))), AddedScreenState(slot: 2, display: 9))
        let plain = String(decoding: try SessionCoding.encode(AddedScreen(slot: 1, shape: shape)), as: UTF8.self) + String(decoding: try SessionCoding.encode(AddedScreenState(slot: 1, display: 9)), as: UTF8.self)
        for name in ["window", "app", "problem"] { XCTAssertFalse(plain.contains(name), "空着的一块屏，发出去的和以前一样") }
    }

    func testTheListIsKeptWithinLimits() {
        XCTAssertEqual(AppWindow.limited([]), [])
        let ordinary = [window(3, title: "一"), window(4, app: "终端", title: "二")]
        XCTAssertEqual(AppWindow.limited(ordinary), ordinary)
        XCTAssertEqual(AppWindow.limited((1...500).map { window($0) }).map(\.id), Array(1...UInt32(AppWindow.most)), "最前面的留着")
        XCTAssertEqual(AppWindow.limited([window(3, title: "一"), window(3, title: "又一个"), window(4)]).map(\.title), ["一", ""], "编号重了只留第一个")
    }

    /// 名字是各个应用起的，名单来自另一台 Mac。一个字后面可以跟着一百万个音调符号，所以按标量数。
    func testNonsenseIsLeftOut() {
        let endless = "长" + String(repeating: "\u{301}", count: 10_000), short = AppWindow.limited([window(1, app: endless, title: endless)])[0]
        XCTAssertEqual(short.app.unicodeScalars.count, 120)
        XCTAssertEqual(short.title.unicodeScalars.count, 120)
        let sizes = [(0, 600), (900, 0), (-5, 600), (.max, 600), (900, .min), (900, 600)]
        XCTAssertEqual(AppWindow.limited(sizes.enumerated().map { window(UInt32($0.offset), width: $0.element.0, height: $0.element.1) }).map(\.id), [5], "大小说不通的不要，后面还要拿它来算")
    }
}

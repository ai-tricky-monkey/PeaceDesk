import PeaceDeskCore
import XCTest

@MainActor final class ApplicationShellTests: XCTestCase {
    /// 主动离开要先告诉对方，对方才会马上锁屏，所以收尾没做完不能退。
    func testQuittingWaitsForTheCleanUp() async {
        let quit = OrderlyQuit(), started = ContinuousClock.now, replied = expectation(description: "可以退了")
        var isClean = false
        let reply = quit.begin(patience: .seconds(5), reply: {
            XCTAssertTrue(isClean)
            replied.fulfill()
        }, cleanUp: {
            try? await Task.sleep(for: .milliseconds(50))
            isClean = true
        })
        XCTAssertEqual(reply, .terminateLater)
        XCTAssertEqual(quit.begin(reply: { XCTFail("只能退一次") }, cleanUp: { XCTFail("收尾只做一次") }), .terminateCancel, "等的时候又按了一次退出")
        await fulfillment(of: [replied], timeout: 5)
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(4))
    }

    func testAStuckCleanUpDoesNotKeepTheApplicationOpen() async {
        let quit = OrderlyQuit(), replied = expectation(description: "可以退了")
        _ = quit.begin(patience: .milliseconds(50), reply: { replied.fulfill() }, cleanUp: { while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(10)) } })
        await fulfillment(of: [replied], timeout: 5)
    }
}

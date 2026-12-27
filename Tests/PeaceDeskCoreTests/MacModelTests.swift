import PeaceDeskCore
import XCTest

@MainActor final class MacModelTests: XCTestCase {
    func testKnownModelsHaveTheirOwnPicture() throws {
        let current = try XCTUnwrap(MacModel.current)
        XCTAssertTrue(current.contains(","), current)
        XCTAssertNotNil(MacModel.picture(of: "Mac16,10"))
    }

    /// 型号是另一台 Mac 发来的，写了什么都不能出错。
    func testAnythingElseHasNone() {
        for text in ["", "Mac999,99", "../../etc/passwd", String(repeating: "长", count: 5_000), "\u{0}"] { XCTAssertNil(MacModel.picture(of: text), String(text.prefix(20))) }
    }
}

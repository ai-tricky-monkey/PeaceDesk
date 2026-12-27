import PeaceDeskCore
import XCTest

final class WebPageTests: XCTestCase {
    /// 只会是我们自己的那几页，网址里也不带别的东西。
    func testEveryPageIsOneOfOurOwn() {
        XCTAssertEqual(WebPage.allCases.map(\.url.absoluteString), [
            "https://ai-tricky-monkey.github.io/PeaceDesk/",
            "https://ai-tricky-monkey.github.io/PeaceDesk/#away",
            "https://ai-tricky-monkey.github.io/PeaceDesk/#faq",
            "https://github.com/ai-tricky-monkey/PeaceDesk/issues/new/choose",
        ])
    }

    /// 人要照着它在另一台 Mac 上敲，越短越好。敲进去还得是同一页。
    func testTheAddressToTypeLeavesOutWhatNobodyTypes() {
        XCTAssertEqual(WebPage.guide.addressToType, "ai-tricky-monkey.github.io/PeaceDesk")
        XCTAssertEqual(WebPage.awayFromHome.addressToType, "ai-tricky-monkey.github.io/PeaceDesk/#away")
    }
}

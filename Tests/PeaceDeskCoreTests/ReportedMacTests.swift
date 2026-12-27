import PeaceDeskCore
import XCTest

final class ReportedMacTests: XCTestCase {
    func testAMacIsDescribedInOneLine() {
        XCTAssertEqual(ReportedMac(version: "1.2", system: "macOS 26.7.1", model: "Mac16,5", chip: "Apple M4 Max").described(running: "PeaceDesk"), "PeaceDesk 1.2，macOS 26.7.1，Mac16,5，Apple M4 Max")
        XCTAssertEqual(ReportedMac(version: "1.2.1", system: "Mac mini · macOS 26.4", model: "Mac16,10").described(running: "PeaceDeskHost"), "PeaceDeskHost 1.2.1，macOS 26.4，Mac16,10", "另一台 Mac 没说芯片，系统前面带着机型的名字")
        for model in ["VirtualMac2,1", "iMac21,2", "Macmini9,1", "MacBookPro18,3", "MacBookAir10,1", "MacPro7,1"] {
            XCTAssertEqual(ReportedMac(version: "1.2", system: "macOS 26.4", model: model).described(running: "PeaceDesk"), "PeaceDesk 1.2，macOS 26.4，\(model)")
        }
    }

    /// 会公开贴出去。长得不像的一概不写，不管里面是什么。
    func testAnythingElseIsLeftOut() {
        for text in ["张三的 MacBook Pro", "demo@example.com", "192.0.2.10", "macOS 192.0.2.10", "2001:db8::1", "study.tailnet.ts.net", "C02ZX0ABCDEF", "Mac16,10 张三", "1.2 demo", "Apple M4 张三", "", String(repeating: "1", count: 10_000)] {
            XCTAssertEqual(ReportedMac(version: text, system: text, model: text, chip: text).described(running: "PeaceDesk"), "PeaceDesk 版本不知道，系统不知道，机型不知道", text)
        }
    }

    func testThisMacIsRecognized() {
        let text = ReportedMac.current.described(running: "PeaceDesk")
        XCTAssertTrue(text.contains("，macOS \(ProcessInfo.processInfo.operatingSystemVersion.majorVersion)."), text)
        XCTAssertTrue(text.contains("，Apple M"), text)
        XCTAssertFalse(text.contains("机型不知道"), text)
    }
}

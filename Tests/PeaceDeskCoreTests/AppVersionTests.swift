import PeaceDeskCore
import XCTest

final class AppVersionTests: XCTestCase {
    func testReadsWhatWeWouldTagARelease() throws {
        for (text, shown) in [("v0.9.0", "0.9.0"), ("0.9.0", "0.9.0"), ("V1.2", "1.2"), ("0.10", "0.10"), ("2", "2"), ("2026.12.27.1", "2026.12.27.1")] {
            XCTAssertEqual(try XCTUnwrap(AppVersion(text), text).description, shown)
        }
    }

    /// 按数字比，不按文字比：0.10 在 0.9 后面。
    func testOrder() throws {
        let versions = try ["0.9", "0.9.1", "0.9.2", "0.10", "0.10.0.1", "1", "1.2", "1.2.10", "2.0"].map { try XCTUnwrap(AppVersion($0)) }
        for (index, version) in versions.enumerated() {
            for later in versions[(index + 1)...] {
                XCTAssertLessThan(version, later)
                XCTAssertFalse(later < version)
                XCTAssertNotEqual(version, later)
            }
        }
        XCTAssertEqual(AppVersion("0.9"), AppVersion("v0.9.0"), "少写一段零不算新版")
        XCTAssertFalse(try XCTUnwrap(AppVersion("0.9")) < XCTUnwrap(AppVersion("0.9.0")))
    }

    /// 读不懂就当没有。带后缀的多半是试用版，不能推给所有人。
    func testAnythingElseIsNotAVersion() {
        for text in ["", "v", "vv1.0", "1.", ".1", "1..2", "1.2.3.4.5", "0.9.1-beta", "0.9.1-beta.2", "0.9.1rc1", "0.9.1+build7", "v 1.0", " 1.0", "1.0 ", "1.0\n", "-1.0", "+1.0", "1,0", "１.０", "١.٠", "latest", "1.1234567",
                     String(repeating: "9", count: 100_000), String(repeating: "1.", count: 100_000) + "1"] {
            XCTAssertNil(AppVersion(text), String(text.prefix(40)))
        }
    }

    func testSurvivesBeingSaved() throws {
        let saved = try JSONEncoder().encode([try XCTUnwrap(AppVersion("v0.9.1"))])
        XCTAssertEqual(try JSONDecoder().decode([AppVersion].self, from: saved).map(\.description), ["0.9.1"])
        XCTAssertThrowsError(try JSONDecoder().decode([AppVersion].self, from: Data(#"["随便什么"]"#.utf8)))
    }
}

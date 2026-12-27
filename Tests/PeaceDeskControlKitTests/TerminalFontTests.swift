import AppKit
import XCTest
@testable import PeaceDeskControlKit

/// 终端的字体和字号：记得住，只收等宽的。偏好只记在内存里。
@MainActor final class TerminalFontTests: XCTestCase {
    private let memory = TerminalFont.Memory()
    /// 每次都新建，等于关掉应用再打开。
    private var font: TerminalFont { .inMemory(memory) }

    private func installed(_ name: String, _ size: CGFloat = 13) throws -> NSFont { try XCTUnwrap(NSFont(name: name, size: size), "这台 Mac 上没有 \(name)") }

    func testStartsWithTheSystemFont() {
        XCTAssertEqual(font.current, .monospacedSystemFont(ofSize: 13, weight: .regular))
        XCTAssertTrue(font.isSystem)
    }

    func testFontAndSizeAreStillThereNextTime() throws {
        font.use(try installed("Menlo-Regular", 17))
        XCTAssertEqual(font.current, try installed("Menlo-Regular", 17))
        font.setSize(20)
        XCTAssertEqual(font.current, try installed("Menlo-Regular", 20))
        XCTAssertFalse(font.isSystem)
        // 用回系统字体，字号照旧。
        font.useSystem()
        XCTAssertEqual(font.current, .monospacedSystemFont(ofSize: 20, weight: .regular))
        XCTAssertTrue(font.isSystem)
    }

    func testTheSizeStaysReadable() {
        for (asked, given) in [(0, 8), (7.5, 8), (12.5, 12.5), (41, 40), (10_000, 40)] as [(CGFloat, CGFloat)] {
            font.setSize(asked)
            XCTAssertEqual(font.current.pointSize, given)
        }
    }

    /// 卸掉的先用系统的顶上，装回来还是原来选的那种。
    func testAFontThatIsGoneFallsBackToTheSystemOne() throws {
        for name in ["NoSuchFont-Regular", "", ".NoSuchSystemFont", "Helvetica"] {
            memory.values = ["terminalFontName": name, "terminalFontSize": 15.0]
            XCTAssertEqual(font.current, .monospacedSystemFont(ofSize: 15, weight: .regular), name)
            XCTAssertFalse(font.isSystem, "名字要留着，也要让人能点「用回系统字体」")
        }
        // 存的东西不对也不能出错。
        memory.values = ["terminalFontName": 7, "terminalFontSize": "很大"]
        XCTAssertEqual(font.current, .monospacedSystemFont(ofSize: 13, weight: .regular))
    }

    /// 系统自己的字体按名字找不回来，存了名字，下次就认不出。
    func testTheSystemFontIsNotRememberedByName() {
        font.use(.monospacedSystemFont(ofSize: 18, weight: .regular))
        XCTAssertEqual(font.current, .monospacedSystemFont(ofSize: 18, weight: .regular))
        XCTAssertTrue(font.isSystem)
    }

    /// 自己量，不听字体自己怎么说：有的说等宽却不是，有的是却不说。
    func testMonospacedMeansEveryLetterIsAsWide() throws {
        for name in ["Menlo-Regular", "Menlo-BoldItalic", "Monaco", "CourierNewPSMT"] { XCTAssertTrue(try installed(name).isMonospaced, name) }
        XCTAssertTrue(NSFont.monospacedSystemFont(ofSize: 13, weight: .regular).isMonospaced)
        for name in ["Helvetica", "PingFangSC-Regular", "Zapfino", "Symbol", "ZapfDingbatsITC", "AppleColorEmoji"] { XCTAssertFalse(try installed(name).isMonospaced, name) }
        // 数字等宽、字母不等宽的不算。
        XCTAssertFalse(NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular).isMonospaced)
    }
}

extension TerminalFont {
    final class Memory {
        var values: [String: Any] = [:]
        var panelsOpened = 0
    }

    /// 不往这台 Mac 上写，也不打开字体面板。
    static func inMemory(_ memory: Memory = Memory()) -> TerminalFont {
        TerminalFont(load: { memory.values[$0] }, save: { memory.values[$0] = $1 }, openPanel: { memory.panelsOpened += 1 })
    }
}

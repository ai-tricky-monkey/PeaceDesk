import PeaceDeskCore
import XCTest

final class LogTailTests: XCTestCase {
    private let folder = FileManager.default.temporaryDirectory.appending(path: "peacedesk-tail-\(UUID().uuidString)")
    private var log: URL { folder.appending(path: "a.log") }

    override func setUpWithError() throws { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: folder) }

    private func write(_ text: String, older: String? = nil) throws {
        try Data(text.utf8).write(to: log)
        if let older { try Data(older.utf8).write(to: folder.appending(path: "a.log.1")) }
    }

    func testAMissingLogIsEmpty() { XCTAssertEqual(LogTail.lines(of: log, maxBytes: 100), []) }

    /// 从中间读起，开头多半落在一行的半截上，中文还会落在一个字的半截上。
    func testOnlyWholeLinesAreRead() throws {
        try write("第一行\n第二行\n第三行\n写到一半")
        XCTAssertEqual(LogTail.lines(of: log, maxBytes: 1_000), ["第一行", "第二行", "第三行"])
        let size = "第一行\n第二行\n第三行\n写到一半".utf8.count
        XCTAssertEqual(LogTail.lines(of: log, maxBytes: size - 1), ["第二行", "第三行"])
        XCTAssertEqual(LogTail.lines(of: log, maxBytes: size - 14), ["第三行"])
        XCTAssertEqual(LogTail.lines(of: log, maxBytes: 5), [])
    }

    /// 日志刚换过一份时，正在写的那份里只有几行。
    func testTheOlderFileFillsUpTheRest() throws {
        try write("新一\n新二\n", older: "旧一\n旧二\n旧三\n")
        XCTAssertEqual(LogTail.lines(of: log, maxBytes: 1_000), ["旧一", "旧二", "旧三", "新一", "新二"])
        XCTAssertEqual(LogTail.lines(of: log, maxBytes: 14 + 10), ["旧三", "新一", "新二"])
        XCTAssertEqual(LogTail.lines(of: log, maxBytes: 14), ["新一", "新二"])
    }

    func testBytesThatAreNotTextAreSkipped() throws {
        try (Data("好的\n".utf8) + Data([0xFF, 0xFE, 0x00, 0x0A, 0x0A]) + Data("也好\n".utf8)).write(to: log)
        XCTAssertEqual(LogTail.lines(of: log, maxBytes: 1_000), ["好的", "", "也好"])
    }
}

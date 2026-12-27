import XCTest
@testable import PeaceDeskHostKit

final class SystemCommandTests: XCTestCase {
    func testReturnsExitCodeAndBothOutputs() async {
        let result = await SystemCommand.run("/bin/sh", ["-c", "echo out; echo err >&2; exit 3"])
        XCTAssertEqual(result.exitCode, 3)
        XCTAssertEqual(Set(result.output.split(separator: "\n")), ["out", "err"], "launchctl 把原因写在标准错误里")
    }

    /// 输出比管道的缓冲区大，等退出之前就要一直读，否则子进程写不完、父进程等不到。
    func testLargeOutputDoesNotStall() async {
        let result = await SystemCommand.run("/bin/sh", ["-c", "head -c 300000 /dev/zero | tr '\\0' x"])
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(result.output.count, 300_000)
    }

    func testStuckCommandIsKilledAtTheDeadline() async throws {
        let start = ContinuousClock.now
        let result = await SystemCommand.run("/bin/sh", ["-c", "echo $$; exec sleep 5"], timeout: .milliseconds(500))
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(2))
        XCTAssertNil(result.exitCode)
        let pid = try XCTUnwrap(pid_t(result.output.trimmingCharacters(in: .whitespacesAndNewlines)))
        XCTAssertEqual(kill(pid, 0), -1, "超时的子进程不能留在后台")
    }

    /// 命令自己结束了，但留下一个还占着输出管道的后台进程。
    func testLeftoverChildHoldingThePipeDoesNotStall() async throws {
        let start = ContinuousClock.now
        let result = await SystemCommand.run("/bin/sh", ["-c", "sleep 3 & echo $!"], timeout: .seconds(1))
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(2))
        XCTAssertEqual(result.exitCode, 0)
        kill(try XCTUnwrap(pid_t(result.output.trimmingCharacters(in: .whitespacesAndNewlines))), SIGKILL)
    }

    func testMissingProgramIsAFailureNotACrash() async {
        let result = await SystemCommand.run("/nonexistent/peacedesk", [])
        XCTAssertNil(result.exitCode)
        XCTAssertFalse(result.output.isEmpty)
    }
}

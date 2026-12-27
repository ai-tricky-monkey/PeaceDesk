import XCTest
@testable import PeaceDeskHostKit

final class SystemSingleInstanceTests: SystemTestCase {
    private lazy var url = temporaryDirectory().appendingPathComponent("instance.lock")

    func testSecondCopyIsRefusedUntilTheFirstLeaves() throws {
        let first = try XCTUnwrap(SingleInstance.acquire(at: url))
        XCTAssertNil(try SingleInstance.acquire(at: url))
        first.release()
        first.release()
        let second = try XCTUnwrap(SingleInstance.acquire(at: url), "放锁之后别人就能进来")
        XCTAssertNil(try SingleInstance.acquire(at: url), "前一份多放一次锁，不能把后一份的也放掉")
        withExtendedLifetime((first, second)) {}
    }

    func testLockIsFreedWhenItsOwnerGoesAway() throws {
        do {
            let owner = try XCTUnwrap(SingleInstance.acquire(at: url))
            withExtendedLifetime(owner) {}
        }
        XCTAssertNotNil(try SingleInstance.acquire(at: url))
    }

    /// 别的进程拿着锁时进不来；它被强行结束后不留残留。
    func testLockDiesWithItsProcess() async throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let other = Process(), started = Pipe()
        other.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        other.arguments = ["-e", "use Fcntl ':flock'; open F, '>>', shift; flock F, LOCK_EX; $| = 1; print 1; sleep 30", url.path]
        other.standardOutput = started
        try other.run()
        XCTAssertEqual(try started.fileHandleForReading.read(upToCount: 1)?.count, 1)
        XCTAssertNil(try SingleInstance.acquire(at: url))
        let patient = Task { [url] in try await SingleInstance.acquire(at: url, waitingUpTo: .seconds(5)) }
        try await Task.sleep(for: .milliseconds(50))
        kill(other.processIdentifier, SIGKILL)
        let mine = try await patient.value
        XCTAssertNotNil(mine, "launchd 拉起的那份要等手动打开的那份退出")
    }

    func testWaitingGivesUpInTheEnd() async throws {
        let owner = try XCTUnwrap(SingleInstance.acquire(at: url))
        let start = ContinuousClock.now
        let other = try await SingleInstance.acquire(at: url, waitingUpTo: .milliseconds(100))
        XCTAssertNil(other)
        XCTAssertGreaterThanOrEqual(ContinuousClock.now - start, .milliseconds(100))
        withExtendedLifetime(owner) {}
    }

    /// 远程终端的 shell 会比被控端活得久。它要是继承了锁，被控端崩溃后就再也起不来。
    func testChildProcessesDoNotInheritTheLock() throws {
        let owner = try XCTUnwrap(SingleInstance.acquire(at: url))
        var pid: pid_t = 0
        var arguments = [strdup("/bin/sleep"), strdup("30"), nil]
        defer { arguments.forEach { free($0) } }
        XCTAssertEqual(posix_spawn(&pid, "/bin/sleep", nil, nil, &arguments, nil), 0)
        defer {
            kill(pid, SIGKILL)
            waitpid(pid, nil, 0)
        }
        owner.release()
        XCTAssertNotNil(try SingleInstance.acquire(at: url))
    }

    func testUnusableLockFileIsAnErrorNotARefusal() throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        XCTAssertThrowsError(try SingleInstance.acquire(at: url), "当成「已经有一份在跑」的话，被控端会一声不响地退出")
    }
}

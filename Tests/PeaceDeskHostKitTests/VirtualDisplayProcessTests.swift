import Synchronization
import XCTest
@testable import PeaceDeskHostKit

/// 父进程一侧的进程和管道。子进程用 /bin/sh 冒充，不涉及屏幕。
final class VirtualDisplayProcessTests: XCTestCase {
    func testCommandsAndRepliesTravelAsLines() throws {
        let helper = try launch("read line; case $line in *1728*) echo '{\"created\":{\"_0\":7}}';; esac; read line; case $line in *arrange*) echo '{\"arranged\":{\"_0\":true}}';; esac; cat")
        defer { helper.child.kill() }
        helper.child.send(.create(VirtualDisplaySpec(request: try VirtualDisplayRequest(width: 1728, height: 1116, scale: 2, refreshRate: .hz60, isHDR: false), dynamicRange: .standard, isSalted: false)))
        try helper.expect(.reply(.created(7)))
        helper.child.send(.arrange([.init(id: 7, x: 0, y: 0)]))
        try helper.expect(.reply(.arranged(true)))
    }

    func testCrashIsReported() throws {
        try launch("kill -KILL $$").expect(.exited)
        try launch("exit 0").expect(.exited)
    }

    func testStubbornHelperIsKilled() throws {
        let helper = try launch("trap '' TERM INT HUP; echo '{\"created\":{\"_0\":7}}'; while :; do sleep 1; done")
        try helper.expect(.reply(.created(7)))
        helper.child.kill()
        try helper.expect(.exited)
        helper.child.kill()
    }

    func testNonsenseFromTheHelperIsAFailureNotACrash() throws {
        let helper = try launch("echo 'dyld: something'; exec cat")
        defer { helper.child.kill() }
        try helper.expect(where: { if case .reply(.failed) = $0 { true } else { false } })
    }

    func testHelperFloodingUsIsKilled() throws {
        try launch("exec tr '\\0' x < /dev/zero").expect(.exited)
    }

    /// 小进程先没了，写它只能算失败；默认的 SIGPIPE 会结束整个被控端。
    func testWritingToADeadHelperIsHarmless() throws {
        let helper = try launch("exec 0<&-; echo '{\"arranged\":{\"_0\":true}}'; exec sleep 5")
        defer { helper.child.kill() }
        try helper.expect(.reply(.arranged(true)))
        for _ in 0..<3 { helper.child.send(.arrange([])) }
    }

    func testMissingExecutableIsAnError() {
        XCTAssertThrowsError(try VirtualDisplayProcess.launch(executable: URL(filePath: "/nonexistent/PeaceDeskHost"), arguments: []) { _ in }) {
            guard case VirtualDisplayError.helperFailed = $0 else { return XCTFail("\($0)") }
        }
    }

    /// 父进程没了，小进程要能从标准输入关闭得知。终端里的 shell 之类的子进程可能活得比被控端久，不能让它们也拿着这一端。
    func testHelperNoticesTheParentIsGoneEvenIfOtherChildrenLiveOn() throws {
        var helper: Launched? = try launch("echo '{\"created\":{\"_0\":7}}'; exec cat")
        try helper?.expect(.reply(.created(7)))
        var bystander = pid_t()
        var arguments: [UnsafeMutablePointer<CChar>?] = [strdup("/bin/sleep"), strdup("30"), nil]
        defer { arguments.forEach { free($0) } }
        XCTAssertEqual(posix_spawn(&bystander, "/bin/sleep", nil, nil, &arguments, nil), 0)
        defer { kill(bystander, SIGKILL); waitpid(bystander, nil, 0) }
        let events = helper!.events
        helper = nil
        try events.expect(where: { $0 == .exited })
    }

    func testDescriptorsAreGivenBack() throws {
        func openDescriptors() -> Int { (0..<Int32(getdtablesize())).filter { fcntl($0, F_GETFD) != -1 }.count }
        try launch("exit 0").expect(.exited)
        let before = openDescriptors()
        for _ in 0..<10 { try launch("exit 0").expect(.exited) }
        let deadline = ContinuousClock.now + .seconds(5)
        while openDescriptors() > before, .now < deadline { usleep(5_000) }
        XCTAssertLessThanOrEqual(openDescriptors(), before)
    }

    // MARK: 工具

    private func launch(_ script: String) throws -> Launched {
        let events = Events()
        return Launched(child: try VirtualDisplayProcess.launch(executable: URL(filePath: "/bin/sh"), arguments: ["-c", script]) { events.append($0) }, events: events)
    }

    private struct Launched {
        let child: VirtualDisplayChild
        let events: Events

        func expect(_ event: VirtualDisplayChildEvent, line: UInt = #line) throws { try events.expect(line: line, where: { $0 == event }) }
        func expect(line: UInt = #line, where isExpected: (VirtualDisplayChildEvent) -> Bool) throws { try events.expect(line: line, where: isExpected) }
    }

    private final class Events: Sendable {
        private let events = Mutex<[VirtualDisplayChildEvent]>([])

        func append(_ event: VirtualDisplayChildEvent) { events.withLock { $0.append(event) } }

        func expect(line: UInt = #line, where isExpected: (VirtualDisplayChildEvent) -> Bool) throws {
            let deadline = ContinuousClock.now + .seconds(10)
            while !events.withLock({ $0.contains(where: isExpected) }) {
                guard .now < deadline else { return XCTFail("等不到，只收到 \(events.withLock(\.self))", line: line) }
                usleep(2_000)
            }
        }
    }
}

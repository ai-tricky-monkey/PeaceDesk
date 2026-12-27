import CoreGraphics
import Synchronization
import XCTest
@testable import PeaceDeskHostKit

/// 小进程一侧。这里从不创建真的虚拟屏。
@MainActor final class VirtualDisplayHelperTests: XCTestCase {
    // MARK: 启动参数

    func testOnlyTheExactArgumentTurnsTheProcessIntoAHelper() {
        XCTAssertTrue(VirtualDisplayHelper.isRequested(["/Applications/PeaceDeskHost.app/Contents/MacOS/PeaceDeskHost", VirtualDisplayHelper.argument]))
        for arguments in [[], ["PeaceDeskHost"], [VirtualDisplayHelper.argument], ["PeaceDeskHost", "--other"], ["PeaceDeskHost", VirtualDisplayHelper.argument + "x"], ["PeaceDeskHost", "--other", VirtualDisplayHelper.argument]] {
            XCTAssertFalse(VirtualDisplayHelper.isRequested(arguments), "\(arguments)")
        }
    }

    func testNormalLaunchReturnsAtOnce() {
        VirtualDisplayHelper.runIfRequested(arguments: ["PeaceDeskHost"])
        VirtualDisplayHelper.runIfRequested(arguments: CommandLine.arguments)
    }

    /// 参数匹配时真的接管进程、跑起事件循环，标准输入一关就退出。
    /// 子进程就是再开一份 xctest，只跑这一条；从头到尾不给它建屏的命令，所以不会真的建屏。
    func testMatchingArgumentTakesOverTheProcessUntilStdinCloses() async throws {
        if ProcessInfo.processInfo.environment["VIRTUAL_DISPLAY_HELPER_TEST"] != nil {
            VirtualDisplayHelper.runIfRequested(arguments: ["PeaceDeskHost", VirtualDisplayHelper.argument])
            return XCTFail("不该返回")
        }
        let events = Mutex<[VirtualDisplayChildEvent]>([])
        let arguments = ["VIRTUAL_DISPLAY_HELPER_TEST=1", CommandLine.arguments[0], "-XCTest", "PeaceDeskHostKitTests.VirtualDisplayHelperTests/\(#function.dropLast(2))", Bundle(for: Self.self).bundlePath]
        var child: VirtualDisplayChild? = try VirtualDisplayProcess.launch(executable: URL(filePath: "/usr/bin/env"), arguments: arguments) { event in events.withLock { $0.append(event) } }
        child?.send(.arrange([]))
        try await waitUntil { events.withLock { $0.contains(.reply(.arranged(false))) } }
        XCTAssertFalse(events.withLock { $0.contains(.exited) })
        child = nil
        try await waitUntil { events.withLock { $0.contains(.exited) } }
    }

    // MARK: 逐行 JSON

    func testMessagesSurviveCoding() throws {
        let commands: [VirtualDisplayCommand] = [
            .create(try spec(range: .referenceHDR, isSalted: true)),
            .arrange([.init(id: 7, x: 0, y: 0), .init(id: 1, x: -1728, y: 34)]),
        ]
        XCTAssertEqual(try commands.map { try JSONDecoder().decode(VirtualDisplayCommand.self, from: VirtualDisplayLines.encode($0)) }, commands)
        let replies: [VirtualDisplayReply] = [.created(7), .arranged(true), .failed("第一行\n第二行")]
        XCTAssertEqual(try replies.map { try JSONDecoder().decode(VirtualDisplayReply.self, from: VirtualDisplayLines.encode($0)) }, replies)
        for line in replies.map({ VirtualDisplayLines.encode($0) }) { XCTAssertEqual(line.filter { $0 == UInt8(ascii: "\n") }.count, 1, "内容里的换行必须转义，否则会被拆成两条") }
    }

    func testLinesAreReassembledFromAnyChunks() throws {
        XCTAssertEqual(try lines(writing: ["one\ntw", "o\n\nthr", "ee\nunfinished"]), ["one", "two", "", "three"])
    }

    func testAnEndlessLineIsCutOff() throws {
        let endless = String(repeating: "x", count: VirtualDisplayLines.longest * 2)
        XCTAssertEqual(try lines(writing: ["ok\n", endless, "\nafter\n"]).map(\.count), [2])
    }

    // MARK: 建屏

    func testCreatesOneDisplayAndReportsItsID() throws {
        let helper = FakeHelperSide()
        helper.receive(.create(try spec()))
        XCTAssertEqual(helper.replies, [.created(42)])
        XCTAssertEqual(helper.created, [try spec()])
    }

    /// 一个进程只管一块屏：要换就换进程，切换过模式的屏在进程退出前撤不掉。
    func testRefusesASecondDisplay() throws {
        let helper = FakeHelperSide()
        helper.receive(.create(try spec()))
        helper.receive(.create(try spec(range: .referenceHDR)))
        XCTAssertEqual(helper.created.count, 1)
        guard case .failed = helper.replies.last else { return XCTFail("\(helper.replies)") }
    }

    /// 显示器还没亮、或者同一身份的旧屏还没撤干净时，系统会拒绝创建，过一会儿就好。
    func testKeepsTryingWhileTheSystemRefuses() async throws {
        let helper = FakeHelperSide()
        helper.refusals = 3
        helper.receive(.create(try spec()))
        XCTAssertEqual(helper.replies, [])
        try await waitUntil { !helper.replies.isEmpty }
        XCTAssertEqual(helper.replies, [.created(42)])
    }

    func testReportsWhyCreationFailed() throws {
        let helper = FakeHelperSide()
        helper.failure = .helperFailed("系统拒绝了这个模式")
        helper.receive(.create(try spec()))
        guard case .failed(let reason) = helper.replies.last else { return XCTFail("\(helper.replies)") }
        XCTAssertTrue(reason.contains("系统拒绝了这个模式"), reason)
    }

    func testArrangesOnlyWhileHoldingADisplay() throws {
        let helper = FakeHelperSide(), placements = [VirtualDisplayPlacement(id: 42, x: 0, y: 0), .init(id: 1, x: -1728, y: 0)]
        helper.receive(.arrange(placements))
        XCTAssertEqual(helper.replies, [.arranged(false)])
        XCTAssertEqual(helper.arranged, [])
        helper.receive(.create(try spec()))
        helper.receive(.arrange(placements))
        XCTAssertEqual(helper.replies, [.arranged(false), .created(42), .arranged(true)])
        XCTAssertEqual(helper.arranged, [placements])
        helper.refusesToArrange = true
        helper.receive(.arrange(placements))
        XCTAssertEqual(helper.replies.last, .arranged(false))
    }

    func testNonsenseIsAnsweredWithAFailure() {
        for line in ["", "{}", "[]", "hello", #"{"create":{}}"#, #"{"create":{"_0":{"request":{"width":3840,"height":2160,"scale":1,"refreshRate":60,"isHDR":false},"dynamicRange":"standard","isSalted":false}}}"#] {
            let helper = FakeHelperSide()
            helper.session.handle(Data(line.utf8))
            guard case .failed = helper.replies.last else { XCTFail(line); continue }
            XCTAssertEqual(helper.created, [])
        }
    }

    // MARK: 工具

    private func spec(range: VirtualDisplayDynamicRange = .standard, isSalted: Bool = false) throws -> VirtualDisplaySpec {
        VirtualDisplaySpec(request: try VirtualDisplayRequest(width: 1728, height: 1116, scale: 2, refreshRate: .hz60, isHDR: range != .standard), dynamicRange: range, isSalted: isSalted)
    }

    private func lines(writing chunks: [String]) throws -> [String] {
        let pipe = Pipe()
        let writer = Thread {
            // 读的一方提前不读了，这里会写失败，不影响结果。
            _ = fcntl(pipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
            for chunk in chunks { try? pipe.fileHandleForWriting.write(contentsOf: Data(chunk.utf8)) }
            try? pipe.fileHandleForWriting.close()
        }
        writer.start()
        var lines: [String] = []
        VirtualDisplayLines.read(from: pipe.fileHandleForReading.fileDescriptor) { lines.append(String(decoding: $0, as: UTF8.self)) }
        try pipe.fileHandleForReading.close()
        return lines
    }

    private func waitUntil(_ isDone: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while !isDone(), .now < deadline { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(isDone(), "等不到")
    }
}

/// 替掉系统调用的小进程。
@MainActor private final class FakeHelperSide {
    var refusals = 0
    var failure: VirtualDisplayError?
    var refusesToArrange = false
    private(set) var created: [VirtualDisplaySpec] = []
    private(set) var arranged: [[VirtualDisplayPlacement]] = []
    private(set) var replies: [VirtualDisplayReply] = []
    private(set) lazy var session = VirtualDisplayHelperSession(
        retryInterval: 0.001,
        create: { [unowned self] spec in
            if let failure { throw failure }
            refusals -= 1
            if refusals >= 0 { return nil }
            created.append(spec)
            return (NSObject(), 42)
        },
        arrange: { [unowned self] placements in
            guard !refusesToArrange else { return false }
            arranged.append(placements)
            return true
        },
        reply: { [unowned self] in replies.append($0) })

    func receive(_ command: VirtualDisplayCommand) { session.handle(VirtualDisplayLines.encode(command)) }
}

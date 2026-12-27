import CryptoKit
import Synchronization
import XCTest
@testable import PeaceDeskShare

final class FileRulesTests: XCTestCase {
    private func makeFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("peacedesk-files-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    // MARK: 名字

    func testNumberGoesBeforeTheExtension() {
        for (name, second) in ["照片.jpg": "照片 2.jpg", "没有扩展名": "没有扩展名 2", ".bashrc": ".bashrc 2", "v1.2": "v1.2 2", "备份.tar.gz": "备份.tar 2.gz", "第 3. 版": "第 3. 版 2", "x.": "x. 2", "照片 2.jpg": "照片 2 2.jpg"] {
            XCTAssertEqual(Array(FileName.candidates(for: name).prefix(2)), [name, second])
        }
    }

    func testNumberedNameStaysWithinTheSystemLimit() throws {
        for name in [String(repeating: "长", count: 251) + ".jpg", String(repeating: "👩‍👩‍👧", count: 31) + ".jpg", String(repeating: "长", count: 255)] {
            try FileName.check(name)
            for candidate in FileName.candidates(for: name).prefix(12) {
                try FileName.check(candidate)
                XCTAssertEqual(name.hasSuffix(".jpg"), candidate.hasSuffix(".jpg"))
            }
            XCTAssertEqual(Set(FileName.candidates(for: name).prefix(12)).count, 12)
        }
    }

    func testOrdinaryNamesAreAccepted() throws {
        for name in ["a b", "报告（终稿）.docx", "👩‍👩‍👧.png", "🏴󠁧󠁢󠁥󠁮󠁧󠁿", "\u{200E}WhatsApp 图片.jpg", "a:b", "…", "~", "-rf", ".DS_Store", "é", "e\u{301}"] { XCTAssertNoThrow(try FileName.check(name), name) }
        try FileName.check(["一层", "二层", "文件.txt"])
    }

    // MARK: 报错

    func testReasonFromTheOtherSideCannotForgeTheMessage() throws {
        let forged = Data(#"{"kind":"以后才有的原因","detail":"第一行\n\u202E第二行\#(String(repeating: "长", count: 500))"}"#.utf8)
        let problem = try JSONDecoder().decode(FileProblem.self, from: forged)
        XCTAssertEqual(problem.kind, .other)
        XCTAssertTrue(problem.detail.hasPrefix("第一行第二行长"))
        XCTAssertEqual(problem.detail.count, 200)
        // 被隐私保护拦下来的，要到出事的那台 Mac 上去放行，两边的应用名字不一样。
        let here = FileProblem(.blockedByPrivacy), there = try JSONDecoder().decode(FileProblem.self, from: JSONEncoder().encode(here))
        XCTAssertTrue(here.localizedDescription.contains("这台 Mac") && here.localizedDescription.contains("允许 PeaceDesk 访问"), here.localizedDescription)
        XCTAssertTrue(there.localizedDescription.contains("那台 Mac") && there.localizedDescription.contains("允许 PeaceDeskHost 访问"), there.localizedDescription)
        let known = FileProblem(.noSpace, "还差 1 GB")
        XCTAssertEqual(try JSONDecoder().decode(FileProblem.self, from: JSONEncoder().encode(known)), known)
    }

    // MARK: 接收

    private let version = FileVersion(size: 10, seconds: 1_600_000_000, nanoseconds: 0)

    private func offer(_ name: String, _ version: FileVersion) -> FileOffer { FileOffer(path: [name], source: name, version: version, isRetry: false) }

    /// 收到一半就停下，返回那个半截。
    private func leavePartial(of name: String, in folder: URL) async throws -> URL {
        let receiver = FileReceiver(destination: folder)
        _ = try await receiver.standings(of: [offer(name, version)], laterBytes: 0)
        try await receiver.begin(0, version: version, permissions: 0o644, offset: 0)
        try await receiver.write(Data([1, 2, 3]))
        await receiver.close()
        return folder.appendingPathComponent(FileName.partial(of: name))
    }

    func testPartialsNobodyCameBackForAreRemoved() async throws {
        let folder = try makeFolder(), other = try folder.addFile("别人的.part", Data())
        _ = try await leavePartial(of: "旧", in: folder)
        try await Task.sleep(for: .milliseconds(300))
        let recent = try await leavePartial(of: "新", in: folder)
        // 收尾时修改时间会改成源文件的，可能是很多年前，不能据此当作没人要了。
        recent.setModified(timespec(tv_sec: 1_000_000_000, tv_nsec: 0))
        XCTAssertEqual(recent.status.st_mode & 0o777, 0o600, "没收完的只有自己能读")
        var limits = FileLimits()
        limits.partialLifetime = 0.25
        _ = try await FileReceiver(destination: folder, limits: limits).standings(of: [offer("b", version)], laterBytes: 0)
        XCTAssertEqual(try folder.names(), [recent.lastPathComponent, other.lastPathComponent].sorted())
    }

    /// 内容已经收完、校验也通过，只是最后一步没做成：留着，下次不用重新传。
    func testVerifiedContentSurvivesAFailureAtTheLastStep() async throws {
        let folder = try makeFolder(), receiver = FileReceiver(destination: folder), content = Data("0123456789".utf8), digest = Data(SHA256.hash(data: content))
        _ = try await receiver.standings(of: [offer("a", version)], laterBytes: 0)
        try await receiver.begin(0, version: version, permissions: 0o644, offset: 0)
        try await receiver.write(content)
        XCTAssertEqual(chmod(folder.path, 0o500), 0)
        addTeardownBlock { chmod(folder.path, 0o700) }
        await assertFileProblem(.noPermission) { _ = try await receiver.finish(sha256: digest) }
        XCTAssertEqual(chmod(folder.path, 0o700), 0)
        await receiver.close()

        let next = FileReceiver(destination: folder), standings = try await next.standings(of: [offer("a", version)], laterBytes: 0)
        XCTAssertEqual(standings, [.have(10)])
        try await next.begin(0, version: version, permissions: 0o644, offset: 10)
        _ = try await next.finish(sha256: digest)
        XCTAssertEqual(try folder.names(), ["a"])
        XCTAssertEqual(getxattr(folder.appendingPathComponent("a").path, "io.peacedesk.partial", nil, 0, 0, 0), -1, "成品上不能留着临时记号")
    }

    func testPartialOfAnotherVersionIsNotContinued() async throws {
        let folder = try makeFolder()
        _ = try await leavePartial(of: "a", in: folder)
        for (size, nanoseconds, have) in [(10, 0, 3), (11, 0, 0), (10, 1, 0)] as [(Int64, Int64, Int64)] {
            let receiver = FileReceiver(destination: folder), version = FileVersion(size: size, seconds: version.seconds, nanoseconds: nanoseconds)
            let standings = try await receiver.standings(of: [offer("a", version)], laterBytes: 0)
            XCTAssertEqual(standings, [.have(have)])
            await receiver.close()
        }
    }

    /// 新的版本比旧的半截短：旧内容必须先清掉。否则多出来的尾巴会留在文件里，而校验值只算收到的部分，发现不了。
    func testShorterVersionLeavesNoOldContentBehind() async throws {
        let folder = try makeFolder(), receiver = FileReceiver(destination: folder), content = Data([9])
        _ = try await leavePartial(of: "a", in: folder)
        _ = try await receiver.standings(of: [offer("a", version)], laterBytes: 0)
        try await receiver.begin(0, version: FileVersion(size: 1, seconds: 1_700_000_000, nanoseconds: 0), permissions: 0o644, offset: 0)
        try await receiver.write(content)
        let (path, _) = try await receiver.finish(sha256: Data(SHA256.hash(data: content)))
        XCTAssertEqual(try Data(contentsOf: URL(filePath: path)), content)
    }

    /// 说好了有多少之后，半截又被截短了。
    func testPartialThatShrankIsThrownAway() async throws {
        let folder = try makeFolder(), partial = try await leavePartial(of: "a", in: folder), receiver = FileReceiver(destination: folder)
        let standings = try await receiver.standings(of: [offer("a", version)], laterBytes: 0)
        XCTAssertEqual(standings, [.have(3)])
        XCTAssertEqual(truncate(partial.path, 1), 0)
        await assertFileProblem(.wrongContent) { try await receiver.begin(0, version: self.version, permissions: 0, offset: 3) }
        XCTAssertEqual(try folder.names(), [])
    }

    /// 同一批里选了两次的，后一个不能去等前一个占着的半截。
    func testSameFileTwiceInOneBatchDoesNotWaitForItself() async throws {
        let folder = try makeFolder(), start = ContinuousClock.now
        _ = try await leavePartial(of: "a", in: folder)
        let standings = try await FileReceiver(destination: folder).standings(of: [offer("a", version), offer("a", version)], laterBytes: 0)
        XCTAssertEqual(standings, [.have(3), .have(0)])
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(5))
    }

    /// 移动硬盘和网络盘存不下那么细的修改时间。接着传时要认得出已经收好的，不然每个都会多出一份「名字 2」。
    func testFilesKeptOnDisksWithCoarseTimesAreStillRecognized() async throws {
        let folder = try makeFolder(), receiver = FileReceiver(destination: folder), version = FileVersion(size: 10, seconds: 1_600_000_001, nanoseconds: 123_456_789)
        _ = try await receiver.openFolder(named: "资料", source: "s")
        let file = try folder.addFile("资料/a", .random(10)), saved = FileStanding.saved(path: file.realPath)
        for (seconds, nanoseconds, standing) in [
            (1_600_000_001, 123_456_789, saved), (1_600_000_001, 123_456_700, saved), (1_600_000_001, 120_000_000, saved), (1_600_000_001, 0, saved), (1_600_000_000, 0, saved),
            // 差得比尾数多，就是另一个版本。
            (1_600_000_001, 123_456_788, .have(0)), (1_600_000_001, 100_000_000, .have(0)), (1_600_000_001, 123_456_790, .have(0)), (1_600_000_000, 123_456_789, .have(0)),
            (1_599_999_999, 0, .have(0)), (1_600_000_002, 0, .have(0)),
        ] {
            file.setModified(timespec(tv_sec: seconds, tv_nsec: nanoseconds))
            let standings = try await receiver.standings(of: [offer("a", version)], laterBytes: 0)
            XCTAssertEqual(standings, [standing], "\(seconds).\(nanoseconds)")
        }
    }

    /// 同一个文件夹另一次传输正在用，取消时要马上放弃等待。
    func testWaitingForABusyFolderStopsWhenCancelled() async throws {
        let folder = try makeFolder(), busy = FileReceiver(destination: folder), waiting = FileReceiver(destination: folder)
        _ = try await busy.openFolder(named: "资料", source: "a")
        let task = Task { try await waiting.openFolder(named: "资料", source: "a") }
        try await Task.sleep(for: .milliseconds(100))
        let start = ContinuousClock.now
        task.cancel()
        _ = await task.result
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(1))
        XCTAssertEqual(try folder.names(), ["资料"], "取消以后不能再新建别的")
        await busy.close()
    }

    /// 等的时候对方可能刚好传完。那个文件夹已经是成品，不能再往里放。
    func testFolderFinishedWhileWaitingIsNotReused() async throws {
        let folder = try makeFolder(), first = FileReceiver(destination: folder), second = FileReceiver(destination: folder)
        _ = try await first.openFolder(named: "资料", source: "a")
        async let waiting = second.openFolder(named: "资料", source: "a")
        try await Task.sleep(for: .milliseconds(100))
        try await first.finishFolder(named: "资料", source: "a")
        let name = try await waiting.name
        XCTAssertEqual(name, "资料 2")
    }

    /// 接着传文件夹时，后面还没问到的可能大多已经有了：这一批放得下，就不能说空间不足。
    func testContinuingAFolderOnlyNeedsSpaceForWhatIsMissing() async throws {
        let folder = try makeFolder(), file = offer("a", version)
        var limits = FileLimits()
        limits.availableSpace = { _, _ in 1 << 30 + 100 }
        for isContinuing in [false, true] {
            let receiver = FileReceiver(destination: folder, limits: limits)
            _ = try await receiver.openFolder(named: "资料", source: "s")
            if isContinuing {
                let standings = try await receiver.standings(of: [file], laterBytes: 1_000)
                XCTAssertEqual(standings, [.have(0)])
            } else {
                await assertFileProblem(.noSpace) { _ = try await receiver.standings(of: [file], laterBytes: 1_000) }
            }
            await receiver.close()
        }
    }

    /// 重连后说的收尾可能对不上：原来那个已经收好并被改名，现在这个同名的是另一次传输的。
    func testFinishingWithAnotherSourceTouchesNothing() async throws {
        let folder = try makeFolder(), receiver = FileReceiver(destination: folder)
        _ = try await receiver.openFolder(named: "资料", source: "a")
        _ = try await receiver.standings(of: [offer("b", version)], laterBytes: 0)
        try await receiver.begin(0, version: version, permissions: 0, offset: 0)
        await receiver.close()
        try await FileReceiver(destination: folder).finishFolder(named: "资料", source: "别的")
        XCTAssertEqual(try folder.appendingPathComponent("资料").names(), [FileName.partial(of: "b")])
        let name = try await FileReceiver(destination: folder).openFolder(named: "资料", source: "a").name
        XCTAssertEqual(name, "资料")
    }

    /// 建好的文件夹用不了时要停下报错，不能接着往下建出几千个空文件夹。
    func testFolderThatCannotBePreparedIsRemovedAndReported() async throws {
        let folder = try makeFolder(), previous = umask(0o777)
        defer { umask(previous) }
        do {
            _ = try await FileReceiver(destination: folder).openFolder(named: "资料", source: "a")
            XCTFail("本应报错")
        } catch let problem as FileProblem { XCTAssertEqual(problem.kind, .noPermission) }
        XCTAssertEqual(try folder.names(), [])
    }

    /// FAT 之类的盘不支持「不覆盖」的改名，用占位代替。
    func testRenameWithoutSystemSupportStillNeverOverwrites() throws {
        let folder = try makeFolder(), opened = try OpenedFile("打开") { open(folder.path, O_RDONLY | O_DIRECTORY) }
        try folder.addFile("新", Data("新".utf8))
        try folder.addFile("已有", Data("旧".utf8))
        XCTAssertEqual(FileReceiver.renameByReserving("新", to: "已有", in: opened), EEXIST)
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("已有"), encoding: .utf8), "旧")
        XCTAssertEqual(FileReceiver.renameByReserving("新", to: "空着的", in: opened), 0)
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("空着的"), encoding: .utf8), "新")
        XCTAssertEqual(FileReceiver.renameByReserving("没有", to: "也空着", in: opened), ENOENT)
        XCTAssertEqual(try folder.names(), ["已有", "空着的"].sorted(), "失败时不能留下占位的空文件")
    }

    func testFreeSpaceComesFromTheRightDisk() throws {
        let free = FileReceiver.availableSpace(in: try makeFolder().path, wanted: 1)
        XCTAssertGreaterThan(free, 0)
        XCTAssertLessThan(free, 1 << 50)
        XCTAssertGreaterThanOrEqual(FileReceiver.availableSpace(in: "/", wanted: .max), FileReceiver.availableSpace(in: "/", wanted: 1) / 2, "不够时再算上系统能腾出来的")
        XCTAssertEqual(FileReceiver.availableSpace(in: "/没有这个地方", wanted: 1), 0)
    }

    // MARK: 进度和限速

    func testSpeedIsTheRecentAverageAndFallsToZeroWhenStuck() throws {
        let reports = FileTestReports(), meter = ProgressMeter { reports.add($0) }, start = ContinuousClock.now
        meter.settle(done: 0, total: 10_000_000, secured: 0)
        meter.begin(0, "a", size: 10_000_000, planned: 10_000_000, offset: 0)
        for step in 1...40 { meter.advance(step <= 10 ? 1_000_000 : 100_000, at: start + .milliseconds(100 * step)) }
        XCTAssertEqual(try XCTUnwrap(reports.all.last).bytesPerSecond, 1_000_000, accuracy: 100_000, "开头那一秒特别快的不能算进来")
        meter.refresh(at: start + .seconds(7))
        XCTAssertEqual(reports.all.last?.bytesPerSecond, 0)
    }

    /// 网络一阵快一阵慢，剩余时间照着倒数，不能跟着跳，更不能往回走。刚开始和快传完的几秒不说。
    func testTimeLeftCountsDownSteadily() throws {
        let reports = FileTestReports(), meter = ProgressMeter { reports.add($0) }, start = ContinuousClock.now
        meter.settle(done: 0, total: 100_000_000, secured: 0)
        meter.begin(0, "a", size: 100_000_000, planned: 100_000_000, offset: 0)
        // 平均每秒 1 MB，每 0.7 秒换一次快慢。
        var shown: [Double?] = []
        for step in 1...1_000 {
            meter.advance(step / 7 % 2 == 0 ? 160_000 : 40_000, at: start + .milliseconds(100 * step))
            if step % 10 == 0 { shown.append(reports.all.last?.secondsLeft) }
        }
        XCTAssertEqual(shown.prefix(4).compactMap { $0 }, [], "头几秒说不准")
        let told = shown.dropFirst(5).prefix { $0 != nil }.compactMap { $0 }
        XCTAssertGreaterThan(told.count, 85)
        for (before, after) in zip(told, told.dropFirst()) { XCTAssertTrue((0.4...1.6).contains(before - after), "\(before) → \(after)") }
        for (second, left) in told.enumerated() { XCTAssertEqual(left, Double(94 - second), accuracy: 12) }
        XCTAssertEqual(shown.suffix(3).compactMap { $0 }, [], "马上就完了，不用再说")
    }

    /// 速度变了很多就要重新说，不能照着原来的数下去。
    func testTimeLeftFollowsARealChangeAndDisappearsWhenStuck() throws {
        let reports = FileTestReports(), meter = ProgressMeter { reports.add($0) }, start = ContinuousClock.now
        meter.settle(done: 0, total: 1_000_000_000, secured: 0)
        meter.begin(0, "a", size: 1_000_000_000, planned: 1_000_000_000, offset: 0)
        for step in 1...300 { meter.advance(step <= 150 ? 1_000_000 : 100_000, at: start + .milliseconds(100 * step)) }
        let last = try XCTUnwrap(reports.all.last), truth = Double(last.totalBytes - last.completedBytes) / 1_000_000
        XCTAssertEqual(try XCTUnwrap(last.secondsLeft), truth, accuracy: truth * 0.25)
        meter.refresh(at: start + .seconds(33))
        XCTAssertNil(reports.all.last?.secondsLeft, "一点都不动的时候，说还剩多久是骗人")
        // 断线重连以后重新算。
        meter.reconnecting()
        for step in 1...20 { meter.advance(1_000_000, at: start + .seconds(60) + .milliseconds(100 * step)) }
        XCTAssertNil(reports.all.last?.secondsLeft)
    }

    /// 正在传的和定时刷新的会同时报。先后颠倒的话，进度会往回跳，最后一条还可能停在 99%。
    func testReportsArriveInOrder() {
        let reports = FileTestReports(), start = ContinuousClock.now, step = Atomic(0)
        let meter = ProgressMeter {
            // 有快有慢，后来的才有机会抢先。
            if $0.completedBytes.isMultiple(of: 2) { usleep(10) }
            reports.add($0)
        }
        meter.begin(0, "a", size: 2_000, planned: 2_000, offset: 0)
        DispatchQueue.concurrentPerform(iterations: 2_000) { _ in meter.advance(1, at: start + .milliseconds(100 * step.add(1, ordering: .relaxed).newValue)) }
        let bytes = reports.all.map(\.completedBytes)
        XCTAssertGreaterThan(bytes.count, 500)
        XCTAssertEqual(bytes, bytes.sorted())
    }

    /// 对方可以随便报大小，加起来超出范围时不能崩溃。
    func testAbsurdSizesDoNotOverflow() throws {
        let reports = FileTestReports(), meter = ProgressMeter { reports.add($0) }, largest = Int64(1) << 50
        for index in 0..<20_000 { meter.begin(index, "", size: largest, planned: 0, offset: largest) }
        meter.settle(done: .max, total: .max, secured: .max)
        meter.begin(0, "", size: largest, planned: 0, offset: largest)
        meter.reconnecting()
        XCTAssertEqual(reports.all.last?.completedBytes, .max)
        XCTAssertEqual(reports.all.last?.totalBytes, .max)
        var plan = TransferPlan()
        let huge = SurveyedItem(path: [], version: FileVersion(size: largest, seconds: 0, nanoseconds: 0))
        for index in 0..<20_000 { plan.add("\(index)", at: "/\(index)", [huge]) }
        XCTAssertEqual(plan.totalBytes, .max)
        XCTAssertGreaterThan(plan.bytes(after: 0..<64, in: 0), 0)
    }

    func testThrottleSharesOneLimitBetweenTransfers() async throws {
        let throttle = TransferThrottle(bytesPerSecond: 4 << 20), start = ContinuousClock.now
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<4 { group.addTask { for _ in 0..<8 { try await throttle.take(64 << 10) } } }
            try await group.waitForAll()
        }
        // 一共 2 MB，开头可以先走 0.4 MB
        XCTAssertGreaterThan(ContinuousClock.now - start, .milliseconds(300))
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(2))
    }

    /// 看画面时每秒都在微调限速。每改一次就多放一段的话，合起来就超了。
    func testChangingTheLimitOftenLetsNothingExtraThrough() async throws {
        let throttle = TransferThrottle(bytesPerSecond: 1_000_000), start = ContinuousClock.now
        var bytes = 0
        while ContinuousClock.now - start < .milliseconds(500) {
            throttle.bytesPerSecond = 1_000_000 + bytes % 7
            try await throttle.take(20_000)
            bytes += 20_000
        }
        XCTAssertLessThan(bytes, 700_000)
    }

    /// 人点了「优先传文件」：这一批马上放开，别的几批照旧，也不占它们的额度。
    func testPrioritizedBatchRunsFreeWhileOthersKeepTheLimit() async throws {
        let shared = TransferThrottle(bytesPerSecond: 16 << 10), first = TransferThrottle(sharing: shared), second = TransferThrottle(sharing: shared)
        try await second.take(64 << 10)
        XCTAssertEqual(shared.takeUsed(), 64 << 10)
        // 正在等额度的也要马上放行，按原来的要再等 4 秒。
        let start = ContinuousClock.now, waiting = Task { for _ in 0..<100 { try await first.take(64 << 10) } }
        try await Task.sleep(for: .milliseconds(50))
        first.release()
        try await waiting.value
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(2))
        XCTAssertNil(first.bytesPerSecond)
        XCTAssertEqual(second.bytesPerSecond, 16 << 10)
        XCTAssertEqual(shared.takeUsed(), 0)
    }

    func testThrottleNeverStopsCompletely() async throws {
        for rate in [0, -5, .min, 1] {
            let throttle = TransferThrottle(bytesPerSecond: rate)
            XCTAssertEqual(throttle.bytesPerSecond, 16_384)
            XCTAssertEqual(throttle.pieceSize, 4_096)
        }
        XCTAssertEqual(TransferThrottle(bytesPerSecond: .max).pieceSize, 65_536)
        XCTAssertEqual(TransferThrottle().pieceSize, 65_536)
    }

    /// 从很快降到很慢，不能因为之前欠下的额度停住好几秒。
    func testSlowingDownDoesNotStall() async throws {
        let throttle = TransferThrottle(bytesPerSecond: 1 << 20)
        // 取完时大约欠着 64 KB，按新的速度要还 4 秒。
        for _ in 0..<3 { try await throttle.take(64 << 10) }
        throttle.bytesPerSecond = 16 << 10
        let start = ContinuousClock.now
        try await throttle.take(4_096)
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(1))
    }
}

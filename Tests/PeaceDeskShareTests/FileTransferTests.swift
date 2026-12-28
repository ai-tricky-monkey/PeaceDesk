import Network
import Synchronization
import XCTest
@testable import PeaceDeskLink
import PeaceDeskListener
@testable import PeaceDeskShare

/// 全部只走 127.0.0.1，文件都在临时目录里。
final class FileTransferTests: XCTestCase {
    // MARK: 内容和属性

    func testFilesArriveIntactInBothDirections() async throws {
        let host = try await startFileHost(), client = host.client()
        let sizes = [0, 1, 65_535, 65_536, 3 << 20 + 7]
        let sent = try sizes.map { try host.mine.addFile("文件 \($0).bin", .random($0)) }
        let modified = timespec(tv_sec: 1_600_000_000, tv_nsec: 123_456_789)
        for file in sent { file.setModified(modified) }
        // 可执行、setuid、别人可写
        XCTAssertEqual(chmod(sent[1].path, 0o4777), 0)

        let reports = FileTestReports(), result = try await client.send(sent) { reports.add($0) }
        XCTAssertEqual(result.skipped, [])
        XCTAssertEqual(result.fileCount, sizes.count)
        XCTAssertEqual(result.byteCount, Int64(sizes.reduce(0, +)))
        XCTAssertEqual(result.saved, sent.map { host.drop.realPath + "/" + $0.lastPathComponent })
        let last = try XCTUnwrap(reports.all.last)
        XCTAssertEqual(last.completedBytes, last.totalBytes)
        XCTAssertEqual(last.totalBytes, result.byteCount)
        XCTAssertEqual(reports.all.map(\.completedBytes), reports.all.map(\.completedBytes).sorted(), "进度只能往前走")

        let back = host.mine.appendingPathComponent("取回")
        let fetched = try await client.fetch(result.saved, into: back)
        XCTAssertEqual(fetched.skipped, [])
        XCTAssertEqual(fetched.saved, sent.map { back.realPath + "/" + $0.lastPathComponent })

        for folder in [host.drop, back] {
            XCTAssertEqual(try folder.names(), sent.map(\.lastPathComponent).sorted(), "不能留下临时文件")
            for original in sent {
                let copy = folder.appendingPathComponent(original.lastPathComponent)
                XCTAssertEqual(try Data(contentsOf: copy), try Data(contentsOf: original))
                XCTAssertEqual(copy.status.st_mtimespec.tv_sec, modified.tv_sec)
                XCTAssertEqual(copy.status.st_mtimespec.tv_nsec, modified.tv_nsec)
                XCTAssertEqual(copy.status.st_mode & 0o7777, original == sent[1] ? 0o755 : 0o644)
                XCTAssertEqual(copy.quarantineAgent, "PeaceDesk", copy.path)
            }
        }
    }

    // MARK: 断线续传

    func testTransfersContinueWhereTheConnectionBroke() async throws {
        let host = try await startFileHost(), local = try host.mine.addFile("发.bin", .random(6 << 20)), remote = try host.home.addFile("取.bin", .random(6 << 20))
        for direction in ["发送", "取回"] {
            let isSending = direction == "发送", relay = try await startFileRelay(to: host, faults: [isSending ? .init(.cut, toHost: 2 << 20) : .init(.cut, toClient: 2 << 20)])
            // 断开之前慢一点，否则可能全都还在路上，对方一点都没来得及存下。
            let client = host.client(throttle: TransferThrottle(bytesPerSecond: 8 << 20), through: relay), reports = FileTestReports()
            @Sendable func watch(_ progress: TransferProgress) {
                reports.add(progress)
                if progress.isReconnecting { client.throttle.bytesPerSecond = nil }
            }
            let result = isSending ? try await client.send([local], progress: watch) : try await client.fetch([remote.path], into: host.mine, progress: watch)
            XCTAssertEqual(result.skipped, [], direction)
            XCTAssertEqual(try Data(contentsOf: URL(filePath: XCTUnwrap(result.saved.first))), try Data(contentsOf: isSending ? local : remote), direction)
            XCTAssertEqual(relay.flows.count, 2, direction)
            try relay.assertSentOnlyTheRest(of: 6 << 20, on: 1, toHost: isSending)
            XCTAssertTrue(reports.all.contains(where: \.isReconnecting), direction)
            XCTAssertEqual(reports.all.last?.isReconnecting, false, direction)
        }
        XCTAssertEqual(try host.drop.names(), ["发.bin"])
        XCTAssertEqual(try host.mine.names(), ["发.bin", "取.bin"])
    }

    /// 网络悄悄断了，两边都没收到通知。被控端还以为旧连接活着、占着写了一半的文件，新连接必须能接手。
    func testFrozenConnectionIsReplacedWithoutLosingProgress() async throws {
        let host = try await startFileHost(), file = try host.mine.addFile("大文件.bin", .random(6 << 20))
        let relay = try await startFileRelay(to: host, faults: [.init(.freeze, toHost: 3 << 20)])
        var limits = FileLimits()
        limits.heartbeat = .milliseconds(50)
        limits.silence = .milliseconds(300)
        let start = ContinuousClock.now, result = try await host.client(limits: limits, through: relay).send([file])
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(10), "不能等被控端自己发现旧连接断了，那要 15 秒")
        XCTAssertEqual(result.saved, [host.drop.realPath + "/大文件.bin"])
        XCTAssertEqual(try Data(contentsOf: host.drop.appendingPathComponent("大文件.bin")), try Data(contentsOf: file))
        XCTAssertEqual(try host.drop.names(), ["大文件.bin"])
        try relay.assertSentOnlyTheRest(of: 6 << 20, on: 1, toHost: true)
    }

    /// 看着卡住了，用户取消再重发。这时被控端还没发现旧连接断了，仍占着写了一半的文件。
    func testSendingAgainAfterCancellingAFrozenTransferStillContinues() async throws {
        var limits = FileLimits()
        limits.heartbeat = .milliseconds(50)
        limits.silence = .milliseconds(600)
        let host = try await startFileHost(limits: limits), file = try host.mine.addFile("大文件.bin", .random(6 << 20))
        let relay = try await startFileRelay(to: host, faults: [.init(.freeze, toHost: 3 << 20)]), client = host.client(through: relay)
        let task = Task { try await client.send([file]) }
        try await eventually { host.drop.partialBytes > 2 << 20 }
        task.cancel()
        _ = await task.result
        let result = try await client.send([file])
        XCTAssertEqual(result.saved, [host.drop.realPath + "/大文件.bin"])
        try relay.assertSentOnlyTheRest(of: 6 << 20, on: 1, toHost: true)
        XCTAssertEqual(try host.drop.names(), ["大文件.bin"])
    }

    /// 卡住时也要接着报，界面才看得出速度掉下来了；结束以后一次都不能再报，否则界面上会多出一条消不掉的。
    func testProgressKeepsComingWhileStuckAndStopsAtTheEnd() async throws {
        let host = try await startFileHost(), file = try host.mine.addFile("大文件.bin", .random(20 << 20)), reports = FileTestReports()
        let relay = try await startFileRelay(to: host, faults: [.init(.freeze, toHost: 1 << 20)])
        var limits = FileLimits()
        limits.progressRefresh = .milliseconds(100)
        let client = host.client(limits: limits, through: relay), task = Task { try await client.send([file]) { reports.add($0) } }
        try await eventually { relay.flows.first?.toHost ?? 0 >= 1 << 20 }
        try await Task.sleep(for: .milliseconds(50))
        let stuck = reports.all.count
        try await eventually { reports.all.count > stuck }
        task.cancel()
        _ = await task.result
        let count = reports.all.count
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(reports.all.count, count)
    }

    func testCancelStopsAtOnceAndTheNextAttemptContinues() async throws {
        let host = try await startFileHost(), relay = try await startFileRelay(to: host)
        let file = try host.mine.addFile("大文件.bin", .random(6 << 20)), remote = try host.home.addFile("远端.bin", .random(6 << 20))
        let client = host.client(throttle: TransferThrottle(bytesPerSecond: 10 << 20), through: relay)
        for direction in ["发送", "取回"] {
            let task = Task { if direction == "发送" { try await client.send([file]) } else { try await client.fetch([remote.path], into: host.mine) } }
            try await eventually { (direction == "发送" ? host.drop : host.mine).partialBytes > 2 << 20 }
            let start = ContinuousClock.now
            task.cancel()
            let outcome = await task.result
            XCTAssertLessThan(ContinuousClock.now - start, .seconds(1), direction)
            XCTAssertThrowsError(try outcome.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
        }
        XCTAssertEqual(relay.flows.count, 2, "取消以后不能再重连")
        try await eventually { try host.drop.names().allSatisfy(FileName.isPartial) && host.drop.names().count == 1 }

        client.throttle.bytesPerSecond = nil
        _ = try await client.send([file])
        _ = try await client.fetch([remote.path], into: host.mine)
        XCTAssertEqual(try Data(contentsOf: host.drop.appendingPathComponent("大文件.bin")), try Data(contentsOf: file))
        XCTAssertEqual(try Data(contentsOf: host.mine.appendingPathComponent("远端.bin")), try Data(contentsOf: remote))
        XCTAssertEqual(try host.drop.names(), ["大文件.bin"])
        XCTAssertEqual(try host.mine.names(), ["大文件.bin", "远端.bin"].sorted())
        try relay.assertSentOnlyTheRest(of: 6 << 20, on: 2, toHost: true)
        try relay.assertSentOnlyTheRest(of: 6 << 20, on: 3, toHost: false)
    }

    /// 该用的临时文件名被占着时会换成随机的，下次找不到。取消时要删掉，不能留下看不见的垃圾。
    func testCancellingAFetchRemovesWhatCannotBeContinued() async throws {
        let host = try await startFileHost(), remote = try host.home.addFile("a.bin", .random(4 << 20))
        let planted = host.mine.appendingPathComponent(FileName.partial(of: FileName.digest(remote.path)))
        try FileManager.default.createSymbolicLink(at: planted, withDestinationURL: host.outside)
        let task = Task { try await host.client(throttle: TransferThrottle(bytesPerSecond: 4 << 20)).fetch([remote.path], into: host.mine) }
        try await eventually { try host.mine.names().count == 2 }
        task.cancel()
        _ = await task.result
        XCTAssertEqual(try host.mine.names(), [planted.lastPathComponent])
    }

    /// 文件已经收好，只是回执丢在路上：重连后不能再收一份。
    func testLostReceiptDoesNotDuplicateTheFile() async throws {
        var limits = FileLimits()
        (limits.heartbeat, limits.silence) = (.milliseconds(50), .milliseconds(300))
        let host = try await startFileHost(limits: limits), file = try host.mine.addFile("a.bin", .random(300_000))
        let relay = try await startFileRelay(to: host, faults: [.init(.loseAnswers, toHost: 200_000)])
        let result = try await host.client(limits: limits, through: relay).send([file])
        XCTAssertEqual(relay.flows.count, 2)
        XCTAssertLessThan(try relay.flow(1).toHost, 100_000)
        XCTAssertEqual(result.saved, [host.drop.realPath + "/a.bin"])
        XCTAssertEqual(try host.drop.names(), ["a.bin"])
    }

    /// 对方每次都在同一个地方断开，例如它的程序一碰到这个文件就崩溃。必须会停，不能没完没了地重连。
    func testGivesUpWhenReconnectingNeverGetsAnyFurther() async throws {
        let host = try await startFileHost(), file = try host.mine.addFile("a.bin", .random(1 << 20))
        let relay = try await startFileRelay(to: host, faults: Array(repeating: .init(.cut, toHost: 20_000), count: 50))
        var limits = FileLimits()
        limits.retries = 2
        do {
            _ = try await host.client(limits: limits, through: relay).send([file])
            XCTFail("本应放弃")
        } catch LinkError.closed {}
        XCTAssertEqual(relay.flows.count, 3)
    }

    /// 只有断线才值得重连。第一次就连不上、对方不认了、不是网络的错，都要马上告诉用户。
    func testOnlyLostConnectionsAreRetried() async throws {
        struct Unexpected: Error {}
        let host = try await startFileHost(), file = try host.mine.addFile("a.bin", .random(1 << 20))
        for (connectsFirst, problem, expected) in [(false, LinkError.closed as Error, 1), (true, LinkError.refused("已撤销"), 2), (true, Unexpected(), 2)] {
            let relay = try await startFileRelay(to: host, faults: [.init(.cut, toHost: 200_000)]), attempts = Atomic(0)
            let client = FileClient(connect: {
                if attempts.add(1, ordering: .relaxed).oldValue == 0, connectsFirst { return try await host.connect(through: relay) }
                throw problem
            })
            do {
                _ = try await client.send([file])
                XCTFail("本应放弃")
            } catch { XCTAssertEqual("\(error)", "\(problem)") }
            XCTAssertEqual(attempts.load(ordering: .relaxed), expected, "\(problem)")
        }
    }

    /// 断线前拿到的回执算数，重连后只问剩下的。收到「没收成」就不再发这个文件。
    func testReceiptsReceivedBeforeTheBreakStillCount() async throws {
        let asked = Mutex<[[String]]>([])
        let host = try await startFileHost(answer: { channel in
            let link = FileLink(channel, limits: FileLimits())
            while case .message(let data)? = try? await link.receive() {
                guard case .store(let files, _)? = try? FileLink.decode(FileRequest.self, from: data) else { continue }
                asked.withLock { $0.append(files.map { $0.path[0] }) }
                guard asked.withLock({ $0.count }) == 1 else {
                    try? await link.send(FileReply.standings(files.map { .saved(path: "/" + $0.path[0]) }))
                    continue
                }
                try? await link.send(FileReply.standings(files.map { _ in .have(0) }))
                try? await link.send(FileReceiverMessage.receipt(index: 0, .failed(FileProblem(.disk))))
                // 主控端说不发了，就是已经看到了回执。
                while let frame = try? await link.receive() {
                    if case .message(let data) = frame, case .abandon? = try? FileLink.decode(FileSenderMessage.self, from: data) { break }
                }
                link.close()
            }
        })
        let files = try [("a", 4 << 20), ("b", 1), ("c", 1)].map { try host.mine.addFile($0, .random($1)) }
        let result = try await host.client(throttle: TransferThrottle(bytesPerSecond: 4 << 20)).send(files)
        XCTAssertEqual(asked.withLock { $0 }, [["a", "b", "c"], ["b", "c"]])
        XCTAssertEqual(result.skipped, [SkippedItem(path: files[0].path, reason: FileProblem(.disk))])
        XCTAssertEqual(result.saved, ["/b", "/c"])
    }

    /// 对方忙着算校验值、等磁盘，很久没有内容可发。只要还在报平安，就不能当作断线。
    func testBusyHostIsNotMistakenForALostConnection() async throws {
        var limits = FileLimits()
        limits.heartbeat = .milliseconds(20)
        let hasWaited = Atomic(false)
        limits.availableSpace = { _, _ in
            if !hasWaited.exchange(true, ordering: .relaxed) { usleep(600_000) }
            return .max
        }
        let host = try await startFileHost(limits: limits), relay = try await startFileRelay(to: host), file = try host.mine.addFile("a.txt", Data("a".utf8))
        limits.silence = .milliseconds(300)
        let result = try await host.client(limits: limits, through: relay).send([file])
        XCTAssertEqual(result.saved, [host.drop.realPath + "/a.txt"])
        XCTAssertEqual(relay.flows.count, 1)
    }

    /// 对方一直不收时，系统的发送会挂着不返回。取消要能让它马上停下。
    func testCancellingASendThatIsStuckReturnsAtOnce() async throws {
        let host = try await startFileHost(answer: { channel in while !channel.isClosed { try? await Task.sleep(for: .milliseconds(20)) } })
        let link = FileLink(try await host.connect(), limits: FileLimits()), sent = Atomic(0)
        let task = Task { while true { try await link.send(.bytes(Data(count: 1 << 20))); sent.add(1, ordering: .relaxed) } }
        var before = -1
        while before != sent.load(ordering: .relaxed) {
            before = sent.load(ordering: .relaxed)
            try await Task.sleep(for: .milliseconds(100))
        }
        let start = ContinuousClock.now
        task.cancel()
        _ = await task.result
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(1))
    }

    /// 外壳取消应答，例如刚撤销了配对：通道要马上断开。
    func testCancellingTheHostClosesTheChannel() async throws {
        let server = FileServer(roots: [], dropFolder: URL(filePath: "/没有")), serving = Mutex<Task<Void, Never>?>(nil)
        let host = try await startFileHost(answer: { channel in
            let task = Task { await server.serve(channel) }
            serving.withLock { $0 = task }
            await task.value
        })
        let channel = try await host.connect()
        try await eventually { serving.withLock { $0 } != nil }
        let start = ContinuousClock.now
        serving.withLock { $0 }?.cancel()
        while (try? await channel.receive()) != nil {}
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(5))
    }

    // MARK: 源文件变化

    func testFileChangedBeforeReconnectingStartsOver() async throws {
        let host = try await startFileHost(), file = try host.mine.addFile("a.bin", .random(4 << 20)), remote = try host.home.addFile("b.bin", .random(4 << 20))
        let newer = Data.random(4 << 20)
        for direction in ["发送", "取回"] {
            let source = direction == "发送" ? file : remote
            let relay = try await startFileRelay(to: host, faults: [direction == "发送" ? .init(.cut, toHost: 2 << 20) : .init(.cut, toClient: 2 << 20)])
            let attempts = Atomic(0)
            let client = FileClient(connect: {
                // 大小不变，只有内容和修改时间变了
                if attempts.add(1, ordering: .relaxed).oldValue == 1 { try newer.write(to: source) }
                return try await host.connect(through: relay)
            })
            let result = direction == "发送" ? try await client.send([file]) : try await client.fetch([remote.path], into: host.mine)
            XCTAssertEqual(result.skipped, [], direction)
            XCTAssertEqual(relay.flows.count, 2, direction)
            XCTAssertEqual(try Data(contentsOf: URL(filePath: XCTUnwrap(result.saved.first))), newer, direction)
        }
    }

    func testFileChangedWhileSendingIsSentAgain() async throws {
        let host = try await startFileHost(), file = try host.mine.addFile("a.bin", .random(1 << 20)), newer = Data.random(1_500_000)
        let client = host.client(throttle: TransferThrottle(bytesPerSecond: 1 << 20)), hasChanged = Atomic(false)
        let result = try await client.send([file]) {
            guard $0.completedBytes > 200_000, !hasChanged.exchange(true, ordering: .relaxed) else { return }
            try? newer.write(to: file)
            client.throttle.bytesPerSecond = nil
        }
        XCTAssertTrue(hasChanged.load(ordering: .relaxed))
        XCTAssertEqual(result.skipped, [])
        XCTAssertEqual(result.byteCount, Int64(newer.count))
        XCTAssertEqual(try Data(contentsOf: host.drop.appendingPathComponent("a.bin")), newer)
        XCTAssertEqual(try host.drop.names(), ["a.bin"])
    }

    func testFileThatNeverSettlesIsReportedAndTheRestStillGoThrough() async throws {
        let host = try await startFileHost(), log = try host.home.addFile("日志.txt", .random(300_000)), other = try host.home.addFile("其他.txt", Data("ok".utf8))
        let writing = Task {
            while !Task.isCancelled {
                let handle = try FileHandle(forWritingTo: log)
                try handle.seekToEnd()
                try handle.write(contentsOf: Data("又一行\n".utf8))
                try handle.close()
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        defer { writing.cancel() }
        let result = try await host.client(throttle: TransferThrottle(bytesPerSecond: 1 << 20)).fetch([log.path, other.path], into: host.mine)
        XCTAssertEqual(result.skipped.map(\.path), [log.path])
        XCTAssertEqual(result.skipped.map(\.reason.kind), [.keepsChanging])
        XCTAssertEqual(try host.mine.names(), ["其他.txt"], "没传成的不能留下半截")
    }

    // MARK: 存进选定的文件夹

    /// 断线重连以后还是存进原来选的那个，不会有一半跑到接收文件夹去。
    func testFilesGoIntoTheChosenFolderEvenAfterReconnecting() async throws {
        let host = try await startFileHost(), folder = host.home.appendingPathComponent("文稿/合同")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = try host.mine.addFile("大.bin", .random(6 << 20)), inner = try host.mine.addFile("资料/里/a.txt", Data("a".utf8)), top = host.mine.appendingPathComponent("资料")
        let relay = try await startFileRelay(to: host, faults: [.init(.cut, toHost: 2 << 20)])
        let client = host.client(throttle: TransferThrottle(bytesPerSecond: 8 << 20), through: relay)
        let result = try await client.send([file, top], into: folder.path) { if $0.isReconnecting { client.throttle.bytesPerSecond = nil } }
        XCTAssertEqual(result.skipped, [])
        XCTAssertEqual(result.saved, [folder.realPath + "/大.bin", folder.realPath + "/资料"])
        XCTAssertEqual(relay.flows.count, 2)
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("大.bin")), try Data(contentsOf: file))
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("资料/里/a.txt")), try Data(contentsOf: inner))
        XCTAssertEqual(try folder.names(), ["大.bin", "资料"].sorted(), "不能留下临时文件")
        XCTAssertEqual(try host.drop.names(), [])
        XCTAssertEqual(folder.appendingPathComponent("大.bin").quarantineAgent, "PeaceDesk")

        // 传到一半那个文件夹被删了：说清楚，不改存到别处。
        try FileManager.default.removeItem(at: folder)
        await assertFileProblem(.notFound) { _ = try await host.client().send([file], into: folder.path) }
        let missing = try await host.client().send([top], into: folder.path)
        XCTAssertEqual(missing.skipped, [SkippedItem(path: top.path, reason: FileProblem(.notFound))])
        XCTAssertEqual(try host.drop.names(), [])
    }

    /// 存进选定的文件夹、传到一半不要了，以后也不再往那里传：留满期限以后，下次往哪里传都会顺手清掉它。
    func testWhatWasLeftInAChosenFolderIsRemovedWhereverTheNextFilesGo() async throws {
        var limits = FileLimits()
        limits.partialLifetime = 0.3
        let host = try await startFileHost(limits: limits), movies = host.home.appendingPathComponent("影片")
        try movies.addFile("人自己的.mov", .random(10))
        let large = try host.mine.addFile("大.bin", .random(6 << 20)), small = try host.mine.addFile("小.txt", .random(10))
        let task = Task { try await host.client(throttle: TransferThrottle(bytesPerSecond: 8 << 20)).send([large], into: movies.path) }
        try await eventually { movies.partialBytes > 1 << 20 }
        task.cancel()
        _ = await task.result
        try await Task.sleep(for: .seconds(1))
        _ = try await host.client().send([small])
        try await eventually { try movies.names() == ["人自己的.mov"] }
    }

    /// 应用重新打开以后，还认得在哪里留下过半截。没到期限的留着，好接着传；收好了的不动。
    func testLeftoversAreRemovedAfterTheAppIsReopened() async throws {
        let server = Mutex<FileServer?>(nil), host = try await startFileHost { await server.withLock { $0 }?.serve($0) }
        let makeServer = { (lifetime: TimeInterval) -> FileServer in
            var limits = FileLimits()
            limits.partialLifetime = lifetime
            return FileServer(roots: [host.home], dropFolder: host.drop, partialsRecord: host.outside.appendingPathComponent("record.json"), limits: limits)
        }
        let movies = host.home.appendingPathComponent("影片"), folder = host.mine.appendingPathComponent("旅行"), week: TimeInterval = 7 * 86_400
        try FileManager.default.createDirectory(at: movies, withIntermediateDirectories: true)
        try folder.addFile("1.txt", .random(10))
        let large = try folder.addFile("2.bin", .random(6 << 20))
        server.withLock { $0 = makeServer(week) }
        // 一次停在选定的文件夹里，一次停在里面的「旅行」里。
        for (item, stopped) in [(large, movies), (folder, movies.appendingPathComponent("旅行"))] {
            let task = Task { try await host.client(throttle: TransferThrottle(bytesPerSecond: 8 << 20)).send([item], into: movies.path) }
            try await eventually { stopped.partialBytes > 1 << 20 }
            task.cancel()
            _ = await task.result
        }
        // 那边要过一会儿才知道人不传了。
        try await eventually { (try? String(contentsOf: host.outside.appendingPathComponent("record.json"), encoding: .utf8).contains("旅行")) ?? false }
        await makeServer(week).removeAbandonedPartials()
        XCTAssertEqual(try movies.names().count, 2)
        XCTAssertEqual(try movies.appendingPathComponent("旅行").names().count, 2)
        await makeServer(0).removeAbandonedPartials()
        XCTAssertEqual(try movies.names(), ["旅行"])
        XCTAssertEqual(try movies.appendingPathComponent("旅行").names(), ["1.txt"])
    }

    // MARK: 取到给定的位置

    /// 拖到访达里的每一项放在哪、叫什么由系统定，而且每一项都在等自己的结果，一项都不能漏。
    func testFetchPutsEachItemExactlyWhereAsked() async throws {
        let host = try await startFileHost(), file = try host.home.addFile("a.txt", Data("a".utf8)), folder = host.home.appendingPathComponent("夹"), desktop = host.mine.appendingPathComponent("桌面")
        try host.home.addFile("夹/里.txt", Data("里".utf8))
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("空的"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("链接"), withDestinationURL: file)
        let taken = try desktop.addFile("占着.txt", Data("原来的".utf8)), told = FileTestOutcomes()
        // 同一个文件拖了两次，两次都要有交代。
        let wanted = [(folder.path, "夹 3"), (host.home.path + "/没有", "没有"), (file.path, "改了名.txt"), (host.outside.path, "外面"), (file.path, "占着.txt")]
        let result = try await host.client().fetch(wanted.map { ($0.0, desktop.appendingPathComponent($0.1)) }, settled: told.add)

        XCTAssertEqual(told.all, [0: "放好了", 1: "notFound", 2: "放好了", 3: "outsideRoots", 4: "illegalName"])
        XCTAssertEqual(try desktop.names(), ["占着.txt", "夹 3", "改了名.txt"].sorted(), "不能留下别的，也不能自己换名字")
        XCTAssertEqual(try Data(contentsOf: taken), Data("原来的".utf8), "绝不能覆盖")
        XCTAssertEqual(try Data(contentsOf: desktop.appendingPathComponent("改了名.txt")), Data("a".utf8))
        XCTAssertEqual(try desktop.appendingPathComponent("夹 3").names(), ["空的", "里.txt"].sorted())
        XCTAssertEqual(desktop.appendingPathComponent("改了名.txt").quarantineAgent, "PeaceDesk")
        XCTAssertEqual(Set(result.saved), [desktop.path + "/夹 3", desktop.path + "/改了名.txt"])
        XCTAssertEqual(Set(result.skipped.map(\.path)), [wanted[1].0, host.outside.path, folder.path + "/链接", file.path], "没放成的都要说")
    }

    /// 一起拖了几个，每个都很大：先收好的马上就在那里了，不等后面的。中间断一次线，说过的也不能再说一遍。
    func testEachFileIsPutInPlaceAsSoonAsItArrives() async throws {
        let host = try await startFileHost(), desktop = host.mine.appendingPathComponent("桌面"), told = FileTestOutcomes()
        try FileManager.default.createDirectory(at: desktop, withIntermediateDirectories: true)
        let files = try [("小.txt", 10), ("大.bin", 6 << 20), ("最后.txt", 10)].map { try host.home.addFile($0, .random($1)) }
        let relay = try await startFileRelay(to: host, faults: [.init(.cut, toClient: 3 << 20)]), client = host.client(throttle: TransferThrottle(bytesPerSecond: 4 << 20), through: relay)
        let task = Task { try await client.fetch(files.map { ($0.path, desktop.appendingPathComponent($0.lastPathComponent)) }, settled: told.add) }
        try await eventually { !told.all.isEmpty }
        XCTAssertEqual(told.all, [0: "放好了"])
        XCTAssertEqual(try desktop.names(), ["小.txt"], "后面的还要传一秒多")
        try await eventually { relay.flows.count == 2 }
        client.throttle.bytesPerSecond = nil
        let result = try await task.value
        XCTAssertEqual(told.all, [0: "放好了", 1: "放好了", 2: "放好了"])
        XCTAssertEqual(result.saved, files.map { desktop.path + "/" + $0.lastPathComponent })
        XCTAssertEqual(result.skipped, [])
        for file in files { XCTAssertEqual(try Data(contentsOf: desktop.appendingPathComponent(file.lastPathComponent)), try Data(contentsOf: file), file.lastPathComponent) }
    }

    func testFetchToAPlaceContinuesAfterTheConnectionBreaks() async throws {
        let host = try await startFileHost(), file = try host.home.addFile("大.bin", .random(6 << 20)), target = host.mine.appendingPathComponent("大.bin"), told = FileTestOutcomes()
        let relay = try await startFileRelay(to: host, faults: [.init(.cut, toClient: 2 << 20)]), client = host.client(throttle: TransferThrottle(bytesPerSecond: 8 << 20), through: relay)
        _ = try await client.fetch([(file.path, target)], progress: { if $0.isReconnecting { client.throttle.bytesPerSecond = nil } }, settled: told.add)
        XCTAssertEqual(told.all, [0: "放好了"])
        XCTAssertEqual(try Data(contentsOf: target), try Data(contentsOf: file))
        XCTAssertEqual(relay.flows.count, 2)
        XCTAssertLessThan(try relay.flow(1).toClient, 5 << 20, "没有接着传")
    }

    /// 取消，或者线断了再也连不上：每一项都有交代，桌面上一点都不留。
    func testFetchToAPlaceLeavesNothingBehindWhenItFails() async throws {
        let host = try await startFileHost(), small = try host.home.addFile("小.txt", Data("小".utf8)), large = try host.home.addFile("夹/大.bin", .random(6 << 20)), folder = large.deletingLastPathComponent()
        var limits = FileLimits()
        limits.retries = 1
        for isCancelled in [true, false] {
            let desktop = host.mine.appendingPathComponent("桌面 \(isCancelled)"), told = FileTestOutcomes(), reports = FileTestReports()
            try FileManager.default.createDirectory(at: desktop, withIntermediateDirectories: true)
            // 传了一些以后断开，重连上也总是马上又断。
            let relay = try await startFileRelay(to: host, faults: isCancelled ? [] : [.init(.cut, toClient: 1 << 20)] + Array(repeating: .init(.cut, toClient: 10_000), count: 9))
            let client = host.client(limits: limits, throttle: TransferThrottle(bytesPerSecond: 4 << 20), through: relay)
            let items = [folder, small].map { ($0.path, desktop.appendingPathComponent($0.lastPathComponent)) }
            let task = Task { try await client.fetch(items, progress: reports.add, settled: told.add) }
            if isCancelled {
                try await eventually { reports.all.last?.completedBytes ?? 0 > 1 << 20 }
                XCTAssertEqual(try desktop.names(), ["小.txt"], "没收完的看不见，收好的已经在了")
                task.cancel()
            }
            let outcome = await task.result
            XCTAssertThrowsError(try outcome.get())
            XCTAssertEqual(told.all, [0: isCancelled ? "CancellationError" : "closed", 1: "放好了"])
            XCTAssertEqual(try desktop.names(), ["小.txt"])
        }
    }

    // MARK: 在访达里显示

    func testRevealsTheFilesThatAreStillThere() async throws {
        let host = try await startFileHost(), file = try host.home.addFile("a.txt", Data()), folder = host.home.appendingPathComponent("Downloads"), client = host.client()
        try await client.reveal([file.path, host.home.path + "/没有", folder.path])
        XCTAssertEqual(host.revealed.all, [[file.realPath, folder.realPath]])
        await assertFileProblem(.notFound) { try await client.reveal([host.home.path + "/没有"]) }
        // 一次选了几千个也只说前面一些，不会被对方当成捣乱。
        try await client.reveal(Array(repeating: file.path, count: 1_000))
        XCTAssertEqual(host.revealed.all.count, 2)
    }

    // MARK: 损坏和同名

    func testDamagedPartialIsCaughtDeletedAndCanBeSentAgain() async throws {
        let host = try await startFileHost(), file = try host.mine.addFile("a.bin", .random(4 << 20))
        let relay = try await startFileRelay(to: host, faults: [.init(.cut, toHost: 2 << 20)])
        var limits = FileLimits()
        limits.retries = 0
        do {
            _ = try await host.client(limits: limits, throttle: TransferThrottle(bytesPerSecond: 8 << 20), through: relay).send([file])
            XCTFail("本应断开")
        } catch LinkError.closed {}
        let partial = host.drop.appendingPathComponent(try XCTUnwrap(host.drop.names().first))
        XCTAssertGreaterThan(partial.status.st_size, 10_000)
        let handle = try FileHandle(forUpdating: partial)
        try handle.seek(toOffset: 5_000)
        try handle.write(contentsOf: Data.random(100))
        try handle.close()

        let failed = try await host.client().send([file])
        XCTAssertEqual(failed.skipped.map(\.reason.kind), [.wrongContent])
        XCTAssertEqual(failed.saved, [])
        XCTAssertEqual(try host.drop.names(), [], "坏掉的半截要删掉")
        let again = try await host.client().send([file])
        XCTAssertEqual(again.skipped, [])
        XCTAssertEqual(try Data(contentsOf: host.drop.appendingPathComponent("a.bin")), try Data(contentsOf: file))
    }

    func testExistingFilesAreNeverOverwritten() async throws {
        let host = try await startFileHost(), file = try host.mine.addFile("报告.txt", Data("新".utf8)), other = try host.mine.addFile("b.txt", Data("新".utf8))
        let secret = try host.outside.addFile("别人的.txt", Data("原样".utf8))
        try host.drop.addFile("报告.txt", Data("旧".utf8))
        try host.drop.addFile("报告 2.txt", Data("旧".utf8))
        try FileManager.default.createSymbolicLink(at: host.drop.appendingPathComponent("b.txt"), withDestinationURL: secret)
        let result = try await host.client().send([file, other])
        XCTAssertEqual(result.saved.map { ($0 as NSString).lastPathComponent }, ["报告 3.txt", "b 2.txt"])
        XCTAssertEqual(try String(contentsOf: host.drop.appendingPathComponent("报告.txt"), encoding: .utf8), "旧")
        XCTAssertEqual(try String(contentsOf: host.drop.appendingPathComponent("报告 3.txt"), encoding: .utf8), "新")
        XCTAssertEqual(try String(contentsOf: secret, encoding: .utf8), "原样")
    }

    func testTheSameFileSentTwiceAtOnceArrivesTwice() async throws {
        let host = try await startFileHost(), file = try host.mine.addFile("a.bin", .random(2 << 20)), client = host.client()
        async let first = client.send([file])
        async let second = client.send([file, file])
        let results = try await [first, second]
        XCTAssertEqual(results.flatMap(\.skipped), [])
        XCTAssertEqual(Set(results.flatMap(\.saved)).count, 3)
        XCTAssertEqual(try host.drop.names(), ["a.bin", "a 2.bin", "a 3.bin"].sorted())
        for name in try host.drop.names() { XCTAssertEqual(try Data(contentsOf: host.drop.appendingPathComponent(name)), try Data(contentsOf: file), name) }
    }

    // MARK: 空间和限速

    func testNotEnoughSpaceStopsBeforeWritingAnything() async throws {
        var limits = FileLimits()
        limits.availableSpace = { _, _ in 1 << 30 + 1_500 }
        let full = try await startFileHost(limits: limits)
        let files = try (0..<3).map { try full.mine.addFile("\($0).bin", .random(600)) }
        await assertFileProblem(.noSpace) { _ = try await full.client().send(files) }
        XCTAssertEqual(try full.drop.names(), [])
        let enough = try await full.client().send([files[0], files[1]])
        XCTAssertEqual(enough.fileCount, 2, "正好留出 1 GB 就可以")

        let host = try await startFileHost(), remote = try host.home.addFile("a.bin", .random(2_000)), small = host.client(limits: limits)
        await assertFileProblem(.noSpace) { _ = try await small.fetch([remote.path], into: host.mine) }
        XCTAssertEqual(try host.mine.names(), [])
    }

    /// 传到一半，磁盘被别的程序占满：马上停下报错，剩下的内容和后面的文件都不再发。
    func testRunningOutOfSpaceMidwayStopsEverything() async throws {
        let checks = Atomic(0)
        var limits = FileLimits()
        // 第一次是开始前的总检查，之后是每个文件开始前的。
        limits.availableSpace = { _, _ in checks.add(1, ordering: .relaxed).oldValue == 0 ? .max : 0 }
        let host = try await startFileHost(limits: limits), relay = try await startFileRelay(to: host)
        let files = try [("大", 20 << 20), ("小", 10)].map { try host.mine.addFile($0, .random($1)) }
        await assertFileProblem(.noSpace) { _ = try await host.client(throttle: TransferThrottle(bytesPerSecond: 20 << 20), through: relay).send(files) }
        XCTAssertLessThan(try relay.flow(0).toHost, 10 << 20)
        XCTAssertEqual(try host.drop.names(), [])
    }

    func testThrottleHoldsInBothDirectionsAndCanBeRaisedMidway() async throws {
        let host = try await startFileHost(), file = try host.mine.addFile("a.bin", .random(700_000)), remote = try host.home.addFile("b.bin", .random(700_000))
        for direction in ["发送", "取回"] {
            // 开头可以先走 0.2 MB，剩下的要 0.25 秒。
            let client = host.client(throttle: TransferThrottle(bytesPerSecond: 2_000_000))
            @Sendable func run(_ progress: @escaping @Sendable (TransferProgress) -> Void = { _ in }) async throws {
                if direction == "发送" { _ = try await client.send([file], progress: progress) } else { _ = try await client.fetch([remote.path], into: host.mine, progress: progress) }
            }
            let start = ContinuousClock.now
            try await run()
            let limited = ContinuousClock.now - start
            XCTAssertGreaterThan(limited, .milliseconds(200), direction)
            XCTAssertLessThan(limited, .seconds(2), direction)

            // 按这个速度要传 10 秒
            client.throttle.bytesPerSecond = 64 << 10
            let slow = ContinuousClock.now
            try await run { if $0.completedBytes > 0 { client.throttle.bytesPerSecond = nil } }
            XCTAssertLessThan(ContinuousClock.now - slow, .seconds(5), direction)
        }
    }
}

// MARK: 工具

/// 一台被控端和它周围的文件夹，都在同一个临时目录里。
struct FileTestHost: Sendable {
    static let identity = try! DeviceIdentity.temporary(), controller = try! DeviceIdentity.temporary()

    /// 允许浏览的范围。
    let home: URL
    /// 被控端收到的文件。
    let drop: URL
    /// 主控端的文件。
    let mine: URL
    /// 谁都不该碰的地方。
    let outside: URL
    /// 让访达选中了哪些。测试里不会真的去打开访达。
    let revealed: FileTestReveals
    let channels: FileTestChannels
    let endpoint: NWEndpoint

    /// 本机反复开关大量连接时，系统挑的临时端口偶尔会撞上刚关掉的，报 EADDRINUSE（2026-12-26 实测，最多连着撞三次）。再连就换了端口。
    func connect(through relay: FileTestRelay? = nil) async throws -> SecureChannel {
        var attempts = 0
        while true {
            do {
                return try await SecureChannel.connect(to: relay?.endpoint ?? endpoint, as: Self.controller.issueConnectionIdentity(validFor: 3_600),
                                                       host: PairedPeer(id: Self.identity.id, name: "host", certificate: Self.identity.certificate))
            } catch LinkError.closed where attempts < 20 { attempts += 1 }
        }
    }

    func client(limits: FileLimits = FileLimits(), throttle: TransferThrottle = TransferThrottle(), through relay: FileTestRelay? = nil) -> FileClient {
        FileClient(connect: { try await connect(through: relay) }, throttle: throttle, limits: limits)
    }
}

extension XCTestCase {
    /// - Parameter answer: 不给就用真正的 FileServer，给了就由测试扮演不老实的被控端。
    func startFileHost(limits: FileLimits = FileLimits(), answer: (@Sendable (SecureChannel) async -> Void)? = nil, folderUnderPointer: FileServer.FolderUnderPointer? = nil) async throws -> FileTestHost {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("peacedesk-files-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let home = folder.appendingPathComponent("home"), drop = home.appendingPathComponent("Downloads/PeaceDesk")
        let mine = folder.appendingPathComponent("mine"), outside = folder.appendingPathComponent("outside")
        for folder in [drop, mine, outside] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        let revealed = FileTestReveals(), server = FileServer(roots: [home], dropFolder: drop, folderUnderPointer: folderUnderPointer, reveal: { revealed.add($0) }, limits: limits), peers = try PeerStore(url: nil), controller = FileTestHost.controller
        try peers.add(PairedPeer(id: controller.id, name: "controller", certificate: controller.certificate))
        let listener = try SecureListener.session(port: freePort(), loopbackOnly: true, identity: FileTestHost.identity.issueConnectionIdentity(validFor: 3_600), peers: peers), channels = FileTestChannels()
        let port = try await listener.start(onChannel: { channel in
            channels.add(channel)
            Task {
                if let answer { await answer(channel) } else { await server.serve(channel) }
                channels.finishOne()
            }
        })
        // 实现坏掉时，一方可能永远等着另一方说话。到点就断开，让测试失败，而不是卡住整套测试。
        let deadline = Task {
            try await Task.sleep(for: .seconds(30))
            listener.stop()
            channels.close()
        }
        addTeardownBlock {
            deadline.cancel()
            listener.stop()
            channels.close()
        }
        return FileTestHost(home: home, drop: drop, mine: mine, outside: outside, revealed: revealed, channels: channels, endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!))
    }

    func startFileRelay(to host: FileTestHost, faults: [FileTestRelay.Fault] = []) async throws -> FileTestRelay {
        let relay = try FileTestRelay(to: host, faults: faults)
        try await relay.start()
        addTeardownBlock { relay.stop() }
        return relay
    }

    func assertFileProblem(_ kind: FileProblem.Kind, file: StaticString = #filePath, line: UInt = #line, _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("本应报错", file: file, line: line)
        } catch {
            XCTAssertEqual((error as? FileProblem)?.kind, kind, "\(error)", file: file, line: line)
        }
    }

    func eventually(within seconds: Double = 10, file: StaticString = #filePath, line: UInt = #line, _ condition: () throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while try !condition() {
            guard ContinuousClock.now < deadline else { return XCTFail("一直没有发生", file: file, line: line) }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

/// 监听不让系统挑端口：它挑的那一段（49152 起）隔一阵就有十几秒，新开的监听谁都连不上，一律报 EADDRINUSE（2026-12-27 用不带本应用代码的小程序实测）。
func freePort() throws -> UInt16 {
    for _ in 0..<50 {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0), port = UInt16.random(in: 20_000..<45_000)
        defer { close(descriptor) }
        if SocketAddress(host: "127.0.0.1", port: port)!.withSockaddr({ Darwin.bind(descriptor, $0, $1) }) == 0 { return port }
    }
    throw LinkError.socket("找空闲端口", EADDRINUSE)
}

/// 夹在中间转发的一段网络：记下每条连接各传了多少，还能让它中途出故障。
final class FileTestRelay: Sendable {
    struct Fault: Sendable {
        enum Effect: Sendable { case cut, freeze, loseAnswers }
        var effect: Effect, toHost: Int, toClient: Int
        /// 任一方向传过这么多字节时发作。
        init(_ effect: Effect, toHost: Int = .max, toClient: Int = .max) { (self.effect, self.toHost, self.toClient) = (effect, toHost, toClient) }
    }

    struct Flow: Sendable {
        /// 刚连上时两边手里没传完的内容各有多少。上次断开时还在路上的已经作废，不能算对方有了。
        var hostHad: Int, clientHad: Int
        /// 之后两个方向各传了多少。
        var toHost = 0, toClient = 0
    }

    private let listener: NWListener
    private let host: FileTestHost
    /// 第几条连接出什么故障，之后的都正常。
    private let faults: [Fault]
    private let state = Mutex<(flows: [Flow], connections: [NWConnection])>(([], []))
    private let queue = DispatchQueue(label: "relay")

    var flows: [Flow] { state.withLock { $0.flows } }
    /// 第几条连接。没有那么多时让测试失败，而不是越界崩溃。
    func flow(_ index: Int) throws -> Flow { try XCTUnwrap(flows.dropFirst(index).first, "一共只有 \(flows.count) 条连接") }

    /// 收的一方刚连上时已有的，加上这条连接传的，只能比文件大一点点。
    func assertSentOnlyTheRest(of size: Int, on index: Int, toHost: Bool, file: StaticString = #filePath, line: UInt = #line) throws {
        let flow = try flow(index), kept = toHost ? flow.hostHad : flow.clientHad, sent = toHost ? flow.toHost : flow.toClient
        XCTAssertGreaterThan(kept, 200_000, "之前存下的太少，看不出是不是接着传的", file: file, line: line)
        XCTAssertLessThan(kept + sent, size + 100_000, "没有接着传", file: file, line: line)
    }
    var endpoint: NWEndpoint { .hostPort(host: "127.0.0.1", port: listener.port!) }

    init(to host: FileTestHost, faults: [Fault]) throws {
        (self.host, self.faults) = (host, faults)
        let parameters = Self.parameters
        parameters.requiredLocalEndpoint = try .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: freePort())!)
        listener = try NWListener(using: parameters)
    }

    private static var parameters: NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        return NWParameters(tls: nil, tcp: tcp)
    }

    func start() async throws {
        listener.newConnectionHandler = { [weak self] in self?.accept($0) }
        await withCheckedContinuation { continuation in
            listener.stateUpdateHandler = { if case .ready = $0 { continuation.resume() } }
            listener.start(queue: queue)
        }
        listener.stateUpdateHandler = nil
    }

    func stop() {
        listener.cancel()
        state.withLock { $0.connections }.forEach { $0.cancel() }
    }

    private func accept(_ client: NWConnection) {
        let onward = NWConnection(to: host.endpoint, using: Self.parameters)
        onward.stateUpdateHandler = { [weak self] in
            guard let self else { return onward.cancel() }
            switch $0 {
            case .ready:
                join(client, onward)
            case .waiting:
                // 这一段同样会撞上端口，换一条再连。
                onward.cancel()
                queue.asyncAfter(deadline: .now() + .milliseconds(5)) { self.accept(client) }
            default: return
            }
            onward.stateUpdateHandler = nil
        }
        onward.start(queue: queue)
    }

    private func join(_ client: NWConnection, _ onward: NWConnection) {
        let flow = Flow(hostHad: host.drop.partialBytes, clientHad: host.mine.partialBytes)
        let index = state.withLock {
            $0.flows.append(flow)
            $0.connections += [client, onward]
            return $0.flows.count - 1
        }
        client.start(queue: queue)
        forward(index, from: client, to: onward, isToHost: true)
        forward(index, from: onward, to: client, isToHost: false)
    }

    private func forward(_ index: Int, from source: NWConnection, to sink: NWConnection, isToHost: Bool) {
        source.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [self] data, _, _, _ in
            guard let data, !data.isEmpty else {
                source.cancel()
                sink.cancel()
                return
            }
            let flow = state.withLock {
                if isToHost { $0.flows[index].toHost += data.count } else { $0.flows[index].toClient += data.count }
                return $0.flows[index]
            }
            if faults.indices.contains(index), flow.toHost >= faults[index].toHost || flow.toClient >= faults[index].toClient {
                switch faults[index].effect {
                case .cut:
                    source.cancel()
                    sink.cancel()
                    return
                case .freeze: return
                case .loseAnswers: if !isToHost { return }
                }
            }
            sink.send(content: data, completion: .contentProcessed { [self] error in if error == nil { forward(index, from: source, to: sink, isToHost: isToHost) } })
        }
    }
}

final class FileTestChannels: Sendable {
    private let channels = Mutex<[SecureChannel]>([]), finished = Atomic(0)
    /// 被控端手里没有没处理完的了。线断了以后，已经收到的它还要写完。
    var isIdle: Bool { channels.withLock { $0.count } == finished.load(ordering: .acquiring) }
    func add(_ channel: SecureChannel) { channels.withLock { $0.append(channel) } }
    func finishOne() { finished.add(1, ordering: .releasing) }
    func close() { channels.withLock { $0 }.forEach { $0.close() } }
}

final class FileTestReveals: Sendable {
    private let paths = Mutex<[[String]]>([])
    var all: [[String]] { paths.withLock { $0 } }
    func add(_ files: [URL]) { paths.withLock { $0.append(files.map(\.path)) } }
}

/// 每一项怎么样了，按编号记。
final class FileTestOutcomes: Sendable {
    private let outcomes = Mutex<[Int: String]>([:])
    var all: [Int: String] { outcomes.withLock { $0 } }

    func add(_ index: Int, _ problem: (any Error)?) {
        let outcome = switch problem {
        case nil: "放好了"
        case let problem as FileProblem: problem.kind.rawValue
        case let problem?: String(describing: problem).components(separatedBy: "(")[0]
        }
        outcomes.withLock { XCTAssertNil($0.updateValue(outcome, forKey: index), "第 \(index) 项说了两次") }
    }
}

final class FileTestReports: Sendable {
    private let reports = Mutex<[TransferProgress]>([])
    var all: [TransferProgress] { reports.withLock { $0 } }
    func add(_ report: TransferProgress) { reports.withLock { $0.append(report) } }
}

extension Data {
    static func random(_ count: Int) -> Data {
        var data = Data(count: count)
        data.withUnsafeMutableBytes { arc4random_buf($0.baseAddress, $0.count) }
        return data
    }
}

extension URL {
    @discardableResult
    func addFile(_ name: String, _ content: Data) throws -> URL {
        let file = appendingPathComponent(name)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try content.write(to: file)
        return file
    }

    /// 里面的名字，包括隐藏文件。
    func names() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: path).sorted() }

    /// 里面没传完的内容一共有多少字节。
    var partialBytes: Int {
        ((try? names()) ?? []).filter(FileName.isPartial).reduce(0) { $0 + ((try? FileManager.default.attributesOfItem(atPath: appendingPathComponent($1).path)[.size] as? Int) ?? 0) }
    }

    /// 临时目录在 /var 下面，而 /var 是个符号链接。
    var realPath: String {
        guard let real = realpath(path, nil) else { return "不存在：\(path)" }
        defer { free(real) }
        return String(cString: real)
    }

    var status: stat {
        var status = stat()
        XCTAssertEqual(lstat(path, &status), 0, path)
        return status
    }

    func setModified(_ time: timespec) { XCTAssertEqual(utimensat(AT_FDCWD, path, [time, time], 0), 0) }

    var quarantineAgent: String? {
        (try? resourceValues(forKeys: [.quarantinePropertiesKey]))?.quarantineProperties?[kLSQuarantineAgentNameKey as String] as? String
    }
}

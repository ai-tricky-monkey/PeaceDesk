import XCTest
@testable import PeaceDeskLink
@testable import PeaceDeskShare

final class FileListingTests: XCTestCase {
    func testFolderShowsWhatIsInsideAndHowToGoUp() async throws {
        let host = try await startFileHost(), client = host.client(), manager = FileManager.default
        let file = try host.home.addFile("文件 10.txt", .random(1_234))
        file.setModified(timespec(tv_sec: 1_600_000_000, tv_nsec: 500_000_000))
        try host.home.addFile("文件 9.txt", Data())
        try host.home.addFile(".隐藏", Data())
        XCTAssertEqual(chflags(try host.home.addFile("也隐藏", Data()).path, UInt32(UF_HIDDEN)), 0)
        try manager.createSymbolicLink(at: host.home.appendingPathComponent("去下载"), withDestinationURL: host.home.appendingPathComponent("Downloads"))
        try manager.createSymbolicLink(at: host.home.appendingPathComponent("去外面"), withDestinationURL: host.outside)

        let home = try await client.list()
        XCTAssertEqual(home.path, host.home.realPath, "符号链接已解析")
        XCTAssertNil(home.parent, "已经到顶，不能再往上")
        XCTAssertEqual(home.roots, [host.home.realPath])
        XCTAssertEqual(home.omitted, 0)
        XCTAssertEqual(Set(home.entries.map(\.name)), [".隐藏", "Downloads", "去外面", "去下载", "文件 9.txt", "文件 10.txt", "也隐藏"])
        XCTAssertEqual(home.entries.map(\.name).filter { $0.hasPrefix("文件") }, ["文件 9.txt", "文件 10.txt"], "数字按大小排，和访达一样")
        let entries = Dictionary(uniqueKeysWithValues: home.entries.map { ($0.name, $0) })
        XCTAssertEqual(entries["文件 10.txt"]?.size, 1_234)
        XCTAssertEqual(entries["文件 10.txt"]?.modified, Date(timeIntervalSince1970: 1_600_000_000.5))
        XCTAssertEqual(Set(home.entries.filter(\.isFolder).map(\.name)), ["Downloads", "去下载"], "指向范围之外的不当作文件夹")
        XCTAssertEqual(Set(home.entries.filter(\.isHidden).map(\.name)), [".隐藏", "也隐藏"])

        let downloads = try await client.list(home.path(of: try XCTUnwrap(entries["去下载"])))
        XCTAssertEqual(downloads.path, host.home.realPath + "/Downloads")
        XCTAssertEqual(downloads.parent, home.path)
        XCTAssertEqual(downloads.entries.map(\.name), ["PeaceDesk"])
    }

    /// 「外接盘」里总有启动盘，它其实是指向「/」的链接。那里不让看，显示出来像个 1 字节的文件，点了只会报错。
    func testTheStartupDiskIsNotShownAmongTheExternalOnes() async throws {
        let host = try await startFileHost()
        try FileManager.default.createSymbolicLink(atPath: host.home.path + "/Macintosh HD", withDestinationPath: "/")
        try host.home.addFile("备份盘/照片.jpg", Data())
        let entries = try await host.client().list().entries
        XCTAssertEqual(Set(entries.filter { !$0.isHidden }.map(\.name)), ["Downloads", "备份盘"])
    }

    /// 单条消息最多 4 MB。名字全是最长的汉字时也不能超过。
    func testHugeFoldersArriveInPartsUpToALimit() async throws {
        var limits = FileLimits()
        limits.listedEntries = 300
        let host = try await startFileHost(limits: limits), many = host.home.appendingPathComponent("很多"), long = host.home.appendingPathComponent("很长")
        for folder in [many, long] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false) }
        for number in 0..<350 { close(open(many.path + "/\(number)", O_CREAT | O_WRONLY, 0o600)) }
        for number in 0..<260 { close(open(long.path + "/" + String(repeating: "长", count: 251) + "\(1_000 + number)", O_CREAT | O_WRONLY, 0o600)) }
        let folder = try await host.client(limits: limits).list(many.path)
        XCTAssertEqual(folder.entries.count, 300)
        XCTAssertEqual(folder.omitted, 50)
        XCTAssertEqual(Set(folder.entries.map(\.name)).count, 300)
        let names = try await host.client().list(long.path)
        XCTAssertEqual(names.entries.count, 260)
        // 取回前的清点结果同样分段。
        let link = FileLink(try await host.connect(), limits: FileLimits())
        defer { link.close() }
        try await link.send(FileRequest.survey(path: long.path))
        var parts: [Int] = []
        while case .surveyed(let items) = try await link.answer(within: .seconds(10)) { parts.append(items.count) }
        XCTAssertEqual(parts, [250, 11], "连同文件夹自己")

        limits.surveyedItems = 100
        let strict = try await startFileHost(limits: limits)
        for number in 0..<101 { try strict.home.addFile("很多/\(number)", Data()) }
        let refused = try await strict.client().fetch([strict.home.path + "/很多"], into: strict.mine)
        XCTAssertEqual(refused.skipped.map(\.reason.kind), [.tooManyItems])
    }

    func testProblemsAreExplainedInWords() async throws {
        let host = try await startFileHost(), client = host.client(), locked = host.home.appendingPathComponent("锁住")
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: false, attributes: [.posixPermissions: 0])
        addTeardownBlock { chmod(locked.path, 0o700) }
        let file = try host.home.addFile("a.txt", Data())
        await assertFileProblem(.noPermission) { _ = try await client.list(locked.path) }
        await assertFileProblem(.notAFolder) { _ = try await client.list(file.path) }
        await assertFileProblem(.notFound) { _ = try await client.list(host.home.path + "/没有") }
        XCTAssertEqual(FileProblem(code: EACCES, "打开").localizedDescription, "没有权限")
        XCTAssertTrue(FileProblem(code: EPERM, "打开").localizedDescription.contains("隐私与安全性"), "被隐私保护拦下时要说去哪里打开")
    }

    /// 对方的屏幕上弹着授权提示时，它连着但答不上来。
    func testSilentHostIsReportedInsteadOfWaitingForever() async throws {
        let host = try await startFileHost(answer: { channel in
            var limits = FileLimits()
            limits.heartbeat = .milliseconds(20)
            let link = FileLink(channel, limits: limits)
            while (try? await link.receive()) != nil {}
        })
        var limits = FileLimits()
        (limits.patience, limits.longPatience) = (.milliseconds(100), .milliseconds(150))
        let client = host.client(limits: limits), file = try host.mine.addFile("夹/a.txt", Data()), start = ContinuousClock.now
        await assertFileProblem(.noAnswer) { _ = try await client.list() }
        await assertFileProblem(.noAnswer) { _ = try await client.fetch(["/a", "/b"], into: host.mine) }
        await assertFileProblem(.noAnswer) { _ = try await client.send([file.deletingLastPathComponent()]) }
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(5))
    }

    /// 一次选了很多文件取回时，清点不能一个一个地等来回：对方收齐十个请求才开始回答，也要能继续。
    func testManySelectedItemsAreSurveyedTogether() async throws {
        let host = try await startFileHost(answer: { channel in
            let link = FileLink(channel, limits: FileLimits())
            for _ in 0..<10 { _ = try? await link.receive() }
            for number in 0..<10 { try? await link.send(FileReply.refused(FileProblem(.notFound, "\(number)"))) }
            while (try? await link.receive()) != nil {}
        })
        var limits = FileLimits()
        limits.longPatience = .milliseconds(500)
        let paths = (0..<10).map { "/\($0)" }, result = try await host.client(limits: limits).fetch(paths, into: host.mine)
        XCTAssertEqual(result.skipped, paths.indices.map { SkippedItem(path: paths[$0], reason: FileProblem(.notFound, "\($0)")) })
    }

    func testCancellingAListReturnsAtOnce() async throws {
        let host = try await startFileHost(answer: { channel in while (try? await channel.receive()) != nil {} })
        let task = Task { try await host.client().list() }
        try await Task.sleep(for: .milliseconds(150))
        let start = ContinuousClock.now
        task.cancel()
        let outcome = await task.result
        XCTAssertThrowsError(try outcome.get()) { XCTAssertTrue($0 is CancellationError, "界面据此知道不用报错：\($0)") }
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(1))
    }

    /// 还没连上就取消，例如很快地点进另一个文件夹。报出来的同样要是取消。
    func testCancellingWhileStillConnectingIsReportedAsCancelled() async throws {
        let host = try await startFileHost(), file = try host.mine.addFile("a.txt", Data())
        let client = FileClient(connect: {
            try? await Task.sleep(for: .seconds(30))
            throw LinkError.closed
        })
        let operations: [@Sendable () async throws -> Void] = [
            { _ = try await client.list() }, { _ = try await client.send([file]) }, { _ = try await client.fetch(["/a"], into: host.mine) },
        ]
        for (number, operation) in operations.enumerated() {
            let task = Task { try await operation() }
            try await Task.sleep(for: .milliseconds(50))
            task.cancel()
            let outcome = await task.result
            XCTAssertThrowsError(try outcome.get()) { XCTAssertTrue($0 is CancellationError, "第 \(number) 个：\($0)") }
        }
    }
}

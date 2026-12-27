import AppKit
import PeaceDeskCore
import Synchronization
import XCTest
@testable import PeaceDeskLink
@testable import PeaceDeskShare

/// 剪贴板带文件：凭编号去取，放上对方的剪贴板，用完清掉。只用私有的剪贴板和临时目录。
final class ClipboardFilesTests: XCTestCase {
    /// 一台被控端：几乎什么都不让浏览，有一块自己的剪贴板。
    private struct Host {
        let files: FileTestHost
        let picked = PickedFiles()
        let clipboard: PrivateClipboard
        let folder: ClipboardFolder
        /// 放剪贴板文件的地方。
        let cache: URL
    }

    /// 看得勤一点，剪贴板一换就不再看，测试结束时不会还有人用着它。
    private static let timing = ClipboardFolder.Timing(check: .milliseconds(10))

    private func startHost(limits: FileLimits = FileLimits(), timing: ClipboardFolder.Timing = ClipboardFilesTests.timing) async throws -> Host {
        let clipboard = makeClipboard(), server = Mutex<FileServer?>(nil)
        let files = try await startFileHost(limits: limits) { await server.withLock { $0 }?.serve($0) }
        let cache = files.outside.appending(path: "Clipboard")
        let host = Host(files: files, clipboard: clipboard, folder: ClipboardFolder(root: cache, pasteboard: clipboard.name, timing: timing), cache: cache)
        server.withLock { $0 = FileServer(roots: [files.home], dropFolder: files.drop, picked: host.picked, clipboard: host.folder, limits: limits) }
        return host
    }

    private func makeClipboard() -> PrivateClipboard {
        let clipboard = PrivateClipboard()
        addTeardownBlock { clipboard.remove() }
        return clipboard
    }

    // MARK: 被控端上复制的，凭编号去取

    /// 人自己选中的，在平时不让浏览的地方也能取，文件夹里的也一起。
    func testCopiedFilesAreFetchedWhereverTheyAre() async throws {
        let host = try await startHost(), files = host.files
        let letter = try files.outside.addFile("信.txt", Data("你好".utf8)), folder = files.outside.appending(path: "照片")
        for (name, size) in [("a.jpg", 3_000), ("子文件夹/b.jpg", 70_000)] { _ = try folder.addFile(name, .random(size)) }
        let copy = try XCTUnwrap(host.picked.pick(LocalFiles([letter, folder]), by: .copy))
        XCTAssertEqual(copy.count, 2)
        XCTAssertEqual(copy.bytes, 73_006)

        let result = try await files.client().fetch(copy, into: files.mine)
        XCTAssertEqual(result.skipped, [])
        XCTAssertEqual(Set(result.saved.map { ($0 as NSString).lastPathComponent }), ["信.txt", "照片"])
        for path in ["信.txt", "照片/a.jpg", "照片/子文件夹/b.jpg"] {
            XCTAssertEqual(try Data(contentsOf: files.mine.appending(path: path)), try Data(contentsOf: files.outside.appending(path: path)), path)
        }
        await assertFileProblem(.outsideRoots) { _ = try await files.client().list(files.outside.realPath) }
    }

    func testFilesOfTheSameNameAreKeptApart() async throws {
        let host = try await startHost(), files = host.files
        let same = try ["甲", "乙", "丙"].map { try files.outside.addFile("\($0)/报告.txt", Data($0.utf8)) }
        let copy = try XCTUnwrap(host.picked.pick(LocalFiles(same), by: .copy))
        _ = try await files.client().fetch(copy, into: files.mine)
        XCTAssertEqual(try ["报告.txt", "报告 2.txt", "报告 3.txt"].map { try String(contentsOf: files.mine.appending(path: $0), encoding: .utf8) }, ["甲", "乙", "丙"])
    }

    /// 只放行这一次的，再复制一次就作废。拖动的另算。
    func testOnlyTheLatestCopyCanBeFetched() async throws {
        let host = try await startHost(), files = host.files, client = files.client()
        let (first, second) = (try files.outside.addFile("一", .random(10)), try files.outside.addFile("二", .random(10)))
        let old = try XCTUnwrap(host.picked.pick(LocalFiles([first]), by: .copy)), dragged = try XCTUnwrap(host.picked.pick(LocalFiles([second]), by: .drag))
        let new = try XCTUnwrap(host.picked.pick(LocalFiles([second]), by: .copy))
        await assertFileProblem(.notFound) { _ = try await client.fetch(old, into: files.mine) }
        for copy in [new, dragged] {
            let fetched = try await client.fetch(copy, into: files.mine)
            XCTAssertEqual(fetched.fileCount, 1)
        }
        host.picked.forget(.copy)
        await assertFileProblem(.notFound) { _ = try await client.fetch(new, into: files.mine) }
        await assertFileProblem(.notFound) { _ = try await client.fetch(FileCopy(id: UUID(), count: 1, bytes: 1), into: files.mine) }
        XCTAssertNil(host.picked.pick(LocalFiles(urls: [URL(filePath: "/")], bytes: nil), by: .copy), "整个启动盘不能这样取")
    }

    /// 取到一半，人在那边又复制了别的：已经开始的取完。
    func testAFetchUnderWayOutlivesTheNextCopy() async throws {
        let host = try await startHost(), files = host.files, client = files.client(throttle: TransferThrottle(bytesPerSecond: 4 << 20))
        let items = try (0..<3).map { try files.outside.addFile("\($0)", .random(1 << 20)) }
        let copy = try XCTUnwrap(host.picked.pick(LocalFiles(items), by: .copy))
        let result = try await client.fetch(copy, into: files.mine) { [picked = host.picked] in if $0.completedBytes > 0 { picked.forget(.copy) } }
        XCTAssertEqual(result.skipped, [])
        XCTAssertEqual(result.fileCount, 3)
    }

    /// 取到一半断了线，这期间人在那边又复制了别的：换一条连接接着取完。那边可能很久都不知道旧的已经断了。
    func testAFetchContinuesOnANewConnectionAfterTheNextCopy() async throws {
        var limits = FileLimits()
        (limits.heartbeat, limits.silence) = (.milliseconds(50), .seconds(1))
        for effect in [FileTestRelay.Fault.Effect.cut, .freeze] {
            let host = try await startHost(), files = host.files, file = try files.outside.addFile("大.bin", .random(6 << 20))
            // 第一条连接是去问里面有什么。
            let relay = try await startFileRelay(to: files, faults: [.init(effect), .init(effect, toClient: 2 << 20)])
            let client = files.client(limits: limits, throttle: TransferThrottle(bytesPerSecond: 8 << 20), through: relay)
            let copy = try XCTUnwrap(host.picked.pick(LocalFiles([file]), by: .copy))
            let result = try await client.fetch(copy, into: files.mine) { [picked = host.picked] in
                if $0.completedBytes > 0 { picked.forget(.copy) }
                if $0.isReconnecting { client.throttle.bytesPerSecond = nil }
            }
            XCTAssertEqual(result.skipped, [], "\(effect)")
            XCTAssertEqual(try Data(contentsOf: files.mine.appending(path: "大.bin")), try Data(contentsOf: file), "\(effect)")
            XCTAssertEqual(relay.flows.count, 3, "\(effect)")
            try relay.assertSentOnlyTheRest(of: 6 << 20, on: 2, toHost: false)
        }
    }

    /// 取到一半停下了，回那边再复制一次同一个文件：编号是新的，也接着上次的取。
    func testCopyingTheSameFileAgainContinuesTheFetch() async throws {
        let host = try await startHost(), files = host.files, file = try files.outside.addFile("大.bin", .random(6 << 20)), relay = try await startFileRelay(to: files)
        let client = files.client(throttle: TransferThrottle(bytesPerSecond: 8 << 20), through: relay), copy = try XCTUnwrap(host.picked.pick(LocalFiles([file]), by: .copy))
        let task = Task { try await client.fetch(copy, into: files.mine) }
        try await eventually { files.mine.partialBytes > 2 << 20 }
        task.cancel()
        _ = await task.result
        client.throttle.bytesPerSecond = nil
        let again = try XCTUnwrap(host.picked.pick(LocalFiles([file]), by: .copy)), result = try await client.fetch(again, into: files.mine)
        XCTAssertNotEqual(again.id, copy.id)
        XCTAssertEqual(result.skipped, [])
        XCTAssertEqual(try Data(contentsOf: files.mine.appending(path: "大.bin")), try Data(contentsOf: file))
        try relay.assertSentOnlyTheRest(of: 6 << 20, on: 3, toHost: false)
    }

    /// 编号后面跟什么都出不了人选中的那几个。
    func testACopyOpensNothingElse() async throws {
        let host = try await startHost(), files = host.files, folder = files.outside.appending(path: "选中的")
        _ = try folder.addFile("里面/a", .random(1))
        let secret = try files.outside.addFile("秘密", .random(1)), chosen = try files.outside.addFile("单个", .random(1))
        try FileManager.default.createSymbolicLink(at: folder.appending(path: "链接"), withDestinationURL: files.outside)
        let copy = try XCTUnwrap(host.picked.pick(LocalFiles([folder, chosen]), by: .copy)), readable = ReadableFiles(roots: AllowedRoots([files.home]), picked: host.picked)
        for inside in ["选中的", "选中的/里面", "选中的/里面/a", "单个"] { XCTAssertNoThrow(try readable.open("\(copy.path)/\(inside)"), inside) }
        for outside in ["秘密", "..", "../秘密", "选中的/../秘密", "选中的/里面/../../秘密", "选中的/链接", "选中的/链接/秘密", "选中的//里面", "选中的/", "单个/x", "", "/", secret.path] {
            XCTAssertThrowsError(try readable.open("\(copy.path)/\(outside)"), outside)
        }
        for path in [copy.path, "picked:", "picked:\(UUID())/单个", "picked:../秘密", "picked:\(copy.id.uuidString.dropLast())/单个"] { XCTAssertThrowsError(try readable.open(path), path) }
        XCTAssertThrowsError(try readable.list("\(copy.path)/选中的", limit: 10))

        // 选中以后被换成了指向别处的链接。
        try FileManager.default.removeItem(at: chosen)
        try FileManager.default.createSymbolicLink(at: chosen, withDestinationURL: secret)
        XCTAssertThrowsError(try readable.open("\(copy.path)/单个"))
    }

    /// 数不完的不等：文件夹太大，或者系统正在问能不能看。
    func testCountingHowMuchNeverTakesLong() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "peacedesk-test-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let file = try folder.addFile("a", .random(5)), missing = folder.appending(path: "没有")
        XCTAssertEqual(LocalFiles([file, missing]).bytes, 5)
        XCTAssertEqual(LocalFiles([folder, file]).bytes, 10)
        XCTAssertNil(FileTree.totalBytes(of: [folder], within: .nanoseconds(0)))
    }

    // MARK: 主控端上复制的，放上被控端的剪贴板

    func testSentFilesAreReadyToPasteAndStayOutOfDownloads() async throws {
        let host = try await startHost(), files = host.files, folder = files.mine.appending(path: "资料")
        _ = try folder.addFile("里面/b.txt", Data("乙".utf8))
        let file = try files.mine.addFile("报告 #1?.txt", Data("甲".utf8))
        host.clipboard.copy("旧内容")
        let result = try await files.client().send([file, folder], toClipboard: true)
        XCTAssertEqual(result.skipped, [])
        let pasted = host.clipboard.files
        XCTAssertEqual(Set(pasted.map(\.lastPathComponent)), ["报告 #1?.txt", "资料"])
        XCTAssertEqual(Set(pasted.map(\.realPath)), Set(result.saved))
        XCTAssertTrue(pasted.allSatisfy(host.folder.contains))
        for (path, content) in [("报告 #1?.txt", "甲"), ("资料/里面/b.txt", "乙")] {
            XCTAssertEqual(try String(contentsOf: pasted[0].deletingLastPathComponent().appending(path: path), encoding: .utf8), content)
        }
        XCTAssertTrue(host.clipboard.types.contains(.writtenByPeaceDesk), "不是人在那边复制的，不能又送回来")
        XCTAssertTrue(host.clipboard.types.contains(.transient), "剪贴板历史不用记")
        XCTAssertEqual(try files.drop.names(), [])
    }

    /// 传到一半断线，接着传完，剪贴板上还是那几个，不多也不少。
    func testAnInterruptedCopyIsCompletedAfterReconnecting() async throws {
        let host = try await startHost(), files = host.files
        let relay = try await startFileRelay(to: files, faults: [.init(.cut, toHost: 3 << 20), .init(.cut, toHost: 1 << 20)])
        let items = try (0..<4).map { try files.mine.addFile("\($0).bin", .random(1 << 20)) }
        let result = try await files.client(through: relay).send(items, toClipboard: true)
        XCTAssertGreaterThanOrEqual(relay.flows.count, 3)
        XCTAssertEqual(result.fileCount, 4)
        XCTAssertEqual(host.clipboard.files.map(\.lastPathComponent), items.map(\.lastPathComponent))
        XCTAssertEqual(try host.clipboard.files.map { try Data(contentsOf: $0) }, try items.map { try Data(contentsOf: $0) })
        XCTAssertEqual(try host.cache.names().count, 1)
    }

    /// 传到一半不要了：等一阵没有再来，收下的就删掉。不用等下一次复制，也不用等应用重新打开。
    func testAnAbandonedCopyIsRemovedBeforeLong() async throws {
        let host = try await startHost(timing: .init(check: .milliseconds(10), grace: .milliseconds(300))), files = host.files, file = try files.mine.addFile("大.bin", .random(6 << 20))
        let task = Task { try await files.client(throttle: TransferThrottle(bytesPerSecond: 8 << 20)).send([file], toClipboard: true) }
        try await eventually { (try? host.cache.names().first).map { host.cache.appending(path: $0).partialBytes > 1 << 20 } ?? false }
        task.cancel()
        _ = await task.result
        XCTAssertEqual(try host.cache.names().count, 1, "可能只是断了线，马上会接着传")
        try await eventually { try host.cache.names().isEmpty }
    }

    /// 只是断了线，又连上来接着传的，传多久都不能删。
    func testACopyThatCameBackIsKeptWhileItIsStillArriving() async throws {
        let host = try await startHost(timing: .init(check: .milliseconds(10), grace: .seconds(1))), files = host.files
        let items = try (0..<4).map { try files.mine.addFile("\($0).bin", .random(1 << 20)) }, relay = try await startFileRelay(to: files, faults: [.init(.cut, toHost: 1 << 20)])
        // 断了 0.1 秒就重连，之后还要传一秒半，比等的时间长。
        let result = try await files.client(throttle: TransferThrottle(bytesPerSecond: 2 << 20), through: relay).send(items, toClipboard: true)
        XCTAssertEqual(relay.flows.count, 2)
        XCTAssertEqual(result.fileCount, 4)
        XCTAssertEqual(try host.clipboard.files.map { try Data(contentsOf: $0) }, try items.map { try Data(contentsOf: $0) })
    }

    /// 传的时候人在那边又复制了别的：那个更新，不能盖掉，也要说清楚没有放上去。
    func testSomethingCopiedThereMeanwhileIsNotOverwritten() async throws {
        let host = try await startHost(), files = host.files, file = try files.mine.addFile("a", .random(1 << 20)), hasCopied = Atomic(false)
        await assertFileProblem(.clipboardChanged) {
            _ = try await files.client(throttle: TransferThrottle(bytesPerSecond: 4 << 20)).send([file], toClipboard: true) { [clipboard = host.clipboard] in
                if $0.completedBytes > 0, !hasCopied.exchange(true, ordering: .relaxed) { clipboard.copy("后来的") }
            }
        }
        XCTAssertEqual(host.clipboard.text, "后来的")
        XCTAssertEqual(try host.cache.names(), [], "用不上的不留着")
    }

    func testAHostThatCannotTakeCopiedFilesSaysSoBeforeAnythingIsSent() async throws {
        let files = try await startFileHost(), file = try files.mine.addFile("a", .random(10))
        await assertFileProblem(.unsupported) { _ = try await files.client().send([file], toClipboard: true) }
        XCTAssertEqual(try files.drop.names(), [])
    }

    func testNothingUsableLeavesTheClipboardAlone() async throws {
        let host = try await startHost(), files = host.files, link = files.mine.appending(path: "链接")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: files.home)
        host.clipboard.copy("原来的")
        let result = try await files.client().send([link], toClipboard: true)
        XCTAssertEqual(result.saved, [])
        XCTAssertEqual(result.skipped.count, 1)
        XCTAssertEqual(host.clipboard.text, "原来的")
    }

    // MARK: 那个文件夹

    /// 答复丢在路上时会再要一次；断线太久，先前收下的可能已经清掉了。
    func testPuttingFilesOnTheClipboardIsDoneOnceAndOnlyWhenComplete() async throws {
        let cache = makeFolder(), clipboard = makeClipboard(), folder = ClipboardFolder(root: cache, pasteboard: clipboard.name, timing: Self.timing), id = UUID()
        await assertFileProblem(.notFound) { try await folder.putOnPasteboard(id, count: 1) }
        _ = try folder.expect(id).addFile("a", .random(1))
        await assertFileProblem(.notFound) { try await folder.putOnPasteboard(id, count: 2) }
        await assertFileProblem(.notFound) { try await folder.putOnPasteboard(id, count: 0) }
        XCTAssertEqual(clipboard.files, [])
        try await folder.putOnPasteboard(id, count: 1)
        let change = clipboard.change
        XCTAssertEqual(clipboard.files.count, 1)
        XCTAssertEqual(folder.expect(id), folder.folder(for: id))
        try await folder.putOnPasteboard(id, count: 1)
        XCTAssertEqual(clipboard.change, change)
        // 没收完的半截不算数，也不放上去。
        let other = UUID()
        _ = try folder.expect(other).addFile(FileName.partial(of: "x"), .random(1))
        await assertFileProblem(.notFound) { try await folder.putOnPasteboard(other, count: 1) }
    }

    /// 还在剪贴板上就留着，换了内容再过一会儿才删：粘贴的一方可能还在读。
    func testFilesAreRemovedAWhileAfterTheClipboardMovesOn() async throws {
        let cache = makeFolder(), clipboard = makeClipboard()
        let folder = ClipboardFolder(root: cache, pasteboard: clipboard.name, timing: .init(check: .milliseconds(10), grace: .seconds(1))), id = UUID()
        _ = try folder.expect(id).addFile("a", .random(1))
        try await folder.putOnPasteboard(id, count: 1)
        try await Task.sleep(for: .milliseconds(1_200))
        XCTAssertEqual(try cache.names(), [id.uuidString])
        clipboard.copy("别的")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(try cache.names(), [id.uuidString], "可能还在读")
        try await eventually { try cache.names().isEmpty }
    }

    /// 打开应用时补删。只认自己起的名字，还在剪贴板上的不动。
    func testLeftoversAreRemovedButNothingElse() async throws {
        let cache = makeFolder(), clipboard = makeClipboard(), earlier = ClipboardFolder(root: cache, pasteboard: clipboard.name, timing: Self.timing), (pasted, old) = (UUID(), UUID())
        for id in [pasted, old] { _ = try earlier.expect(id).addFile("a", .random(1)) }
        try await earlier.putOnPasteboard(pasted, count: 1)
        let others = ["别的文件夹/a", UUID().uuidString.lowercased() + "/a", UUID().uuidString + " 2/a", UUID().uuidString]
        for other in others { _ = try cache.addFile(other, .random(1)) }

        let later = ClipboardFolder(root: cache, pasteboard: clipboard.name)
        later.removeLeftovers()
        ClipboardSync.queue(for: clipboard.name).sync {}
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(try cache.names().count, 6, "刚动过的可能正在传")
        later.removeLeftovers(untouchedFor: 0)
        try await eventually { try cache.names().count == 5 }
        XCTAssertFalse(try cache.names().contains(old.uuidString))
        XCTAssertEqual(clipboard.files.map { FileManager.default.fileExists(atPath: $0.path) }, [true])

        clipboard.copy("别的")
        later.removeLeftovers(untouchedFor: 0)
        try await eventually { try cache.names().count == 4 }
        XCTAssertEqual(Set(try cache.names()), Set(others.map { ($0 as NSString).pathComponents[0] }))
    }

    /// 放一批只有一个文件的进去，返回它在哪。
    private func addBatch(to folder: ClipboardFolder) throws -> URL {
        let id = UUID()
        _ = try folder.folder(for: id).addFile("a", .random(1))
        return folder.folder(for: id)
    }

    private func isThere(_ folder: URL) -> Bool { FileManager.default.fileExists(atPath: folder.path) }

    /// 正收着几个 GB 的照片就崩了，马上又打开。没有别人在读它们，不用等，打开就清；这一次打开以后才拖来的不动。
    func testPicturesACrashLeftBehindAreGoneAtLaunch() async throws {
        let clipboard = makeClipboard(), folder = ClipboardFolder(root: makeFolder().appending(path: "Clipboard"), pasteboard: clipboard.name, timing: Self.timing)
        let left = try (0..<3).map { _ in try addBatch(to: folder.forDraggedPictures) }, copied = try addBatch(to: folder)
        folder.removeLeftoversAtLaunch()
        let dragged = try addBatch(to: folder.forDraggedPictures)
        try await eventually { !left.contains(where: isThere) }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(isThere(dragged), "刚拖来的")
        XCTAssertTrue(isThere(copied), "刚粘贴过的，访达可能还在读")
    }

    /// 崩之前刚粘贴、刚拖出去的先留着，访达可能还在读。过一阵就清，不能等到下一次打开：应用一开就是几个星期。
    func testFilesACrashLeftBehindAreRemovedAWhileAfterLaunch() async throws {
        let clipboard = makeClipboard(), cache = makeFolder().appending(path: "Clipboard"), earlier = ClipboardFolder(root: cache, pasteboard: clipboard.name, timing: Self.timing), pasted = UUID()
        _ = try earlier.expect(pasted).addFile("a", .random(1))
        try await earlier.putOnPasteboard(pasted, count: 1)
        let folder = ClipboardFolder(root: cache, pasteboard: clipboard.name, timing: .init(check: .milliseconds(10), grace: .milliseconds(300))), left = try addBatch(to: folder)
        folder.removeLeftoversAtLaunch()
        let copied = try addBatch(to: folder)
        try await eventually { !isThere(left) }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(isThere(copied), "这一次打开以后才来的")
        XCTAssertTrue(isThere(folder.folder(for: pasted)), "还在剪贴板上，随时会粘贴")
    }

    func testOnlyFilesBroughtOverCountAsBroughtOver() throws {
        let cache = makeFolder(), folder = ClipboardFolder(root: cache, pasteboard: .init("peacedesk-test-\(UUID().uuidString)")), id = UUID(), picked = PickedFiles()
        let brought = try folder.folder(for: id).addFile("a", .random(1)), inner = try folder.folder(for: id).addFile("子/b", .random(1)), mine = try cache.addFile("c", .random(1))
        XCTAssertTrue(folder.contains(brought))
        for other in [inner, mine, URL(filePath: "/tmp/\(id.uuidString)/a"), URL(filePath: "/a")] { XCTAssertFalse(folder.contains(other), other.path) }
        XCTAssertNil(picked.copied(LocalFiles([brought]), besides: folder), "剪贴板管理器重写了一遍，那边本来就有")
        XCTAssertNotNil(picked.copied(LocalFiles([brought, mine]), besides: folder))
        XCTAssertNil(picked.copied(nil, besides: folder))
    }

    // MARK: 占位

    /// 取完之后就地换上真的地址：变化计数不变，别的程序看不出来。
    @MainActor func testReservedFilesAreFilledInPlace() throws {
        let clipboard = makeClipboard(), files = PasteboardFiles(clipboard.name), urls = ["/tmp/甲 1.txt", "/tmp/乙#.txt"].map { URL(filePath: $0) }
        files.reserve(2)
        let change = try XCTUnwrap(files.change)
        XCTAssertEqual(clipboard.change, change)
        XCTAssertTrue(files.fill(urls))
        XCTAssertEqual(clipboard.change, change)
        XCTAssertEqual(clipboard.files.map(\.path), urls.map(\.path))

        // 有一个没取成，个数对不上，只能重写。
        let other = PasteboardFiles(clipboard.name)
        other.reserve(3)
        XCTAssertTrue(other.fill(urls))
        XCTAssertEqual(clipboard.change, other.change)
        XCTAssertEqual(clipboard.files.map(\.path), urls.map(\.path))
    }

    /// 还没取完就去粘贴，等取完了给真的。
    @MainActor func testPastingEarlyWaitsForTheFiles() async throws {
        let clipboard = makeClipboard(), files = PasteboardFiles(clipboard.name), urls = ["/tmp/a", "/tmp/b"].map { URL(filePath: $0) }
        files.reserve(2)
        async let pasted = clipboard.pasteElsewhere()
        try await Task.sleep(for: .milliseconds(800))
        XCTAssertTrue(files.fill(urls))
        let read = try await pasted
        XCTAssertEqual(read.map(\.path), urls.map(\.path))
    }

    /// 一直没取完：几个文件合起来只等这么久，访达不会一直卡着。放弃时马上放手。
    @MainActor func testWhoeverPastesIsNeverKeptWaitingLong() async throws {
        let clipboard = makeClipboard(), files = PasteboardFiles(clipboard.name, patience: 0.3)
        files.reserve(10)
        var begun = ContinuousClock.now
        let late = try await clipboard.pasteElsewhere()
        XCTAssertEqual(late, [])
        XCTAssertLessThan(ContinuousClock.now - begun, .seconds(2.5))

        let stopped = PasteboardFiles(clipboard.name, patience: 20)
        stopped.reserve(3)
        begun = .now
        async let pasted = clipboard.pasteElsewhere()
        try await Task.sleep(for: .milliseconds(800))
        stopped.stop()
        let nothing = try await pasted
        XCTAssertEqual(nothing, [])
        XCTAssertLessThan(ContinuousClock.now - begun, .seconds(5))
        XCTAssertEqual(clipboard.types, [], "占着的位置清掉")
    }

    @MainActor func testSomethingNewerIsNeverReplaced() async throws {
        let clipboard = makeClipboard(), files = PasteboardFiles(clipboard.name)
        files.reserve(1)
        clipboard.copy("后来的")
        XCTAssertFalse(files.fill([URL(filePath: "/tmp/a")]))
        files.stop()
        XCTAssertEqual(clipboard.text, "后来的")

        // 已经放好的，应用退出时留着。
        let done = PasteboardFiles(clipboard.name)
        XCTAssertTrue(done.fill([URL(filePath: "/tmp/a")]))
        done.stop()
        XCTAssertEqual(clipboard.files.map(\.path), ["/tmp/a"])
    }

    /// 主线程放文件的同时，同步的一方在自己的队列上看，不能崩。
    @MainActor func testPlacingFilesWhileTheClipboardIsBeingReadIsSafe() async throws {
        let clipboard = makeClipboard(), isDone = Atomic(false)
        let reading = Task.detached { [clipboard] in
            while !isDone.load(ordering: .relaxed) { _ = (clipboard.types, clipboard.change) }
        }
        for round in 0..<300 {
            let files = PasteboardFiles(clipboard.name)
            if round % 2 == 0 { files.reserve(3) }
            XCTAssertTrue(files.fill((0..<3).map { URL(filePath: "/tmp/\($0)") }))
            if round % 20 == 0 { await Task.yield() }
        }
        isDone.store(true, ordering: .relaxed)
        await reading.value
        XCTAssertEqual(clipboard.files.count, 3)
    }

    private func makeFolder() -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "peacedesk-test-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }
}

/// 一块私有的剪贴板。看的时候和同步用同一条队列、同一套底层接口。
private final class PrivateClipboard: Sendable {
    let name = NSPasteboard.Name("peacedesk-test-\(UUID().uuidString)")

    private func use<Value>(_ body: () -> Value) -> Value { ClipboardSync.queue(for: name).sync(execute: body) }

    var files: [URL] { use { ClipboardReader(name).fileURLs } }
    var types: [NSPasteboard.PasteboardType] { use { ClipboardReader(name).types } }
    var text: String? { use { ClipboardReader(name).data(for: .text).map { String(decoding: $0, as: UTF8.self) } } }
    var change: Int { NSPasteboard.changeCount(of: name) }

    /// 在另一个程序里粘贴。还占着位置的，只有别的程序来要，系统才到主线程上叫；自己读的话，叫的是读的那个线程。
    func pasteElsewhere() async throws -> [URL] {
        let script = """
            ObjC.import('AppKit')
            function run(names) {
                const items = $.NSPasteboard.pasteboardWithName(names[0]).pasteboardItems, files = []
                for (let i = 0; i < items.count; i++) files.push(ObjC.unwrap(items.objectAtIndex(i).stringForType('public.file-url')) || '')
                return files.join('\\n')
            }
            """
        let process = Process(), output = Pipe()
        process.executableURL = URL(filePath: "/usr/bin/osascript")
        process.arguments = ["-l", "JavaScript", "-e", script, name.rawValue]
        process.standardOutput = output
        try process.run()
        let data = await withCheckedContinuation { done in DispatchQueue.global().async { done.resume(returning: output.fileHandleForReading.readDataToEndOfFile()) } }
        return String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).compactMap { URL(string: String($0)) }
    }

    func copy(_ text: String) {
        use {
            NSPasteboard.withExclusiveUse(of: name) {
                $0.clearContents()
                $0.setString(text, forType: .string)
            }
        }
    }

    func remove() {
        // 还盯着它等换内容的那一方先走开，不然释放以后又被它建出来一块。
        copy("")
        Thread.sleep(forTimeInterval: 0.05)
        use { NSPasteboard.withExclusiveUse(of: name) { $0.releaseGlobally() } }
    }
}

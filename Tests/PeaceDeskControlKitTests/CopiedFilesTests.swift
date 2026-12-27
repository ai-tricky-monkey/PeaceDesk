import AppKit
@testable import PeaceDeskControlKit
import PeaceDeskCore
@testable import PeaceDeskShare
import XCTest

/// 剪贴板带文件时，什么时候传、什么时候取、说什么话。传的那一步由测试扮演，剪贴板是私有的。
@MainActor final class CopiedFilesTests: XCTestCase {
    private var shown: [CopiedFilesStatus?] = [], notices: [String] = []

    /// 正在进行的一次传送，等测试说结果。
    @MainActor private final class Transfer {
        let folder: URL?
        let progress: @Sendable (TransferProgress) -> Void
        /// 取消了也先不返回，像读盘卡住时那样。
        let holdsCancellation: Bool
        private(set) var isCancelled = false
        private var answer: CheckedContinuation<TransferResult, Error>?

        init(folder: URL? = nil, holdsCancellation: Bool = false, progress: @escaping @Sendable (TransferProgress) -> Void) {
            (self.folder, self.holdsCancellation, self.progress) = (folder, holdsCancellation, progress)
        }

        func result() async throws -> TransferResult {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { answer = $0 }
            } onCancel: {
                Task { @MainActor in
                    self.isCancelled = true
                    if !self.holdsCancellation { self.finish(.failure(CancellationError())) }
                }
            }
        }

        func finish(_ result: Result<TransferResult, Error>) {
            answer?.resume(with: result)
            answer = nil
        }

        func finish(saving names: [String], skipping: [SkippedItem] = []) {
            finish(.success(TransferResult(saved: names.map { (folder ?? URL(filePath: "/")).appending(path: $0).path }, fileCount: names.count, byteCount: 5, skipped: skipping)))
        }
    }

    private func settle() async throws { try await Task.sleep(for: .milliseconds(30)) }

    // MARK: 从这台 Mac 带过去

    private var copy: (change: Int, status: LocalCopy.Status) = (1, .settled)
    private var sending: [Transfer] = [], pasted: [InputEvent] = [], holdsCancellation = false, gaveWay = 0
    private lazy var paste = makePaste()
    private func makePaste() -> PasteHold {
        PasteHold(newestCopy: { self.copy }, hurry: { self.sender.hurry() }, cancelFiles: { self.sender.stop() }, send: { self.pasted.append($0) },
                  report: { self.notices.append($0.notice) })
    }

    /// 每秒 1 MB。
    private lazy var sender = makeSender()
    private func makeSender() -> CopiedFilesSender {
        CopiedFilesSender(paste: paste, newestCopy: { self.copy }, seconds: { Double($0) / 1_000_000 }, send: { _, progress in
            let transfer = Transfer(holdsCancellation: self.holdsCancellation, progress: progress)
            self.sending.append(transfer)
            return try await transfer.result()
        }, arrived: { change in
            guard self.copy.change == change else { return }
            self.copy.status = .settled
            self.paste.refresh()
        }, show: { self.shown.append($0) }, notify: { self.notices.append($0) }, gaveWay: { self.gaveWay += 1 })
    }

    private func copyHere(_ bytes: Int64?, count: Int = 3) { copy = (copy.change + 1, .files(LocalFiles(urls: (0..<count).map { URL(filePath: "/tmp/\($0)") }, bytes: bytes))) }

    @discardableResult
    private func pressPaste() -> Bool {
        hold(0x37, isDown: true)
        return paste.holdsBack(KeySignal(kind: .press(isRepeat: false), code: 9, flags: .command, time: 0), .command)
    }

    private func hold(_ code: UInt16, isDown: Bool) { paste.noteSent(.key(code: code, isDown: isDown, isRepeat: false, flags: [])) }

    private func progress(_ done: Int64, of total: Int64) -> TransferProgress { TransferProgress(completedBytes: done, totalBytes: total) }

    /// 三秒里传得完的，一开始用那台 Mac 就传，不声张；大的、不知道多大的等按了 ⌘V。
    func testSmallCopiesGoAheadOfThePaste() async throws {
        for (bytes, goesAhead) in [(3_000_000, true), (3_000_001, false), (nil, false)] as [(Int64?, Bool)] {
            copyHere(bytes)
            sender.refresh()
            sender.refresh()
            try await settle()
            XCTAssertEqual(sending.count, goesAhead ? 1 : 0, "\(String(describing: bytes))")
            sending.first?.progress(progress(1, of: 2))
            try await settle()
            sending.first?.finish(saving: ["0"])
            try await settle()
            sending = []
        }
        XCTAssertEqual(shown, [])
        XCTAssertEqual(notices, [])
        copyHere(1)
        sender.refresh()
        try await settle()
        sending[0].finish(saving: ["0"])
        try await settle()
        XCTAssertFalse(pressPaste(), "已经到了，不用等")
    }

    /// 按了 ⌘V 才开始传大的：说着进度，到了自动粘贴。
    func testPastingSendsTheFilesAndThenPastes() async throws {
        copyHere(1 << 30)
        XCTAssertTrue(pressPaste())
        try await settle()
        XCTAssertEqual(sending.count, 1)
        sending[0].progress(progress(1, of: 4))
        try await settle()
        XCTAssertEqual(shown, [.sending(count: 3, progress: 0, pastes: true), .sending(count: 3, progress: 0.25, pastes: true)])
        XCTAssertEqual(pasted, [])
        XCTAssertTrue(pressPaste())
        XCTAssertEqual(sending.count, 1, "还是那一次")
        sending[0].finish(saving: ["0"])
        try await settle()
        XCTAssertEqual(pasted.count, 2)
        XCTAssertEqual(shown.last, .some(nil))
        XCTAssertEqual(notices, [])
    }

    /// 传的时候人又去做别的了：接着传，好了说一声，不自己粘贴。
    func testAnInterruptedPasteIsOfferedAgain() async throws {
        copyHere(1 << 30)
        XCTAssertTrue(pressPaste())
        try await settle()
        hold(0x24, isDown: true)
        sending[0].progress(progress(1, of: 2))
        try await settle()
        XCTAssertEqual(shown.last, .sending(count: 3, progress: 0.5, pastes: false))
        sending[0].finish(saving: ["0"])
        try await settle()
        XCTAssertEqual(notices, ["文件传好了，再按一次 ⌘V"])
        XCTAssertEqual(pasted, [])
        XCTAssertFalse(pressPaste())
    }

    func testEscapeStopsTheTransfer() async throws {
        copyHere(1 << 30)
        XCTAssertTrue(pressPaste())
        try await settle()
        XCTAssertTrue(paste.holdsBack(KeySignal(kind: .press(isRepeat: false), code: 0x35, flags: [], time: 0), []))
        try await settle()
        XCTAssertTrue(sending[0].isCancelled)
        XCTAssertEqual(shown.last, .some(nil))
        XCTAssertEqual(notices, [], "自己取消的不用说")
        XCTAssertTrue(pressPaste(), "再按就再传一次")
        try await settle()
        XCTAssertEqual(sending.count, 2)
        // 这台 Mac 上又复制了别的，那边也不用再收。
        copy = (copy.change + 1, .settled)
        sender.refresh()
        try await settle()
        XCTAssertTrue(sending[1].isCancelled)
    }

    /// 没传成：那次 ⌘V 不能照发，粘出来的是旧内容。没有人在等的时候不提，等按了再传一次。
    func testAFailedTransferNeverPastesWhatWasThereBefore() async throws {
        copyHere(5)
        sender.refresh()
        try await settle()
        sending[0].finish(.failure(FileProblem(.noSpace)))
        try await settle()
        XCTAssertEqual(notices, [])
        XCTAssertTrue(pressPaste())
        try await settle()
        sending[1].finish(.failure(FileProblem(.noSpace)))
        try await settle()
        XCTAssertEqual(notices, ["文件没有传到那台 Mac：磁盘空间不足"])
        XCTAssertFalse(paste.isHeld)

        // 一个都没传成，和有几个没传成。
        XCTAssertTrue(pressPaste())
        try await settle()
        sending[2].finish(saving: [], skipping: [SkippedItem(path: "/tmp/0", reason: FileProblem(.symbolicLink))])
        try await settle()
        XCTAssertEqual(notices.last, "文件没有传到那台 Mac：符号链接不传")
        XCTAssertEqual(pasted, [])
        XCTAssertTrue(pressPaste())
        try await settle()
        sending[3].finish(saving: ["1"], skipping: [SkippedItem(path: "/tmp/0", reason: FileProblem(.symbolicLink))])
        try await settle()
        XCTAssertEqual(notices.last, "有 1 个文件没有传到那台 Mac：符号链接不传")
        XCTAssertEqual(pasted.count, 2)
    }

    /// 传的时候那台 Mac 上又复制了别的：它更新，不盖掉，也不替人粘贴，说清楚。再按就粘贴那边的。
    func testSomethingNewerThereIsNotPastedByItself() async throws {
        copyHere(1 << 30)
        XCTAssertTrue(pressPaste())
        try await settle()
        sending[0].finish(.failure(FileProblem(.clipboardChanged)))
        try await settle()
        XCTAssertEqual(notices, ["文件没有传到那台 Mac：那台 Mac 上又复制了别的"])
        XCTAssertEqual(pasted, [])
        XCTAssertFalse(pressPaste())
    }

    /// 正等着的大文件，因为又复制了别的停下：要说一声，不然人回来还以为传好了，再按 ⌘V 出来的是别的。没有人在等的不提。
    func testStoppingFilesTheUserWaitsForIsSaid() async throws {
        for (newer, isAwaited) in [(.pending, true), (.settled, true), (.settled, false)] as [(LocalCopy.Status, Bool)] {
            (sending, gaveWay) = ([], 0)
            copyHere(isAwaited ? 1 << 30 : 5)
            if isAwaited { XCTAssertTrue(pressPaste()) } else { sender.refresh() }
            try await settle()
            // 人离开了画面，在别处复制了一句话。
            paste.giveUp(nil)
            copy = (copy.change + 1, newer)
            sender.refresh()
            try await settle()
            XCTAssertTrue(sending[0].isCancelled)
            XCTAssertEqual(gaveWay, isAwaited ? 1 : 0)
        }
        // 自己取消的，和传完了以后又复制的，都不用说。
        copyHere(1 << 30)
        XCTAssertTrue(pressPaste())
        XCTAssertTrue(paste.holdsBack(KeySignal(kind: .press(isRepeat: false), code: 0x35, flags: [], time: 0), []))
        copyHere(1 << 30)
        XCTAssertTrue(pressPaste())
        try await settle()
        sending.last?.finish(saving: ["0"])
        try await settle()
        copy = (copy.change + 1, .pending)
        sender.refresh()
        XCTAssertEqual(gaveWay, 0)
        XCTAssertEqual(notices, [])
    }

    /// 读外接盘卡住时，取消要等它返回才算数。这时又按了一次 ⌘V，上一次迟到的结果不能算到这一次头上。
    func testALateEndOfACancelledTransferIsNotTakenForTheNextOne() async throws {
        holdsCancellation = true
        copyHere(1 << 30)
        XCTAssertTrue(pressPaste())
        try await settle()
        XCTAssertTrue(paste.holdsBack(KeySignal(kind: .press(isRepeat: false), code: 0x35, flags: [], time: 0), []))
        XCTAssertTrue(pressPaste())
        try await settle()
        XCTAssertEqual(sending.count, 2)
        sending[0].progress(progress(3, of: 4))
        sending[0].finish(.failure(CancellationError()))
        try await settle()
        XCTAssertEqual(notices, [])
        XCTAssertTrue(paste.isHeld)
        XCTAssertEqual(shown.last, .sending(count: 3, progress: 0, pastes: true))
        sending[1].finish(saving: ["0"])
        try await settle()
        XCTAssertEqual(pasted.count, 2)
        XCTAssertEqual(notices, [])
    }

    // MARK: 从那台 Mac 取过来

    private let clipboard = TestClipboard()
    private let cache = FileManager.default.temporaryDirectory.appending(path: "peacedesk-test-\(UUID().uuidString)")
    private var fetching: [Transfer] = []
    private lazy var folder = ClipboardFolder(root: cache, pasteboard: clipboard.name, timing: .init(check: .milliseconds(10)))
    private lazy var fetcher = makeFetcher()
    private func makeFetcher() -> CopiedFilesFetcher {
        CopiedFilesFetcher(pasteboard: clipboard.name, folder: folder, seconds: { Double($0) / 1_000_000 }, fetch: { _, folder, progress in
            let transfer = Transfer(folder: folder, progress: progress)
            self.fetching.append(transfer)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            return try await transfer.result()
        }, show: { self.shown.append($0) }, notify: { self.notices.append($0) })
    }

    override func tearDown() async throws {
        clipboard.text = nil
        try await settle()
        clipboard.remove()
        try? FileManager.default.removeItem(at: cache)
    }

    private var change: Int { NSPasteboard.changeCount(of: clipboard.name) }
    private func placed() async -> [String] {
        await withCheckedContinuation { [name = clipboard.name] done in DispatchQueue.global().async { done.resume(returning: ClipboardReader(name).fileURLs.map(\.lastPathComponent)) } }
    }

    private func copyThere(_ bytes: Int64?, count: Int = 2) -> FileCopy {
        let copy = FileCopy(id: UUID(), count: count, bytes: bytes)
        fetcher.remember(copy)
        return copy
    }

    /// 在那边复制，多半只在那边用：离开之前不取，也不提。
    func testNothingIsFetchedUntilTheUserLeaves() async throws {
        _ = copyThere(5)
        try await settle()
        XCTAssertEqual(fetching.count, 0)
        fetcher.start()
        try await settle()
        XCTAssertEqual(fetching.count, 1)
        fetcher.start()
        try await settle()
        XCTAssertEqual(fetching.count, 1, "只取一次")
        XCTAssertEqual(notices, [])
    }

    /// 几秒就能取完的：先占好位置，取完就地换成真的，不用说话。
    func testQuickFilesArePlacedAtOnce() async throws {
        clipboard.text = "原来的"
        let copy = copyThere(3_000_000), before = change
        fetcher.start()
        let reserved = change
        XCTAssertNotEqual(reserved, before)
        try await settle()
        fetching[0].progress(progress(1, of: 2))
        fetching[0].finish(saving: ["a", "b"])
        try await settle()
        XCTAssertEqual(change, reserved)
        let names = await placed()
        XCTAssertEqual(names, ["a", "b"])
        XCTAssertEqual(fetching[0].folder, folder.folder(for: copy.id))
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.folder(for: copy.id).path))
        XCTAssertEqual(shown, [nil])
        XCTAssertEqual(notices, [])
    }

    /// 几十秒的、个数太多的不占位置：取的时候原来的还能粘贴，取完了再放上去，说一声。
    func testSlowerFilesArePlacedOnceTheyAreHere() async throws {
        for (bytes, count) in [(3_000_001, 2), (30_000_000, 2), (5, 21)] as [(Int64, Int)] {
            clipboard.text = "原来的"
            (shown, notices, fetching) = ([], [], [])
            _ = copyThere(bytes, count: count)
            fetcher.start()
            try await settle()
            XCTAssertEqual(clipboard.text, "原来的")
            fetching[0].progress(progress(1, of: 2))
            try await settle()
            XCTAssertEqual(shown, [.fetching(count: count, progress: 0.5)])
            fetching[0].finish(saving: ["a"])
            try await settle()
            let names = await placed()
            XCTAssertEqual(names, ["a"])
            XCTAssertEqual(shown.last, .some(nil))
            XCTAssertEqual(notices, ["那台 Mac 上复制的文件取过来了，可以粘贴了"])
        }
    }

    /// 取的时候在这台 Mac 上又复制了别的，那个更新。
    func testSomethingNewerHereIsKept() async throws {
        for bytes in [5, 30_000_000] as [Int64] {
            clipboard.text = "原来的"
            fetching = []
            let copy = copyThere(bytes)
            fetcher.start()
            try await settle()
            clipboard.text = "后来的"
            fetching[0].finish(saving: ["a", "b"])
            try await settle()
            XCTAssertEqual(clipboard.text, "后来的")
            XCTAssertFalse(FileManager.default.fileExists(atPath: folder.folder(for: copy.id).path), "用不上的不留着")
        }
        XCTAssertEqual(notices, [])
        // 离开之前就复制了别的，不用去取。
        _ = copyThere(5)
        clipboard.text = "更后来的"
        fetching = []
        fetcher.start()
        try await settle()
        XCTAssertEqual(fetching.count, 0)
    }

    /// 又大又久的、不知道多大的由人来点。
    func testLargeFilesWaitToBeAskedFor() async throws {
        for bytes in [30_000_001, nil] as [Int64?] {
            shown = []
            let copy = copyThere(bytes)
            fetcher.start()
            XCTAssertEqual(shown, [.notFetched(copy)])
            XCTAssertEqual(fetcher.takeWaiting(), copy)
            XCTAssertEqual(shown.last, .some(nil))
            XCTAssertNil(fetcher.takeWaiting())
        }
        try await settle()
        XCTAssertEqual(fetching.count, 0)

        // 再快也不自动取超过 1 GB 的。
        let fast = CopiedFilesFetcher(pasteboard: clipboard.name, folder: folder, seconds: { _ in 0 }, fetch: { _, _, _ in throw CancellationError() }, show: { self.shown.append($0) }, notify: { _ in })
        let copy = FileCopy(id: UUID(), count: 1, bytes: 1 << 30 + 1)
        fast.remember(copy)
        fast.start()
        XCTAssertEqual(shown.last, .notFetched(copy))
    }

    /// 那台 Mac 上又复制了别的，或者窗口关了：正在取的停下，占着的位置清掉，不然粘贴的一方要白等。
    func testForgettingStopsTheFetch() async throws {
        let copy = copyThere(5)
        fetcher.start()
        try await settle()
        fetcher.forget()
        try await settle()
        XCTAssertTrue(fetching[0].isCancelled)
        let names = await placed()
        XCTAssertEqual(names, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.folder(for: copy.id).path))
        XCTAssertEqual(notices, [])
    }

    func testAFailedFetchIsExplainedAndLeavesNothingBehind() async throws {
        let copy = copyThere(5)
        fetcher.start()
        try await settle()
        fetching[0].finish(.failure(FileProblem(.noAnswer)))
        try await settle()
        XCTAssertEqual(notices, ["那台 Mac 上复制的文件没取过来：\(FileProblem(.noAnswer).localizedDescription)"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.folder(for: copy.id).path))
        let names = await placed()
        XCTAssertEqual(names, [])

        _ = copyThere(5)
        fetcher.start()
        try await settle()
        fetching[1].finish(saving: ["a"], skipping: [SkippedItem(path: "b", reason: FileProblem(.symbolicLink))])
        try await settle()
        XCTAssertEqual(notices.last, "那台 Mac 上复制的文件有 1 个没取过来：符号链接不传。其余的可以粘贴了")
        let rest = await placed()
        XCTAssertEqual(rest, ["a"])
    }

    // MARK: 送到过哪一份

    /// 退出应用也还记得。这台 Mac 重启以后计数从头数，以前记的不能算，不然新复制的会当成送到过。
    func testDeliveredCopiesDoNotOutliveARestart() {
        var stored: [String: Any] = [:]
        func copies(boot: String) -> DeliveredCopies { DeliveredCopies(boot: boot, read: { stored }, write: { stored = $0 }) }
        copies(boot: "昨天").save(7, .sample(1))
        XCTAssertEqual(copies(boot: "昨天").last(.sample(1)), 7)
        XCTAssertNil(copies(boot: "昨天").last(.sample(2)), "没送到过那一台")
        XCTAssertNil(copies(boot: "今天").last(.sample(1)))
        copies(boot: "昨天").save(nil, .sample(1))
        XCTAssertNil(copies(boot: "昨天").last(.sample(1)))
    }

    // MARK: 估要多久

    func testSpeedIsRememberedPerNetwork() {
        var speed = RecentSpeed()
        XCTAssertEqual(speed.seconds(for: 60_000_000, over: .localNetwork, limit: nil), 2)
        XCTAssertEqual(speed.seconds(for: 2_000_000, over: .privateNetwork, limit: nil), 2)
        XCTAssertEqual(speed.seconds(for: 2_000_000, over: nil, limit: nil), 2, "不知道走哪条路，按慢的算")
        speed.record(1_000, in: .seconds(1), over: .localNetwork, limit: nil)
        XCTAssertEqual(speed.seconds(for: 60_000_000, over: .localNetwork, limit: nil), 2, "太小的看不出速度")
        speed.record(100_000_000, in: .seconds(1), over: .localNetwork, limit: nil)
        XCTAssertEqual(speed.seconds(for: 200_000_000, over: .localNetwork, limit: nil), 2)
        XCTAssertEqual(speed.seconds(for: 2_000_000, over: .privateNetwork, limit: nil), 2)
    }

    /// 给画面让路时只是起步慢，一秒秒加上去。把起步当成一直这么慢，局域网里几十 MB 的也要多算一倍。
    func testMakingRoomForThePictureOnlySlowsTheStart() {
        let start = FileSpeedWhileWatching.Ramp.sameNetwork.start, careful = FileSpeedWhileWatching.Ramp.careful.start, slow = 200_000
        var speed = RecentSpeed()
        XCTAssertEqual(speed.seconds(for: 40_000_000, over: .localNetwork, limit: start), 2.5, accuracy: 0.1)
        XCTAssertEqual(speed.seconds(for: 416_000_000, over: .localNetwork, limit: start), 15, accuracy: 0.1, "两秒以后就是 30 MB/s")
        XCTAssertEqual(speed.seconds(for: 40_000_000, over: .localNetwork, limit: careful), 10.7, accuracy: 0.1, "碰到过头，每秒只加四分之一")
        XCTAssertEqual(speed.seconds(for: 5_000_000, over: .privateNetwork, limit: careful), 5, "本来就不比起步快")
        XCTAssertEqual(speed.seconds(for: 2_000_000, over: .localNetwork, limit: slow), 10, "线路刚堵过，加不上去")

        var wide = RecentSpeed()
        wide.record(100_000_000, in: .seconds(5), over: .privateNetwork, limit: nil)
        XCTAssertEqual(wide.seconds(for: 40_000_000, over: .privateNetwork, limit: start), 3.6, accuracy: 0.1, "私有网络一直是每秒加四分之一")

        // 被限速压着的那几次，看不出线路有多快。
        speed.record(3_000_000, in: .seconds(0.5), over: .localNetwork, limit: start)
        XCTAssertEqual(speed.seconds(for: 60_000_000, over: .localNetwork, limit: nil), 2)
        // 比限速还慢得多，慢的就是线路。
        speed.record(3_000_000, in: .seconds(15), over: .localNetwork, limit: start)
        XCTAssertEqual(speed.seconds(for: 2_000_000, over: .localNetwork, limit: nil), 10)
    }
}

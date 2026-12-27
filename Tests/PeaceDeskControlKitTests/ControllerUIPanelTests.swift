import AppKit
import PeaceDeskCore
import PeaceDeskLink
import PeaceDeskShare
import SwiftUI
import Synchronization
import XCTest
@testable import PeaceDeskControlKit

/// 文件面板。
@MainActor final class ControllerUIPanelTests: XCTestCase {
    private let did = Recorder<SessionAction>()
    private let didFiles = Recorder<FileAction>()
    private lazy var model = {
        let model = RemoteSessionModel(id: .sample(1), hostName: "书房的 Mac mini") { [did] in did.record($0) }
        model.phase = .connected
        model.abilities = [.revealsFiles, .storesIntoChosenFolder]
        model.files.perform = { [didFiles] in didFiles.record($0) }
        return model
    }()

    // MARK: 文件：浏览

    private typealias Item = FilePanelModel.Item
    private typealias Transfer = FilePanelModel.Transfer

    private func item(_ name: String, isFolder: Bool = false, bytes: Int64 = 1_200_000) -> Item {
        Item(id: "/Users/demo/Documents/\(name)", name: name, isFolder: isFolder, bytes: bytes, modifiedAt: .now)
    }

    private func showFiles(height: CGFloat = 640) -> Offscreen {
        let screen = Offscreen(FilePanel(model: model), width: 320, height: height)
        // 排序在后台做。
        XCTAssertTrue(screen.wait(upTo: 10) { screen.find(NSTableView.self)?.numberOfRows == min(model.files.items.count, 5_000) })
        return screen
    }

    private func openDocuments() {
        model.files.path = "/Users/demo/Documents"
        model.files.parent = "/Users/demo"
        model.files.roots = ["/Users/demo", "/Volumes"]
        model.files.items = [item("报告 10.pdf"), item("照片", isFolder: true), item("报告 2.pdf"), item("合同", isFolder: true)]
    }

    func testFoldersComeFirstInNaturalOrder() {
        openDocuments()
        let screen = showFiles(), heights = ["合同", "照片", "报告 2.pdf", "报告 10.pdf"].compactMap { name in screen.elements.first { $0.label == name || $0.value == name }?.frame.midY }
        XCTAssertEqual(heights.count, 4)
        XCTAssertEqual(heights, heights.sorted(by: >))
        XCTAssertTrue(screen.says("1.2 MB"))
    }

    /// 放得下时靠左，放不下时露出最后一级。
    func testThePathStartsAtTheLeftAndEndsInView() throws {
        openDocuments()
        let screen = showFiles()
        func button(_ name: String) throws -> NSRect { try XCTUnwrap(screen.buttons.first { $0.label == name }).frame }
        XCTAssertLessThan(try button("主目录").minX - button("上级文件夹").maxX, 10)
        model.files.path = "/Users/demo/Documents/" + (1...12).map { "第 \($0) 层文件夹" }.joined(separator: "/")
        screen.settle()
        XCTAssertLessThanOrEqual(try button("第 12 层文件夹").maxX, try button("外接盘").minX)
        XCTAssertLessThan(try button("主目录").minX, 0)
    }

    /// 接着鼠标时系统会一直显示滚动条。这里只有一行高，滚动条会把文字顶上去，贴住上面的按钮。
    func testALongPathStaysOnItsLine() throws {
        openDocuments()
        let screen = showFiles()
        func height(of name: String) throws -> CGFloat { try XCTUnwrap(screen.buttons.last { $0.label == name }).frame.midY }
        let short = try height(of: "文稿")
        model.files.path = "/Users/demo/Documents/" + (1...12).map { "第 \($0) 层文件夹" }.joined(separator: "/")
        screen.settle()
        XCTAssertEqual(try height(of: "第 12 层文件夹"), short, accuracy: 1)
    }

    func testEveryLevelOfThePathCanBeOpened() throws {
        openDocuments()
        let screen = showFiles()
        for name in ["文稿", "上级文件夹", "主目录", "外接盘", "刷新"] { screen.press(name) }
        XCTAssertEqual(didFiles.take(), [.open(path: "/Users/demo/Documents"), .open(path: "/Users/demo"), .open(path: "/Users/demo"), .open(path: "/Volumes"),
                                         .open(path: "/Users/demo/Documents")])
        XCTAssertEqual(screen.buttonNames.filter { $0 == "主目录" }.count, 1, "路径里有了，就不再放一个小房子")
        // 去了外接盘，要有路回来。
        model.files.path = "/Volumes/备份"
        screen.settle()
        screen.press("主目录")
        XCTAssertEqual(didFiles.take(), [.open(path: "/Users/demo")])
    }

    /// 那台 Mac 只让看它报来的几个位置，再往上的不画出来：点了只会报错。
    func testThePathStartsAtAPlaceThatMayBeOpened() {
        func levels(_ path: String, _ roots: [String] = ["/Users/demo", "/Volumes"]) -> [String] { FilePanel.levels(of: path, from: roots).map { "\($0.name) \($0.path)" } }
        XCTAssertEqual(levels("/Users/demo"), ["主目录 /Users/demo"])
        XCTAssertEqual(levels("/Users/demo/Documents/合同"), ["主目录 /Users/demo", "文稿 /Users/demo/Documents", "合同 /Users/demo/Documents/合同"])
        XCTAssertEqual(levels("/Users/demo/工作/Documents").last, "Documents /Users/demo/工作/Documents", "人自己起的名字不改")
        XCTAssertEqual(levels("/Volumes/备份/照片"), ["外接盘 /Volumes", "备份 /Volumes/备份", "照片 /Volumes/备份/照片"])
        XCTAssertEqual(levels("//Volumes///备份/", ["/"]), ["主目录 /", "Volumes /Volumes", "备份 /Volumes/备份"])
        XCTAssertEqual(levels("/Volumes/备份/工作/合同", ["/Users/demo", "/Volumes", "/Volumes/备份/工作"]), ["工作 /Volumes/备份/工作", "合同 /Volumes/备份/工作/合同"], "取最近的那个")
        XCTAssertEqual(levels("/Users/demo2/合同"), ["合同 /Users/demo2/合同"], "只是名字开头一样，不算在里面")
        XCTAssertEqual(levels(""), [])
        XCTAssertLessThan(levels(String(repeating: "/a", count: 100_000), ["/"]).count, 100)
        XCTAssertLessThan(levels(String(repeating: "/a", count: 100_000), []).count, 100)
    }

    func testChosenItemsAreFetched() throws {
        openDocuments()
        let screen = showFiles()
        XCTAssertEqual(screen.buttons.first { $0.label == "取回" }?.isEnabled, false, "没选东西时点不了")
        let table = try XCTUnwrap(screen.find(NSTableView.self))
        table.selectRowIndexes([0, 2], byExtendingSelection: false)
        screen.settle()
        screen.press("取回")
        XCTAssertEqual(didFiles.take(), [.fetch(["/Users/demo/Documents/合同", "/Users/demo/Documents/报告 2.pdf"])])
        // 换了文件夹，上一个文件夹里选的不能跟过来。
        model.files.path = "/Users/demo"
        model.files.items = [item("下载", isFolder: true)]
        XCTAssertTrue(screen.wait { screen.buttons.first { $0.label == "取回" }?.isEnabled == false })
    }

    /// 选着的文件在那台 Mac 上被删了，刷新后不能还算选着。
    func testAVanishedItemIsNoLongerChosen() throws {
        openDocuments()
        let screen = showFiles(), table = try XCTUnwrap(screen.find(NSTableView.self))
        table.selectRowIndexes([1, 2], byExtendingSelection: false)
        screen.settle()
        model.files.items.removeAll { $0.name == "照片" }
        XCTAssertTrue(screen.wait { table.selectedRowIndexes == [1] }, "\(table.selectedRowIndexes)")
        screen.press("取回")
        XCTAssertEqual(didFiles.take(), [.fetch(["/Users/demo/Documents/报告 2.pdf"])])
    }

    /// 两个名字的写法不同、读起来一样时，系统当成同一个。对方也可能故意报重复的。
    func testTheSameNameTwiceDoesNotBreakTheList() throws {
        openDocuments()
        let screen = showFiles(), table = try XCTUnwrap(screen.find(NSTableView.self))
        model.files.items = [item("e\u{0301}.txt"), item("\u{00E9}.txt"), item("é.txt"), item("甲", isFolder: true), item("甲", isFolder: true)]
        screen.wait(upTo: 0.2)
        table.selectAll(nil)
        screen.settle()
        model.files.items = [item("甲", isFolder: true), item("甲", isFolder: true), item("乙"), item("乙")] + model.files.items
        XCTAssertTrue(screen.wait { screen.says("乙") })
    }

    func testDoubleClickOpensAFolderAndFetchesAFile() async {
        openDocuments()
        let items = await FilePanel.listed(model.files.items, home: "/Users/demo")
        XCTAssertEqual(FilePanel.action(for: [items[0].id], in: items), .open(path: items[0].id))
        XCTAssertEqual(FilePanel.action(for: [items[2].id], in: items), .fetch([items[2].id]))
        XCTAssertEqual(FilePanel.action(for: [items[1].id, items[0].id], in: items), .fetch([items[0].id, items[1].id]), "选了好几个文件夹时没法都打开")
        XCTAssertNil(FilePanel.action(for: [], in: items))
        XCTAssertNil(FilePanel.action(for: ["/没有的"], in: items))
    }

    func testEmptyLoadingAndFailedFolders() {
        model.files.path = "/Users/demo/空"
        let screen = showFiles()
        XCTAssertTrue(screen.says("空文件夹"))
        model.files.isLoading = true
        screen.settle()
        XCTAssertFalse(screen.says("空文件夹"))
        model.files.isLoading = false
        model.files.problem = "没有权限看「空」里的内容"
        screen.settle()
        XCTAssertTrue(screen.says("没有权限看"))
        screen.press("重试")
        XCTAssertEqual(didFiles.take(), [.open(path: "/Users/demo/空")])
    }

    func testBrowsingWaitsForTheConnection() {
        openDocuments()
        let screen = showFiles()
        model.phase = .reconnecting(since: .now)
        screen.settle()
        for name in ["上级文件夹", "主目录", "刷新", "取回"] { XCTAssertEqual(screen.buttons.first { $0.label == name }?.isEnabled, false, name) }
        XCTAssertTrue(screen.says("连上后"))
        XCTAssertNil(promise(at: 0, in: screen), "松了手却一直不来，不如拖不动")
    }

    /// 只改主目录下的那几个，而且只改显示：要打开、要取回的还是磁盘上的名字。
    func testStandardFoldersShowTheNamesFinderShows() throws {
        (model.files.path, model.files.roots) = ("/Users/demo", ["/Users/demo", "/Volumes"])
        model.files.items = ["Downloads", "Documents", "Desktop", "Documents 旧", "code"].map { Item(id: "/Users/demo/\($0)", name: $0, isFolder: true, bytes: 0, modifiedAt: .now) }
        let screen = showFiles()
        for name in ["下载", "文稿", "桌面", "Documents 旧", "code"] { XCTAssertTrue(screen.texts.contains(name), "\(name) 不在 \(screen.texts)") }
        XCTAssertFalse(screen.texts.contains("Documents"))
        XCTAssertEqual(screen.elements.first { $0.value == "文稿" }?.help, "Documents", "悬停看得到真正的名字")
        // 按看到的名字排，不然找不着。
        let rows = screen.elements.filter { ["下载", "文稿", "桌面"].contains($0.value) }.sorted { $0.frame.midY > $1.frame.midY }.map(\.value)
        XCTAssertEqual(rows, rows.sorted { $0.localizedStandardCompare($1) == .orderedAscending })
        let table = try XCTUnwrap(screen.find(NSTableView.self))
        table.selectAll(nil)
        screen.settle()
        screen.press("取回")
        XCTAssertEqual(didFiles.take().count, 1)

        // 别处的「Documents」是人自己起的名字。
        model.files.path = "/Users/demo/工作"
        model.files.items = [Item(id: "/Users/demo/工作/Documents", name: "Documents", isFolder: true, bytes: 0, modifiedAt: .now)]
        XCTAssertTrue(screen.wait { screen.texts.contains("Documents") }, "\(screen.texts)")
    }

    // MARK: 文件：拖出去

    private func promise(at row: Int, in screen: Offscreen) -> NSFilePromiseProvider? {
        guard let table = screen.find(NSTableView.self) else { return nil }
        return table.dataSource?.tableView?(table, pasteboardWriterForRow: row) as? NSFilePromiseProvider
    }

    /// 访达来要这一项，说好了放在哪。返回给访达的答复。
    private func write(_ promise: NSFilePromiseProvider, to destination: URL) -> (any Error)? {
        let isAnswered = expectation(description: "答复"), answer = Mutex<(any Error)?>(nil)
        promise.delegate?.filePromiseProvider(promise, writePromiseTo: destination) { problem in
            answer.withLock { $0 = problem }
            isAnswered.fulfill()
        }
        wait(for: [isAnswered], timeout: 10)
        return answer.withLock { $0 }
    }

    func testChosenItemsCanBeDraggedOut() throws {
        openDocuments()
        model.files.items.append(item("没有扩展名"))
        let asked = Recorder<String>()
        model.files.deliver = { path, destination in asked.record("\(path) → \(destination.path)") }
        var screen = Optional(showFiles())
        XCTAssertEqual(screen?.find(NSTableView.self)?.allowsMultipleSelection, true, "选几个就能一起拖几个")
        let promises = try (0..<5).map { try XCTUnwrap(promise(at: $0, in: XCTUnwrap(screen))) }
        XCTAssertEqual(promises.map(\.fileType), ["public.folder", "public.folder", "com.adobe.pdf", "com.adobe.pdf", "public.data"])
        XCTAssertEqual(promises.prefix(3).map { $0.delegate?.filePromiseProvider($0, fileNameForType: $0.fileType) }, ["合同", "照片", "报告 2.pdf"])
        // 系统来要的时候，面板可能已经关了。
        screen = nil
        XCTAssertNil(write(promises[0], to: URL(filePath: "/tmp/桌面/合同 2")))
        XCTAssertEqual(asked.take(), ["/Users/demo/Documents/合同 → /tmp/桌面/合同 2"], "位置和名字都照系统给的")
    }

    func testAFailedPromiseTellsFinderWhy() throws {
        openDocuments()
        model.files.deliver = { _, _ in throw CancellationError() }
        let cancelled = write(try XCTUnwrap(promise(at: 0, in: showFiles())), to: URL(filePath: "/tmp/a"))
        XCTAssertEqual((cancelled as? CocoaError)?.code, .userCancelled, "人自己取消的，访达不能再弹一次提示")
        model.files.deliver = { _, _ in throw FileProblem(.noSpace) }
        let failed = write(try XCTUnwrap(promise(at: 0, in: showFiles())), to: URL(filePath: "/tmp/a"))
        XCTAssertEqual(failed as? FileProblem, FileProblem(.noSpace))
    }

    /// 名字来自那台 Mac。带斜杠的能写到别处去，所以拖不动。
    func testUnsafeNamesCannotBeDragged() {
        model.files.path = "/坏"
        model.files.items = ["../../.zshrc", "a/b", "..", "", "好.txt"].enumerated().map { Item(id: "/坏/\($0.offset)", name: $0.element, isFolder: false, bytes: 1, modifiedAt: .now) }
        let screen = showFiles()
        XCTAssertEqual((0..<5).filter { promise(at: $0, in: screen) != nil }.count, 1)
    }

    /// 表格自己拖出来的东西，不能又拖回画面或面板上变成发送。
    func testDraggingOutOnlyCopiesToOtherApps() throws {
        openDocuments()
        let table = try XCTUnwrap(showFiles().find(NSTableView.self)), session = NSDraggingSession()
        XCTAssertEqual(table.draggingSession(session, sourceOperationMaskFor: .outsideApplication), .copy)
        XCTAssertEqual(table.draggingSession(session, sourceOperationMaskFor: .withinApplication), [])
    }

    // MARK: 文件：拖进来

    /// 停在面板上时，看得出松手会存到哪。
    func testThePanelSaysWhereADropWillGo() {
        openDocuments()
        let screen = showFiles()
        XCTAssertFalse(screen.says("松手"))
        model.files.isReceivingDrop = true
        XCTAssertTrue(screen.wait { screen.says("松手就存到「文稿」") }, "\(screen.texts)")
        model.files.isReceivingDrop = false
        XCTAssertTrue(screen.wait { !screen.says("松手") })
    }

    /// 目录内容来自对方：十万个条目、带换行和方向字符的名字都不能弄坏界面。
    func testHugeAndHostileFoldersStayUsable() {
        model.files.path = "/大"
        model.files.items = (0..<100_000).map { Item(id: "/大/\($0)", name: "坏名字\u{202E}gpj.\n\($0)", isFolder: false, bytes: .min, modifiedAt: .distantFuture) }
        let screen = showFiles()
        XCTAssertTrue(screen.says("还有 95000 项没有列出来"))
        XCTAssertFalse(screen.texts.contains { $0.contains("\u{202E}") })
    }

    // MARK: 文件：传输

    func testTransfersShowProgressAndTheRightButtons() {
        let running = Transfer(name: "报告.pdf", direction: .fromHost, doneBytes: 12_000_000, totalBytes: 48_000_000, state: .running(bytesPerSecond: 8_000_000))
        let screen = showFiles()
        XCTAssertFalse(screen.says("传输"), "没有在传的，就没有这一块")
        model.files.transfers = [running]
        screen.settle()
        for text in ["报告.pdf", "12 MB / 48 MB · 8 MB/秒"] { XCTAssertTrue(screen.says(text), "\(text) 不在 \(screen.texts)") }
        XCTAssertFalse(screen.buttonNames.contains("清除已完成"))
        screen.press("取消")
        XCTAssertEqual(didFiles.take(), [.cancel(running.id)])
        model.files.transfers[0].secondsLeft = 200
        screen.settle()
        XCTAssertTrue(screen.says("还剩 3 分钟 · 8 MB/秒"), "\(screen.texts)")

        model.files.transfers[0].state = .waitingToResume
        screen.settle()
        XCTAssertTrue(screen.says("连上后接着传"))
        XCTAssertTrue(screen.buttonNames.contains("取消"))

        model.files.transfers[0].state = .finished
        model.files.transfers[0].savedIn = NSHomeDirectory() + "/Desktop"
        screen.settle()
        XCTAssertFalse(screen.buttonNames.contains("取消"))
        XCTAssertTrue(screen.says("已存到「桌面」"), "\(screen.texts)")
        screen.press("在访达中显示")
        screen.press("清除已完成")
        XCTAssertEqual(didFiles.take(), [.reveal(running.id), .clearFinished])

        model.files.transfers[0].state = .failed(reason: "那台 Mac 的磁盘满了")
        model.files.transfers[0].savedIn = nil
        screen.settle()
        XCTAssertTrue(screen.says("那台 Mac 的磁盘满了"))
        model.files.transfers[0].state = .cancelled
        screen.settle()
        XCTAssertTrue(screen.says("已取消"))
    }

    /// 没传成时箭头换成了叹号。不写明往哪边传，磁盘满了都不知道该清哪一台。
    func testAFailedTransferSaysWhichWayItWasGoing() {
        model.files.transfers = [Transfer(name: "备份.dmg", direction: .toHost, state: .failed(reason: "磁盘空间不足")), Transfer(name: "报告.pdf", direction: .fromHost, state: .failed(reason: "磁盘空间不足"))]
        let screen = showFiles()
        for words in ["没有传到那台 Mac：磁盘空间不足", "没有取到这台 Mac：磁盘空间不足"] { XCTAssertTrue(screen.texts.contains(words), "\(screen.texts)") }
    }

    /// 「清除已完成」只清传好了的。只剩没传成的和漏了几样的时候，按钮写明是全都清掉。
    func testClearingSaysWhatWillGo() {
        let done = Transfer(name: "报告.pdf", direction: .fromHost, state: .finished), failed = Transfer(name: "备份.dmg", direction: .toHost, state: .failed(reason: "磁盘空间不足"))
        let partly = Transfer(name: "项目", direction: .toHost, state: .finished, skipped: ["~/项目/a：没有权限"])
        model.files.transfers = [partly, failed, done]
        let screen = showFiles()
        XCTAssertFalse(screen.buttonNames.contains("清空记录"), "一次只给一个")
        screen.press("清除已完成")
        model.files.transfers = [partly, failed]
        screen.settle()
        XCTAssertFalse(screen.buttonNames.contains("清除已完成"))
        screen.press("清空记录")
        XCTAssertEqual(didFiles.take(), [.clearFinished, .clearEnded])
    }

    /// 发过去的文件在那台 Mac 上，要在那边显示。旧版的那台 Mac 不会，就不给这个按钮。
    func testSentFilesCanBeShownOnThatMac() {
        let sent = Transfer(name: "合同.pdf", direction: .toHost, state: .finished, savedIn: "/Users/demo/Downloads/PeaceDesk")
        model.files.transfers = [sent]
        let screen = showFiles(), show = "在那台 Mac 上显示"
        XCTAssertTrue(screen.says("已存到那台 Mac 的「下载 → PeaceDesk」"), "\(screen.texts)")
        XCTAssertFalse(screen.buttonNames.contains("在访达中显示"), "这边的访达里找不到")
        screen.press(show)
        XCTAssertEqual(didFiles.take(), [.reveal(sent.id)])
        model.files.transfers[0].revealProblem = "找不到，可能已被移走或改名"
        model.phase = .reconnecting(since: .now)
        screen.settle()
        XCTAssertTrue(screen.says("找不到，可能已被移走或改名"))
        XCTAssertEqual(screen.buttons.first { $0.label == show }?.isEnabled, false, "没连着时做不了")
        model.phase = .connected
        model.abilities = []
        screen.settle()
        XCTAssertFalse(screen.buttonNames.contains(show))
    }

    func testATransferThatYieldsSaysWhyAndCanBePutFirst() {
        let yielding = Transfer(name: "相册", direction: .fromHost, doneBytes: 100 << 20, totalBytes: 1 << 30, state: .running(bytesPerSecond: 1_000_000), secondsLeft: 900, yieldsToPicture: true)
        model.files.transfers = [yielding]
        let screen = showFiles()
        XCTAssertTrue(screen.says("正在看画面，先保证流畅"))
        screen.press("优先传文件")
        XCTAssertEqual(didFiles.take(), [.prioritize(yielding.id)])
        model.files.transfers[0].yieldsToPicture = false
        screen.settle()
        XCTAssertFalse(screen.says("先保证流畅"))
        XCTAssertFalse(screen.buttonNames.contains("优先传文件"))
    }

    /// 越久说得越粗，数字才不会一直跳。
    func testTimeLeftSoundsLikeAPerson() {
        for (seconds, words) in [(5, "还剩 5 秒"), (31, "还剩 35 秒"), (55, "还剩 55 秒"), (56, "还剩 1 分钟"), (89, "还剩 1 分钟"), (170, "还剩 3 分钟"), (3_500, "还剩 58 分钟"), (3_590, "还剩 1 小时"),
                                 (4_700, "还剩 1 小时 20 分钟"), (7_300, "还剩 2 小时"), (90_000, "还要一天以上"), (.infinity, "还要一天以上"), (.nan, "还要一天以上")] as [(Double, String)] {
            XCTAssertEqual(Wording.timeLeft(seconds), words, "\(seconds)")
        }
        for (speed, words) in [(8_312_345, "8.3 MB/秒"), (12_345_678, "12 MB/秒"), (843_210, "840 KB/秒")] { XCTAssertEqual(Wording.speed(speed), words) }
        for speed in [Int.min, -1, 0, 1, .max] { XCTAssertTrue(Wording.speed(speed).hasSuffix("/秒")) }
    }

    func testTheSpeedDoesNotFlicker() {
        var transfer = Transfer(name: "相册", direction: .fromHost)
        for (measured, shown) in [(0, 0), (8_000_000, 8_000_000), (8_400_000, 8_000_000), (7_300_000, 8_000_000), (5_000_000, 5_000_000), (0, 0), (900, 900)] {
            transfer.run(at: measured)
            XCTAssertEqual(transfer.state, .running(bytesPerSecond: shown))
        }
        transfer.state = .waitingToResume
        transfer.run(at: 0)
        XCTAssertEqual(transfer.state, .running(bytesPerSecond: 0), "连上了就不能还写着断线")
    }

    func testPlacesAreCalledWhatPeopleCallThem() {
        for (path, words) in [("/Users/demo", "主目录"), ("/Users/demo/Downloads", "下载"), ("/Users/demo/Downloads/PeaceDesk", "下载 → PeaceDesk"), ("/Users/demo/文稿/合同", "合同"), ("/Volumes/备份盘", "备份盘"),
                              ("/Users/demo/工作/Downloads", "Downloads")] {
            XCTAssertEqual(Wording.folderName(path, home: "/Users/demo"), words)
        }
        XCTAssertEqual(Wording.folderName("/Users/demo/Downloads/PeaceDesk", home: nil), "下载 → PeaceDesk", "文件夹一次都没打开过，也不能写成「PeaceDesk」")
        XCTAssertEqual(Wording.folderName("/Users/demo/Documents", home: nil), "Documents")
    }

    /// 展开后变高、要滚动了，也不能让人再点一次。
    func testSkippedEntriesAreListed() {
        model.files.transfers = [Transfer(name: "项目", direction: .toHost, state: .finished, skipped: (1...3_000).map { "链接 \($0)：不发送快捷方式" })]
        let screen = showFiles()
        XCTAssertTrue(screen.says("跳过了 3000 项"))
        screen.press("跳过了 3000 项")
        XCTAssertTrue(screen.says("链接 1：不发送快捷方式"))
        XCTAssertTrue(screen.says("还有 2950 项"))
    }

    /// 为什么跳过写在最后，路径一长就看不到了。
    func testALongSkippedPathCanBeReadInFull() {
        let entry = "~/项目/" + String(repeating: "一层文件夹/", count: 12) + "数据库.sqlite：传输期间内容一直在变"
        model.files.transfers = [Transfer(name: "项目", direction: .toHost, state: .finished, skipped: [entry])]
        let screen = showFiles()
        screen.press("跳过了 1 项")
        XCTAssertTrue(screen.elements.contains { $0.help == entry }, "\(screen.elements.map(\.help))")
    }

    func testStrangeSizesDoNotBreakTheProgressBar() {
        XCTAssertEqual(FilePanel.progress(done: 5, total: 0), 0, "还不知道多大时停在开头，不来回晃")
        XCTAssertEqual(FilePanel.progress(done: 500, total: 100), 1)
        XCTAssertEqual(FilePanel.progress(done: -500, total: 100), 0)
        XCTAssertEqual(FilePanel.progress(done: .max, total: .max), 1)
        model.files.transfers = [Transfer(name: "怪", direction: .toHost, doneBytes: .min, totalBytes: .min, state: .running(bytesPerSecond: .min))]
        XCTAssertTrue(showFiles().says("怪"))
    }
}

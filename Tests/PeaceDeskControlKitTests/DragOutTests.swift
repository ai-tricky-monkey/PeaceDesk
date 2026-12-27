import AppKit
@testable import PeaceDeskControlKit
import PeaceDeskCore
@testable import PeaceDeskShare
import UniformTypeIdentifiers
import XCTest

/// 从画面里往外拖文件：什么时候先取、什么时候接过来、给系统什么。不真的拖，也不碰系统的拖放剪贴板。
@MainActor final class DragOutTests: XCTestCase, @unchecked Sendable {
    private var place = DragOut.Place.inside, isLeftButtonDown = true
    private var begun: [[Any]] = [], taken: [UUID] = [], released = 0, shown: [CopiedFilesStatus?] = [], notices: [String] = []

    /// 那台 Mac 上拖着的，和要花多久取来。
    private var there = [RemoteFolder.Entry(name: "信.txt", isFolder: false, size: 5, modified: .now, isHidden: false)]
    private var listing: FileProblem?, fetching: FileProblem?, fetchingTakes = Duration.zero
    private var fetched: [[String]] = []

    private let view = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
    private let temporary = FileManager.default.temporaryDirectory.appending(path: "peacedesk-test-\(UUID().uuidString)")
    private lazy var folder = ClipboardFolder(root: temporary.appending(path: "Clipboard"), pasteboard: .init("peacedesk-test-\(UUID().uuidString)"), timing: .init(grace: .milliseconds(300)))
    private lazy var drag = makeDrag()
    private func makeDrag() -> DragOut {
        DragOut(folder: folder, system: .init(place: { _, _ in self.place }, isLeftButtonDown: { self.isLeftButtonDown }, begin: { items, _, _, _ in
            self.begun.append(items.map(\.item))
        }, patience: .milliseconds(200)), list: { try await self.list($0) }, fetch: { try await self.fetch($0, into: $1, $2) }, taken: { self.taken.append($0) },
                released: { self.released += 1 }, show: { self.shown.append($0) }, notify: { self.notices.append($0) })
    }

    override func setUp() async throws { try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true) }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: temporary) }

    private func list(_ copy: FileCopy) throws -> RemoteFolder {
        if let listing { throw listing }
        return RemoteFolder(path: copy.path, parent: nil, entries: there, omitted: 0, roots: [])
    }

    private func fetch(_ paths: [String], into folder: URL, _ progress: @Sendable (TransferProgress) -> Void) async throws -> TransferResult {
        fetched.append(paths)
        progress(TransferProgress(completedBytes: 1, totalBytes: 2))
        try await Task.sleep(for: fetchingTakes)
        if let fetching { throw fetching }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let saved = try paths.map { path in
            let file = folder.appending(path: (path as NSString).lastPathComponent)
            try Data(path.utf8).write(to: file)
            return file.path
        }
        return TransferResult(saved: saved, fileCount: saved.count, byteCount: 5)
    }

    private func settle(_ milliseconds: Int = 40) async throws { try await Task.sleep(for: .milliseconds(milliseconds)) }

    private func file(_ name: String, isFolder: Bool = false) -> RemoteFolder.Entry { .init(name: name, isFolder: isFolder, size: 5, modified: .now, isHidden: false) }

    @discardableResult
    private func press(_ isDown: Bool) -> InputEvent { drag.sending(button(isDown)) }
    private func button(_ isDown: Bool) -> InputEvent { .button(0, isDown: isDown, clickCount: 1, at: PointerPosition(sequence: 1, x: 0.5, y: 0.5), flags: []) }

    @discardableResult
    private func offer(_ bytes: Int64?) -> FileCopy {
        let copy = FileCopy(id: UUID(), count: there.count, bytes: bytes)
        drag.offered(copy)
        return copy
    }

    /// - Parameter done: 该发生的事。机器忙的时候要多等一会儿，不写就只等一小下，看有没有不该发生的。
    private func move(_ place: DragOut.Place, until done: () -> Bool = { true }) async throws {
        self.place = place
        let event = NSEvent.mouseEvent(with: .leftMouseDragged, location: NSPoint(x: 10, y: 10), modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
        drag.dragged(try XCTUnwrap(event), in: view)
        try await settle()
        for _ in 0..<500 where !done() { try await settle(10) }
    }

    /// 小的快到边上时就先取，拖出去时已经是真的文件，哪个应用都收。
    func testSmallFilesAreHereBeforeTheyLeaveTheWindow() async throws {
        there = [file("信.txt"), file("图.png")]
        press(true)
        let copy = offer(20_000_000)
        try await move(.inside)
        XCTAssertEqual(fetched, [])
        try await move(.nearEdge)
        try await move(.nearEdge) { !fetched.isEmpty }
        XCTAssertEqual(fetched.map(\.count), [2])
        XCTAssertEqual(begun.count, 0)
        try await move(.outside)
        try await move(.outside) { !begun.isEmpty }
        XCTAssertEqual(begun.count, 1, "只接一次")
        let files = begun[0].compactMap { ($0 as? NSURL) as URL? }
        XCTAssertEqual(files.map(\.lastPathComponent), ["信.txt", "图.png"])
        XCTAssertTrue(files.allSatisfy { FileManager.default.fileExists(atPath: $0.path) && folder.contains($0) })
        XCTAssertEqual(taken, [copy.id])
        XCTAssertEqual(notices, [])
        XCTAssertEqual(shown, [])

        XCTAssertEqual(released, 0)
        drag.draggingSession(NSDraggingSession(), endedAt: .zero, operation: .copy)
        XCTAssertEqual(released, 1, "键盘要还给那台 Mac")
        XCTAssertTrue(FileManager.default.fileExists(atPath: files[0].path), "收下的应用可能还在读")
        for _ in 0..<500 where FileManager.default.fileExists(atPath: folder.folder(for: copy.id).path) { try await settle(10) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.folder(for: copy.id).path))
    }

    /// 没放到任何地方，或者别的应用不收。
    func testFilesNobodyTookAreRemovedAtOnce() async throws {
        press(true)
        let copy = offer(5)
        try await move(.outside) { !begun.isEmpty }
        XCTAssertEqual(begun.count, 1)
        drag.ended([])
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.folder(for: copy.id).path))
    }

    /// 大的先拖着走，放下以后才取：一个接一个，写到系统说的位置，说着进度。
    func testLargeFilesAreFetchedAfterTheyAreDropped() async throws {
        there = [file("电影.mov"), file("资料", isFolder: true), file("没有后缀")]
        press(true)
        let copy = offer(20_000_001)
        try await move(.nearEdge)
        XCTAssertEqual(fetched, [], "不先取")
        try await move(.outside) { !begun.isEmpty }
        let providers = begun.flatMap { $0 }.compactMap { $0 as? NSFilePromiseProvider }
        XCTAssertEqual(providers.map(\.fileType), [UTType.quickTimeMovie.identifier, UTType.folder.identifier, UTType.data.identifier])
        XCTAssertEqual(taken, [copy.id])
        XCTAssertEqual(notices, ["请放到访达或桌面上，别的应用可能收不到"])
        XCTAssertEqual(fetched, [])

        fetchingTakes = .milliseconds(30)
        let results = await withTaskGroup(of: (any Error)?.self) { group in
            for provider in providers {
                guard let delegate = provider.delegate else { XCTFail("没人管了"); continue }
                XCTAssertNotNil(delegate.operationQueue?(for: provider))
                let name = delegate.filePromiseProvider(provider, fileNameForType: provider.fileType), destination = temporary.appending(path: name)
                nonisolated(unsafe) let (keeper, promise) = (delegate, provider)
                group.addTask { await withCheckedContinuation { done in keeper.filePromiseProvider(promise, writePromiseTo: destination) { done.resume(returning: $0) } } }
            }
            var results: [(any Error)?] = []
            for await result in group { results.append(result) }
            return results
        }
        XCTAssertEqual(results.count, 3)
        XCTAssertTrue(results.allSatisfy { $0 == nil }, "\(results)")
        XCTAssertEqual(fetched.map(\.count), [1, 1, 1])
        for name in there.map(\.name) { XCTAssertEqual(try String(contentsOf: temporary.appending(path: name), encoding: .utf8), "\(copy.path)/\(name)") }
        for _ in 0..<500 where shown.last != .some(nil) { try await settle(10) }
        XCTAssertTrue(shown.contains { if case .fetching(count: 3, let progress) = $0 { progress > 0.5 } else { false } }, "\(shown)")
        XCTAssertEqual(shown.last, .some(nil))
        XCTAssertEqual(notices.count, 1)
    }

    /// 里面有文件夹时不知道多大，也是放下以后才取。
    func testFilesOfUnknownSizeAreNotFetchedAhead() async throws {
        press(true)
        offer(nil)
        try await move(.nearEdge)
        try await move(.outside) { !begun.isEmpty }
        XCTAssertEqual(fetched, [])
        XCTAssertTrue(begun.first?.first is NSFilePromiseProvider)
    }

    func testAPromiseThatCannotBeKeptIsExplainedAndLeavesNothing() async throws {
        press(true)
        offer(nil)
        try await move(.outside) { !begun.isEmpty }
        fetching = FileProblem(.notFound)
        let provider = try XCTUnwrap(begun.first?.first as? NSFilePromiseProvider), destination = temporary.appending(path: "信.txt")
        nonisolated(unsafe) let (delegate, unsafe) = (try XCTUnwrap(provider.delegate), provider)
        let error: (any Error)? = await withCheckedContinuation { done in delegate.filePromiseProvider(unsafe, writePromiseTo: destination) { done.resume(returning: $0) } }
        XCTAssertNotNil(error)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertEqual(notices.count, 2)
        XCTAssertTrue(notices.last?.hasPrefix("文件没取过来：") == true, "\(notices)")
        XCTAssertEqual(shown.last, .some(nil))
    }

    /// 网络慢，小文件也一时取不完：不干等，放下以后再取。取坏了也一样。
    func testASlowOrFailedFetchDoesNotHoldTheDrag() async throws {
        fetchingTakes = .seconds(30)
        for count in 1...2 {
            press(true)
            offer(5)
            try await move(.outside) { begun.count == count }
            XCTAssertTrue(begun.last?.first is NSFilePromiseProvider)
            press(false)
            (fetchingTakes, fetching) = (.zero, FileProblem(.noPermission))
        }
        XCTAssertEqual(begun.count, 2)
    }

    /// 出去了又回来：是在那台 Mac 上放，不接。
    func testComingBackKeepsTheDragOnTheOtherMac() async throws {
        fetchingTakes = .milliseconds(100)
        press(true)
        offer(5)
        try await move(.outside)
        try await move(.inside)
        try await settle(200)
        XCTAssertEqual(begun.count, 0)
        XCTAssertEqual(taken, [])
        XCTAssertEqual(press(false), button(false), "照常放在那边")

        press(true)
        offer(5)
        try await move(.outside)
        try await move(.inside)
        try await move(.outside) { !begun.isEmpty }
        XCTAssertEqual(begun.count, 1, "又出去了，还能接")
    }

    /// 还没接过来就在外面松了手：不能让那台 Mac 把文件放在画面边上。
    func testLettingGoOutsideTooSoonDropsNothingOnTheOtherMac() async throws {
        fetchingTakes = .seconds(30)
        press(true)
        let copy = offer(5)
        try await move(.outside)
        isLeftButtonDown = false
        XCTAssertEqual(press(false), .releaseAll)
        XCTAssertEqual(notices, ["松手太快，文件没拖出来。拖到窗口外面停一下再放"])
        try await settle(300)
        XCTAssertEqual(begun.count, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.folder(for: copy.id).path))
    }

    func testWhatCannotBeTakenIsExplainedOnce() async throws {
        listing = FileProblem(.notFound)
        press(true)
        offer(5)
        for place in [.outside, .outside, .inside, .outside] as [DragOut.Place] { try await move(place) { !notices.isEmpty } }
        XCTAssertEqual(notices.count, 1)
        XCTAssertTrue(notices[0].hasPrefix("没能把文件拖出来："))
        XCTAssertEqual(press(false), .releaseAll)
        XCTAssertEqual(notices.count, 1)

        listing = nil
        there = (0...1_000).map { file("\($0)") }
        press(true)
        offer(nil)
        try await move(.outside) { notices.count == 2 }
        XCTAssertEqual(notices.last, "一次最多拖出来 1000 个文件，再多请用文件面板")
        XCTAssertEqual(begun.count, 0)
    }

    /// 已经松了手、按了 Esc、停下了控制，才说开始拖：不理。
    func testOffersAfterTheDragIsOverAreIgnored() async throws {
        let escape = InputEvent.key(code: 0x35, isDown: true, isRepeat: false, flags: [])
        offer(5)
        try await move(.outside)
        for ending in [button(false), .releaseAll, escape] {
            press(true)
            offer(5)
            XCTAssertEqual(drag.sending(ending), ending)
            try await move(.outside)
        }
        XCTAssertEqual(begun.count, 0)
        XCTAssertEqual(fetched, [])
        XCTAssertEqual(notices, [])

        press(true)
        drag.offered(FileCopy(id: UUID(), count: -1, bytes: 5))
        try await move(.outside)
        XCTAssertEqual(begun.count, 0, "不合情理的不理")

        offer(5)
        let shift = InputEvent.key(code: 0x38, isDown: true, isRepeat: false, flags: .shift)
        XCTAssertEqual(drag.sending(shift), shift)
        try await move(.outside) { !begun.isEmpty }
        XCTAssertEqual(begun.count, 1, "按别的键不影响")
    }

    /// 出了窗口才算出去，全屏时贴着左右两边。
    func testWhereOutsideBegins() {
        let window = NSRect(x: 100, y: 100, width: 1_000, height: 600)
        func place(_ x: CGFloat, _ y: CGFloat, isFullScreen: Bool = false, isCovered: Bool = false) -> DragOut.Place {
            DragOut.place(of: NSPoint(x: x, y: y), in: window, isFullScreen: isFullScreen, isCovered: isCovered)
        }
        XCTAssertEqual(place(600, 400), .inside)
        XCTAssertEqual([place(170, 400), place(600, 110), place(1_099, 400)], [.nearEdge, .nearEdge, .nearEdge])
        XCTAssertEqual(place(95, 400), .nearEdge, "冲出去一点点的不算")
        XCTAssertEqual([place(91, 400), place(1_109, 400), place(600, 91), place(600, 709)], [.outside, .outside, .outside, .outside])
        XCTAssertEqual(place(600, 400, isCovered: true), .outside, "底下是别的应用的窗口")
        XCTAssertEqual([place(102, 400, isFullScreen: true), place(1_098, 400, isFullScreen: true)], [.outside, .outside])
        XCTAssertEqual([place(600, 100, isFullScreen: true), place(600, 700, isFullScreen: true)], [.inside, .inside], "上下两边留给菜单栏和程序坞")
        XCTAssertEqual(place(150, 400, isFullScreen: true), .nearEdge)
    }

    func testPromisedTypesAreOnesTheSystemAccepts() {
        for (name, type) in [("a.txt", UTType.plainText), ("a", .data), ("a.mov", .quickTimeMovie)] { XCTAssertEqual(RemoteFilePromise.type(of: name, isFolder: false), type, name) }
        XCTAssertEqual(RemoteFilePromise.type(of: "照片.txt", isFolder: true), .folder)
        for name in ["a.app", "a.zip", "a.pages", "a.rtfd", "a.url", "a.webloc", "a.这不是后缀"] {
            let type = RemoteFilePromise.type(of: name, isFolder: false)
            XCTAssertTrue(type.conforms(to: .data) || type.conforms(to: .directory), name)
        }
    }
}

import AppKit
import PeaceDeskCore
import Synchronization
import XCTest
@testable import PeaceDeskShare

/// 被控端怎样看出有应用开始拖文件。用私有的剪贴板顶替系统的拖放剪贴板，不真的拖。
final class DragWatchTests: XCTestCase {
    private final class Host: Sendable {
        let pasteboard = NSPasteboard.Name("peacedesk-test-\(UUID().uuidString)"), picked = PickedFiles(), watch: DragWatch
        private let reports: Reports

        init() {
            let reports = Reports()
            self.reports = reports
            watch = DragWatch(pasteboard: pasteboard, picked: picked) { reports.add($0) }
        }

        var reported: [FileCopy] { reports.all }

        /// 有个应用开始拖东西了。
        func beginDrag(_ items: [any NSPasteboardWriting]) {
            NSPasteboard.withExclusiveUse(of: pasteboard) {
                $0.clearContents()
                $0.writeObjects(items)
            }
        }

        func canFetch(_ copy: FileCopy, _ name: String) -> Bool { (try? ReadableFiles(roots: AllowedRoots([]), picked: picked).open("\(copy.path)/\(name)")) != nil }
    }

    private let start = PointerPosition(sequence: 7, x: 0.25, y: 0.5)
    private var folder: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "peacedesk-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }

    private func makeHost() -> Host {
        let host = Host()
        addTeardownBlock { NSPasteboard.withExclusiveUse(of: host.pasteboard) { $0.releaseGlobally() } }
        return host
    }

    private func press(_ isDown: Bool) -> InputEvent { .button(0, isDown: isDown, clickCount: 1, at: isDown ? start : PointerPosition(sequence: 9, x: 0.9, y: 0.9), flags: []) }
    private func settle() async throws { try await Task.sleep(for: .milliseconds(120)) }

    private func dragOneFile(on host: Host) async throws -> FileCopy {
        let file = try folder.addFile("信.txt", .random(5)), before = host.reported.count
        host.watch.willInject(press(true))
        host.beginDrag([file as NSURL])
        try await eventually { host.reported.count == before + 1 }
        return host.reported[before]
    }

    func testDraggingFilesIsNoticedOnce() async throws {
        let host = makeHost(), files = try ["信.txt", "图.png"].map { try folder.addFile($0, .random(5)) }
        // 上一次拖放留下的，不是这次的。
        host.beginDrag([files[0] as NSURL])
        host.watch.willInject(press(true))
        try await settle()
        XCTAssertEqual(host.reported, [])
        XCTAssertNil(host.watch.cancel(), "只是按着，没在拖")

        host.watch.willInject(press(true))
        host.beginDrag(files.map { $0 as NSURL })
        try await eventually { !host.reported.isEmpty }
        let copy = host.reported[0]
        XCTAssertEqual(copy.count, 2)
        XCTAssertEqual(copy.bytes, 10)
        XCTAssertTrue(host.canFetch(copy, "信.txt"))
        XCTAssertTrue(host.watch.isDragging(copy.id))
        XCTAssertFalse(host.watch.isDragging(UUID()))
        // 拖到一半，来源应用又往剪贴板里补了点别的。
        host.beginDrag(files.map { $0 as NSURL })
        try await settle()
        XCTAssertEqual(host.reported.count, 1)
    }

    /// 人自己放下了，或者按了 Esc：照片这类不是文件的也一样，都不用再管。
    func testAfterTheDropTheFilesCanNoLongerBeFetched() async throws {
        for ending in [press(false), .key(code: 0x35, isDown: true, isRepeat: false, flags: [])] {
            let host = makeHost(), copy = try await dragOneFile(on: host)
            host.watch.willInject(.key(code: 0x35, isDown: false, isRepeat: false, flags: []))
            host.watch.willInject(.key(code: 0x38, isDown: true, isRepeat: false, flags: .shift))
            XCTAssertTrue(host.watch.isDragging(copy.id))
            host.watch.willInject(ending)
            XCTAssertFalse(host.watch.isDragging(copy.id))
            XCTAssertFalse(host.canFetch(copy, "信.txt"))
            XCTAssertNil(host.watch.cancel())
        }
    }

    /// 替人取消的，多半是主控端接着在拖，文件还要能取，到下一次拖文件才作废。
    func testCancelledFilesCanStillBeFetched() async throws {
        let host = makeHost(), copy = try await dragOneFile(on: host)
        XCTAssertEqual(host.watch.cancel(), start)
        XCTAssertNil(host.watch.cancel())
        XCTAssertFalse(host.watch.isDragging(copy.id))
        XCTAssertTrue(host.canFetch(copy, "信.txt"))
        host.watch.willInject(press(false))
        host.watch.willInject(press(true))
        host.watch.willInject(press(false))
        XCTAssertTrue(host.canFetch(copy, "信.txt"), "点一下不影响")
        let next = try await dragOneFile(on: host)
        XCTAssertFalse(host.canFetch(copy, "信.txt"))
        XCTAssertTrue(host.canFetch(next, "信.txt"))
    }

    func testOnlyFilesAreReported() async throws {
        let host = makeHost()
        host.watch.willInject(press(true))
        host.beginDrag(["一段文字" as NSString])
        try await settle()
        host.watch.willInject(press(false))
        for button: UInt8 in [1, 2] { host.watch.willInject(.button(button, isDown: true, clickCount: 1, at: start, flags: [])) }
        host.beginDrag([try folder.addFile("a", .random(1)) as NSURL])
        try await settle()
        XCTAssertEqual(host.reported, [])
        XCTAssertNil(host.watch.cancel())
    }

    /// 计数一变就去读，东西可能还没写完。
    func testFilesWrittenOneByOneAreAllReported() async throws {
        let host = makeHost(), files = try ["a", "b", "c"].map { try folder.addFile($0, .random(1)) }
        host.watch.willInject(press(true))
        NSPasteboard.withExclusiveUse(of: host.pasteboard) { _ = $0.clearContents() }
        try await Task.sleep(for: .milliseconds(30))
        for file in files { NSPasteboard.withExclusiveUse(of: host.pasteboard) { _ = $0.writeObjects([file as NSURL]) } }
        try await eventually { !host.reported.isEmpty }
        XCTAssertEqual(host.reported.map(\.count), [3])
    }

    /// 读完时已经松了手，不能再让人来取。
    func testADropBeforeTheFilesAreReadIsNotReported() async throws {
        let host = makeHost(), file = try folder.addFile("a", .random(1))
        for _ in 0..<5 {
            host.watch.willInject(press(true))
            host.beginDrag([file as NSURL])
            host.watch.willInject(press(false))
        }
        try await settle()
        XCTAssertEqual(host.reported, [])
        XCTAssertNil(host.watch.cancel())
    }

    /// 打开文件夹来数，那台 Mac 上可能会弹窗问，而人多半只是挪个地方。
    func testFoldersAreNotOpened() async throws {
        let host = makeHost()
        _ = try folder.addFile("资料/a", .random(5))
        host.watch.willInject(press(true))
        host.beginDrag([folder.appending(path: "资料", directoryHint: .isDirectory) as NSURL, try folder.addFile("b", .random(5)) as NSURL])
        try await eventually { !host.reported.isEmpty }
        XCTAssertEqual(host.reported.map(\.count), [2])
        XCTAssertEqual(host.reported.map(\.bytes), [nil])
    }
}

private final class Reports: Sendable {
    private let copies = Mutex<[FileCopy]>([])
    var all: [FileCopy] { copies.withLock { $0 } }
    func add(_ copy: FileCopy) { copies.withLock { $0.append(copy) } }
}

import Synchronization
import XCTest
@testable import PeaceDeskLink
@testable import PeaceDeskShare

/// 拖着文件停在画面上：问那台 Mac 松手处是哪个文件夹。
final class DropFolderTests: XCTestCase {
    private let area = CGRect(x: 0.25, y: 0.5, width: 0.125, height: 0.25)

    /// 被控端认出来的是哪个，由测试说了算；问过哪些位置也记着。
    private final class Pointer: Sendable {
        let folder = Mutex<URL?>(nil), asked = Mutex<[DropPoint]>([])
        func find(at point: DropPoint) -> URL? {
            asked.withLock { $0.append(point) }
            return folder.withLock { $0 }
        }
    }

    private func start(limits: FileLimits = FileLimits(), pause: Duration = .zero) async throws -> (FileTestHost, Pointer) {
        let pointer = Pointer()
        return (try await startFileHost(limits: limits, folderUnderPointer: { [area] point in
            let folder = pointer.find(at: point)
            try? await Task.sleep(for: pause)
            return folder.map { ($0, area) }
        }), pointer)
    }

    /// 临时文件夹的地址里有链接，答复里的是真正的位置。
    private func real(_ url: URL) throws -> String { try XCTUnwrap(url.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath) }

    func testSaysWhichFolderAndWhereItIs() async throws {
        let (host, pointer) = try await start(), chosen = host.home.appendingPathComponent("文稿/合同")
        try FileManager.default.createDirectory(at: chosen, withIntermediateDirectories: true)
        pointer.folder.withLock { $0 = chosen }
        let found = try await host.client().folder(under: DropPoint(x: 0.3, y: 0.6))
        XCTAssertEqual(found, DropFolder(path: try real(chosen), home: try real(host.home), area: area))
        XCTAssertEqual(pointer.asked.withLock { $0 }, [DropPoint(x: 0.3, y: 0.6)])

        // 问到哪就能存到哪。
        let file = host.mine.appendingPathComponent("一.txt")
        try Data("内容".utf8).write(to: file)
        _ = try await host.client().send([file], into: found?.path)
        XCTAssertEqual(try chosen.names(), ["一.txt"])
    }

    /// 说了能存，松手却存不进去，不如一开始就不说。
    func testOnlyFoldersThatCanReceive() async throws {
        let (host, pointer) = try await start(), client = host.client(), file = host.home.appendingPathComponent("一.txt")
        try Data().write(to: file)
        for path in ["Library/LaunchAgents", ".ssh"] { try FileManager.default.createDirectory(at: host.home.appendingPathComponent(path), withIntermediateDirectories: true) }
        for (folder, why) in [(nil, "底下不是文件夹"), (host.outside, "不在让看的范围里"), (host.home.appendingPathComponent("Library/LaunchAgents"), "里面的会自动运行"),
                              (host.home.appendingPathComponent(".ssh"), "隐藏的"), (file, "是个文件"), (host.home.appendingPathComponent("刚删掉"), "已经没有了")] as [(URL?, String)] {
            pointer.folder.withLock { $0 = folder }
            let found = try await client.folder(under: DropPoint(x: 0, y: 0))
            XCTAssertNil(found, why)
        }
    }

    /// 列着各个外接盘的那一层自己不能存东西；主目录可以。
    func testTheLevelAboveTheDisksCannotReceive() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("peacedesk-roots-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let home = folder.appendingPathComponent("home"), volumes = folder.appendingPathComponent("Volumes"), disk = volumes.appendingPathComponent("备份盘")
        for folder in [home, disk] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        let roots = AllowedRoots([home, volumes])
        XCTAssertNil(roots.receivingFolder(at: volumes.path))
        XCTAssertEqual(roots.receivingFolder(at: disk.path)?.path, try real(disk))
        XCTAssertEqual(roots.receivingFolder(at: home.path)?.path, try real(home))
        XCTAssertEqual(roots.receivingFolder(at: disk.path)?.home, try real(home))
    }

    /// 位置来自网络，超出画面的按边上算。
    func testPositionsAreKeptOnTheScreen() async throws {
        let (host, pointer) = try await start()
        _ = try await host.client().folder(under: DropPoint(x: -3, y: 7))
        XCTAssertEqual(pointer.asked.withLock { $0 }, [DropPoint(x: 0, y: 1)])
    }

    /// 那边答得慢、人移得快时，中间经过的不用问。
    func testAsksOnlyForTheLatestPosition() async throws {
        let (host, pointer) = try await start(pause: .milliseconds(200)), (points, moving) = AsyncStream.makeStream(of: DropPoint.self, bufferingPolicy: .bufferingNewest(1))
        let client = host.client(), answered = Mutex<[DropPoint]>([])
        let asking = Task { try await client.findFolders(under: points) { point, _ in answered.withLock { $0.append(point) } } }
        moving.yield(DropPoint(x: 0, y: 0))
        try await eventually { pointer.asked.withLock { $0.count } == 1 }
        for x in 1...9 { moving.yield(DropPoint(x: Float(x) / 10, y: 0)) }
        try await eventually { answered.withLock { $0.count } == 2 }
        moving.finish()
        try await asking.value
        XCTAssertEqual(answered.withLock { $0 }, [DropPoint(x: 0, y: 0), DropPoint(x: 0.9, y: 0)])
    }

    /// 人正拖着，那边一直不答就不等了。
    func testGivesUpQuickly() async throws {
        var limits = FileLimits()
        limits.glance = .milliseconds(200)
        let (host, _) = try await start(pause: .seconds(20)), client = host.client(limits: limits), begun = ContinuousClock.now
        do {
            _ = try await client.folder(under: DropPoint(x: 0, y: 0))
            XCTFail("本应报错")
        } catch {}
        XCTAssertLessThan(ContinuousClock.now - begun, .seconds(10))
    }

    func testAHostThatCannotTell() async throws {
        let host = try await startFileHost()
        await assertFileProblem(.unsupported) { _ = try await host.client().folder(under: DropPoint(x: 0, y: 0)) }
    }
}

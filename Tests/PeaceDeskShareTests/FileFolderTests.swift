import Synchronization
import XCTest
@testable import PeaceDeskLink
@testable import PeaceDeskShare

final class FileFolderTests: XCTestCase {
    /// 建一个有嵌套、空文件夹、中文名、符号链接、管道和读不了的文件的文件夹。返回能传的文件的相对路径。
    private func makeFolder(_ name: String, in parent: URL, linkingTo secret: URL) throws -> (folder: URL, files: [String]) {
        let folder = parent.appendingPathComponent(name), files = ["读我.txt", "照片/一.jpg", "照片/深一层/二.jpg", "空文件"]
        for file in files { try folder.addFile(file, file == "空文件" ? Data() : .random(70_000)) }
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("空文件夹/里面也空"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("照片/链接"), withDestinationURL: secret)
        XCTAssertEqual(mkfifo(folder.appendingPathComponent("管道").path, 0o600), 0)
        try folder.addFile("锁住.txt", Data("x".utf8))
        XCTAssertEqual(chmod(folder.appendingPathComponent("锁住.txt").path, 0), 0)
        return (folder, files)
    }

    func testFoldersArriveWholeAndListWhatWasLeftOut() async throws {
        let host = try await startFileHost(), secret = try host.outside.addFile("秘密.txt", Data("秘密".utf8)), client = host.client()
        for (direction, parent, target) in [("发送", host.mine, host.drop), ("取回", host.home, host.mine.appendingPathComponent("取回"))] {
            let (folder, files) = try makeFolder("项目.v2", in: parent, linkingTo: secret), loose = try parent.addFile("单个.txt", Data("1".utf8))
            let result = direction == "发送" ? try await client.send([folder, loose]) : try await client.fetch([folder.path, loose.path], into: target)
            XCTAssertEqual(Dictionary(uniqueKeysWithValues: result.skipped.map { ($0.path, $0.reason.kind) }), [
                folder.path + "/照片/链接": .symbolicLink, folder.path + "/管道": .specialFile, folder.path + "/锁住.txt": .noPermission,
            ], direction)
            XCTAssertEqual(Set(result.saved), [target.realPath + "/单个.txt", target.realPath + "/项目.v2"], direction)
            XCTAssertEqual(result.fileCount, files.count + 1, direction)
            let copy = target.appendingPathComponent("项目.v2")
            for file in files { XCTAssertEqual(try Data(contentsOf: copy.appendingPathComponent(file)), try Data(contentsOf: folder.appendingPathComponent(file)), file) }
            XCTAssertEqual(Set(try FileManager.default.subpathsOfDirectory(atPath: copy.path)), Set(files + ["照片", "照片/深一层", "空文件夹", "空文件夹/里面也空"]), direction)
            // 应用本身就是文件夹，系统按文件夹上的标记决定首次打开时要不要检查。
            for name in ["", "照片", "照片/深一层/二.jpg"] { XCTAssertEqual(copy.appendingPathComponent(name).quarantineAgent, "PeaceDesk", "\(direction) \(name)") }
        }
    }

    func testInterruptedFolderContinuesInTheSamePlaceAndALaterSendMakesAnotherCopy() async throws {
        let host = try await startFileHost(), folder = host.mine.appendingPathComponent("资料")
        for number in 0..<90 { try folder.addFile("\(number % 7)/\(number).bin", .random(50_000)) }
        let copy = host.drop.appendingPathComponent("资料")
        func contents(of folder: URL) throws -> [String] { try FileManager.default.subpathsOfDirectory(atPath: folder.path).sorted() }
        let relay = try await startFileRelay(to: host, faults: [.init(.cut, toHost: 2 << 20), .init(.cut, toHost: 1 << 20)])
        var limits = FileLimits()
        limits.retries = 0
        do {
            _ = try await host.client(limits: limits, throttle: TransferThrottle(bytesPerSecond: 8 << 20), through: relay).send([folder])
            XCTFail("本应断开")
        } catch LinkError.closed {}
        // 断开时还在路上的不算，只数已经收好的。
        let received = try contents(of: copy).filter { $0.hasSuffix(".bin") }.count
        XCTAssertGreaterThan(received, 0)
        // 传到一半、下次来源里已经没有了的文件，不能留下看不见的半截。
        try copy.addFile("0/" + FileName.partial(of: "已经删掉的来源"), .random(10))

        // 中间再断一次，这次自动重连
        let result = try await host.client(through: relay).send([folder])
        XCTAssertEqual(result.skipped, [])
        XCTAssertEqual(result.fileCount, 90)
        XCTAssertEqual(result.saved, [copy.realPath])
        XCTAssertEqual(try host.drop.names(), ["资料"])
        // 中间断的那次，已经发出去的 1 MB 可能全部作废。
        XCTAssertLessThan(try relay.flow(1).toHost + relay.flow(2).toHost, (90 - received) * 50_000 + 1_200_000, "已经收好的 \(received) 个不能再传")
        let expected = try contents(of: folder)
        XCTAssertEqual(try contents(of: copy), expected)
        for name in expected where name.hasSuffix(".bin") { XCTAssertEqual(try Data(contentsOf: copy.appendingPathComponent(name)), try Data(contentsOf: folder.appendingPathComponent(name)), name) }

        let another = try await host.client().send([folder])
        XCTAssertEqual(another.saved, [host.drop.realPath + "/资料 2"])
        XCTAssertEqual(try contents(of: host.drop.appendingPathComponent("资料 2")), expected)
        XCTAssertEqual(try contents(of: copy), expected)
    }

    func testFetchedFolderContinuesAfterCancelling() async throws {
        let host = try await startFileHost(), folder = host.home.appendingPathComponent("资料")
        for number in 0..<20 { try folder.addFile("\(number).bin", .random(200_000)) }
        let relay = try await startFileRelay(to: host), client = host.client(throttle: TransferThrottle(bytesPerSecond: 5 << 20), through: relay), reports = FileTestReports()
        let task = Task { try await client.fetch([folder.path], into: host.mine) { reports.add($0) } }
        try await eventually { (reports.all.last?.completedBytes ?? 0) > 2_000_000 }
        task.cancel()
        _ = await task.result
        client.throttle.bytesPerSecond = nil
        let result = try await client.fetch([folder.path], into: host.mine)
        XCTAssertEqual(result.skipped, [])
        XCTAssertEqual(try host.mine.names(), ["资料"])
        XCTAssertEqual(try host.mine.appendingPathComponent("资料").names(), try folder.names())
        XCTAssertLessThan(try relay.flow(1).toClient, 2_300_000, "已经收好的不能再传")
    }

    /// 传到一半停下，改过再传：另起一份。接着往里放的话，新旧两版混在一个文件夹里，叫原名的还是旧的。
    func testFolderChangedAfterStoppingHalfwayStartsAnotherCopy() async throws {
        let host = try await startFileHost()
        var limits = FileLimits()
        limits.retries = 0
        for direction in ["发送", "取回"] {
            let isSending = direction == "发送", folder = (isSending ? host.mine : host.home).appendingPathComponent("资料")
            let target = isSending ? host.drop : host.mine.appendingPathComponent("取回"), half = target.appendingPathComponent("资料")
            func transfer(_ client: FileClient) async throws -> TransferResult { isSending ? try await client.send([folder]) : try await client.fetch([folder.path], into: target) }
            /// 每个文件的内容，按相对路径。
            func contents(of folder: URL) throws -> [String: Data] {
                let files = try FileManager.default.subpathsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".bin") || $0.hasSuffix(".part") }
                return Dictionary(uniqueKeysWithValues: try files.map { ($0, try Data(contentsOf: folder.appendingPathComponent($0))) })
            }
            for number in 10..<60 { try folder.addFile("\(number % 3)/\(number).bin", .random(80_000)) }
            let relay = try await startFileRelay(to: host, faults: [isSending ? .init(.cut, toHost: 2 << 20) : .init(.cut, toClient: 2 << 20)])
            do {
                _ = try await transfer(host.client(limits: limits, throttle: TransferThrottle(bytesPerSecond: 8 << 20), through: relay))
                XCTFail("本应断开")
            } catch LinkError.closed {}
            try await eventually { host.channels.isIdle }
            let before = try contents(of: half), received = before.keys.filter { $0.hasSuffix(".bin") }.sorted()
            XCTAssertGreaterThan(received.count, 2, direction)

            // 已经收好的里面，一个改了，一个删了。
            try Data.random(80_001).write(to: folder.appendingPathComponent(received[0]))
            try FileManager.default.removeItem(at: folder.appendingPathComponent(received[1]))
            let result = try await transfer(host.client())
            XCTAssertEqual(result.skipped, [], direction)
            XCTAssertEqual(result.saved, [target.realPath + "/资料 2"], direction)
            XCTAssertEqual(try contents(of: target.appendingPathComponent("资料 2")), try contents(of: folder), direction)
            XCTAssertEqual(try contents(of: half), before, "\(direction)：原来那一半不删也不改")
        }
    }

    /// 走完一遍就算传完，个别没传成的列在结果里，再发是新的一份。
    /// 一直算没传完的话，以后改过再发也会进这个文件夹，新旧两版并排放着，分不清哪个是对的。
    func testFolderWithAFailedFileStillCountsAsFinished() async throws {
        let host = try await startFileHost(), folder = host.mine.appendingPathComponent("资料")
        let file = try folder.addFile("a.txt", Data("旧".utf8)), locked = try folder.addFile("锁住.txt", Data("x".utf8))
        XCTAssertEqual(chmod(locked.path, 0), 0)
        let first = try await host.client().send([folder])
        XCTAssertEqual(first.skipped.map(\.path), [locked.path])
        XCTAssertEqual(first.saved, [host.drop.realPath + "/资料"])
        try Data("新的".utf8).write(to: file)
        let second = try await host.client().send([folder])
        XCTAssertEqual(second.saved, [host.drop.realPath + "/资料 2"])
        for (name, content) in [("资料", "旧"), ("资料 2", "新的")] {
            XCTAssertEqual(try host.drop.appendingPathComponent(name).names(), ["a.txt"])
            XCTAssertEqual(try String(contentsOf: host.drop.appendingPathComponent(name + "/a.txt"), encoding: .utf8), content)
        }
    }

    /// 收尾已经做完、只是答复丢在路上时，重连后只能再说一遍收尾：再打开的话记号已经没有了，会多出一个空的「一 2」。
    /// 收尾出错不影响已经收好的，后面的也要照传。
    func testTroubleAtTheLastStepOfAFolderIsHarmless() async throws {
        let asked = Mutex<[String]>([])
        let host = try await startFileHost(answer: { channel in
            let link = FileLink(channel, limits: FileLimits())
            while case .message(let data)? = try? await link.receive(), let request = try? FileLink.decode(FileRequest.self, from: data) {
                switch request {
                case .openFolder(let name, _):
                    asked.withLock { $0.append("打开 \(name)") }
                    try? await link.send(FileReply.opened(name: name, path: "/\(name)"))
                case .store(let files, _):
                    try? await link.send(FileReply.standings(files.map { _ in .saved(path: "") }))
                case .finishFolder(let name, _):
                    asked.withLock { $0.append("收尾 \(name)") }
                    if asked.withLock({ $0.count }) == 2 { link.close() } else { try? await link.send(FileReply.refused(FileProblem(.disk))) }
                default: break
                }
            }
        })
        for name in ["一", "二"] { try host.mine.addFile(name + "/a.txt", Data("a".utf8)) }
        let result = try await host.client().send(["一", "二"].map(host.mine.appendingPathComponent))
        XCTAssertEqual(asked.withLock { $0 }, ["打开 一", "收尾 一", "收尾 一", "打开 二", "收尾 二"])
        XCTAssertEqual(result.saved, ["/一", "/二"])
        XCTAssertEqual(result.skipped, [])
    }

    /// 在这边放得下、到那边就超过系统上限的路径。系统这时报的是「磁盘空间不足」，不能信。
    func testPathsTooLongForTheOtherSideAreSkipped() async throws {
        let host = try await startFileHost(), folder = host.mine.appendingPathComponent("深")
        var deep = folder
        while deep.path.utf8.count < 800 { deep.appendPathComponent(String(repeating: "长", count: 50)) }
        deep.appendPathComponent(String(repeating: "x", count: 1_000 - deep.path.utf8.count))
        try deep.addFile("很深.txt", Data("1".utf8))
        try folder.addFile("很浅.txt", Data("2".utf8))
        let result = try await host.client().send([folder])
        XCTAssertEqual(result.skipped.map(\.path), [deep.path + "/很深.txt"])
        XCTAssertEqual(result.skipped.first?.reason, FileProblem(.illegalName, "路径太长"))
        XCTAssertEqual(result.fileCount, 1)
        XCTAssertEqual(try host.drop.appendingPathComponent("深").names(), ["很浅.txt"], "不能留下半截或空文件夹")
    }

    func testItemsThatCannotBeReadAreReportedWithoutStoppingTheRest() async throws {
        let host = try await startFileHost(), good = try host.mine.addFile("好.txt", Data("好".utf8))
        let missing = host.mine.appendingPathComponent("没有.txt"), link = host.mine.appendingPathComponent("链接"), locked = host.mine.appendingPathComponent("锁住")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: good)
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: false, attributes: [.posixPermissions: 0])
        addTeardownBlock { chmod(locked.path, 0o700) }
        let result = try await host.client().send([missing, link, locked, good])
        XCTAssertEqual(result.skipped.map(\.path), [missing.path, link.path, locked.path])
        XCTAssertEqual(result.skipped.map(\.reason.kind), [.notFound, .symbolicLink, .noPermission])
        XCTAssertEqual(result.saved, [host.drop.realPath + "/好.txt"])
        let nothing = try await host.client().fetch([host.home.path + "/没有", host.outside.path], into: host.mine)
        XCTAssertEqual(nothing.skipped.map(\.reason.kind), [.notFound, .outsideRoots])
    }
}

import CryptoKit
import Synchronization
import XCTest
@testable import PeaceDeskLink
@testable import PeaceDeskShare

/// 直接按协议说话，扮演不老实的对端。
final class FileSafetyTests: XCTestCase {
    private func offer(_ path: [String], size: Int64 = 4, source: String = "s") -> FileOffer {
        FileOffer(path: path, source: source, version: FileVersion(size: size, seconds: 1_600_000_000, nanoseconds: 0), isRetry: false)
    }

    private func link(to host: FileTestHost) async throws -> FileLink {
        let link = FileLink(try await host.connect(), limits: FileLimits())
        addTeardownBlock { link.close() }
        return link
    }

    private func standing(of path: [String], on link: FileLink) async throws -> FileStanding {
        guard case .standings(let standings) = try await link.ask(.store(files: [offer(path)], laterBytes: 0)) else { throw LinkError.malformed("测试") }
        // 接受了就得给它一个结尾，通道才能接着用。
        if case .have = standings[0] {
            try await link.send(FileSenderMessage.abandon(FileProblem(.other), willRetry: false))
            _ = try await link.receive(FileReceiverMessage.self)
        }
        return standings[0]
    }

    /// 发一个小文件，返回回执。
    private func store(_ content: Data, as path: [String], source: String = "s", claiming size: Int? = nil, on link: FileLink, midway: () async throws -> Void = {}) async throws -> FileReceipt {
        let offer = offer(path, size: Int64(size ?? content.count), source: source)
        guard case .standings(let standings) = try await link.ask(.store(files: [offer], laterBytes: 0)) else { throw LinkError.malformed("测试") }
        if case .refused(let problem) = standings[0] { return .failed(problem) }
        XCTAssertEqual(standings, [.have(0)])
        try await link.send(FileSenderMessage.begin(index: 0, version: offer.version!, permissions: 0o644, offset: 0))
        try await link.send(.bytes(content.prefix(content.count / 2)))
        try await midway()
        try await link.send(.bytes(content.suffix(content.count - content.count / 2)))
        try await link.send(FileSenderMessage.finish(sha256: content.sha256))
        guard case .receipt(0, let receipt) = try await link.receive(FileReceiverMessage.self) else { throw LinkError.malformed("测试") }
        return receipt
    }

    // MARK: 写到外面去

    func testIllegalNamesAreRefused() async throws {
        let host = try await startFileHost(), link = try await link(to: host)
        let names = ["", ".", "..", "/etc/hosts", "a/b", "/\u{301}a", "a\u{0}b", "两\n行", "\u{1B}[2J", "\u{202E}gpj.app", "\u{2028}", String(repeating: "长", count: 256)]
        for name in names {
            let standing = try await standing(of: [name], on: link)
            guard case .refused(let problem) = standing else { XCTFail(name.debugDescription); continue }
            XCTAssertEqual(problem.kind, .illegalName, name.debugDescription)
            await assertFileProblem(.illegalName) { _ = try await link.ask(.openFolder(name: name, source: "f")) }
        }
        for path in [[], ["a", "b"], ["..", "a"]] as [[String]] {
            guard case .refused = try await standing(of: path, on: link) else { XCTFail("\(path)"); continue }
        }
        XCTAssertEqual(try host.drop.names(), [])

        _ = try await link.ask(.openFolder(name: "夹", source: "f"))
        for path in [[], [""], ["a", ""], ["a", "..", "..", "b"], ["..", "b"], ["a", "/etc"], ["a", "."], Array(repeating: "长长长长长长长长长长", count: 40), [FileName.partial(of: "x")]] as [[String]] {
            guard case .refused = try await standing(of: path, on: link) else { XCTFail("\(path)"); continue }
        }
        XCTAssertEqual(try host.drop.names(), ["夹"])
        XCTAssertEqual(try host.drop.appendingPathComponent("夹").names(), [])
        // 名字正常、只是长到上限的要能收。
        let longest = String(repeating: "长", count: 255), receipt = try await store(Data("ok".utf8), as: [longest], on: link)
        XCTAssertEqual(receipt, .saved(path: host.drop.realPath + "/夹/" + longest, bytes: 2))
    }

    func testSymbolicLinksInsideTheDropFolderAreNeverFollowed() async throws {
        let host = try await startFileHost(), link = try await link(to: host), manager = FileManager.default
        _ = try await link.ask(.openFolder(name: "夹", source: "f"))
        let folder = host.drop.appendingPathComponent("夹")
        try manager.createSymbolicLink(at: folder.appendingPathComponent("出口"), withDestinationURL: host.outside)
        for path in [["出口", "x"], ["出口", "里", "x"], ["出口"]] {
            let receipt = try await store(Data("偷渡".utf8), as: path, on: link)
            if path.count > 1 { XCTAssertEqual(receipt, .failed(FileProblem(.symbolicLink))) } else { XCTAssertEqual(receipt, .saved(path: folder.realPath + "/出口 2", bytes: 6)) }
        }
        // 顶层文件夹的名字被人换成了符号链接
        try manager.createSymbolicLink(at: host.drop.appendingPathComponent("另一个"), withDestinationURL: host.outside)
        guard case .opened(let name, _) = try await link.ask(.openFolder(name: "另一个", source: "g")) else { return XCTFail() }
        XCTAssertEqual(name, "另一个 2")
        XCTAssertEqual(try host.outside.names(), [])
    }

    /// 检查通过、内容传到一半时，把文件夹换成指向外面的符号链接。
    func testFolderSwappedForALinkMidwayCannotRedirectTheFile() async throws {
        let host = try await startFileHost(), link = try await link(to: host), manager = FileManager.default
        _ = try await link.ask(.openFolder(name: "夹", source: "f"))
        let folder = host.drop.appendingPathComponent("夹"), inner = folder.appendingPathComponent("里"), moved = host.home.appendingPathComponent("搬走")
        let receipt = try await store(Data("内容内容".utf8), as: ["里", "x"], on: link) {
            try await eventually { try manager.fileExists(atPath: inner.path) && !inner.names().isEmpty }
            try manager.moveItem(at: inner, to: moved)
            try manager.createSymbolicLink(at: inner, withDestinationURL: host.outside)
        }
        XCTAssertEqual(receipt, .saved(path: moved.realPath + "/x", bytes: 12), "跟着原来的文件夹走")
        XCTAssertEqual(try host.outside.names(), [])
        XCTAssertEqual(moved.appendingPathComponent("x").quarantineAgent, "PeaceDesk")
    }

    /// 临时文件的名字能算出来，有人提前放好符号链接或硬链接，等着内容写到别处。
    func testPlantedPartialCannotRedirectTheContent() async throws {
        let host = try await startFileHost(), manager = FileManager.default, victim = try host.outside.addFile("受害.txt", Data("原样".utf8))
        for (count, source) in ["软", "悬空", "硬"].enumerated() {
            let link = try await link(to: host), planted = host.drop.appendingPathComponent(FileName.partial(of: source))
            switch source {
            case "软": try manager.createSymbolicLink(at: planted, withDestinationURL: victim)
            case "悬空": try manager.createSymbolicLink(at: planted, withDestinationURL: host.outside.appendingPathComponent("还没有"))
            default: try manager.linkItem(at: victim, to: planted)
            }
            let receipt = try await store(Data("新的内容".utf8), as: ["\(source).txt"], source: source, on: link)
            XCTAssertEqual(receipt, .saved(path: host.drop.realPath + "/\(source).txt", bytes: 12))
            XCTAssertEqual(try String(contentsOf: victim, encoding: .utf8), "原样")
            XCTAssertEqual(try host.outside.names(), ["受害.txt"], "也不能在那边新建")
            // 用了随机名字的临时文件，没传完就停下时也不能留下。
            _ = try await link.ask(.store(files: [offer(["半.txt"], source: source)], laterBytes: 0))
            try await link.send(FileSenderMessage.begin(index: 0, version: offer([]).version!, permissions: 0, offset: 0))
            try await link.send(.bytes(Data([1])))
            try await eventually { try host.drop.names().filter(FileName.isPartial).count == count + 2 }
            link.close()
            try await eventually { try host.drop.names().filter(FileName.isPartial).count == count + 1 }
        }
    }

    /// 传到一半，临时文件被人换掉了。不能把换进来的当成收到的内容。
    func testReplacedPartialIsNotPassedOffAsTheFile() async throws {
        let host = try await startFileHost(), link = try await link(to: host), manager = FileManager.default
        for source in ["一", "二"] {
            let partial = host.drop.appendingPathComponent(FileName.partial(of: source))
            let receipt = try await store(Data("内容内容".utf8), as: ["a.app"], source: source, on: link) {
                try await eventually { manager.fileExists(atPath: partial.path) }
                try manager.removeItem(at: partial)
                try manager.createSymbolicLink(at: partial, withDestinationURL: host.outside)
            }
            guard case .failed(let problem) = receipt else { return XCTFail("\(source) \(receipt)") }
            XCTAssertEqual(problem.kind, .disk)
            XCTAssertFalse(try host.drop.names().contains("a.app"))
            // 第一份隔离标记是按路径写的，掉包在那一步就会露馅；收好过一个之后，只剩改名前的核对能发现。
            _ = try await store(Data("ok".utf8), as: ["好的"], source: "好的", on: link)
        }
        XCTAssertEqual(try host.outside.names(), [])
    }

    // MARK: 对方选的文件夹

    /// 能看的地方不等于能往里写：范围以外、以点开头的、资源库，都不行，绕路也不行。
    func testChosenFolderMustBeAPlainPlaceInsideTheRoots() async throws {
        let host = try await startFileHost(), manager = FileManager.default, home = host.home
        for name in [".ssh", "项目/.git/hooks", "Library/LaunchAgents", "Applications/某.app/Library"] {
            try manager.createDirectory(at: home.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        let file = try home.addFile("a.txt", Data()), sibling = URL(filePath: home.path + "-别的")
        try manager.createDirectory(at: sibling, withIntermediateDirectories: false)
        for (name, target) in [("出口", host.outside), ("近路", home.appendingPathComponent(".ssh")), ("资源", home.appendingPathComponent("Library"))] {
            try manager.createSymbolicLink(at: home.appendingPathComponent(name), withDestinationURL: target)
        }
        let refused: [(String, FileProblem.Kind)] = [
            ("/", .outsideRoots), ("/etc", .outsideRoots), (host.outside.path, .outsideRoots), (sibling.path, .outsideRoots), (home.path + "/..", .outsideRoots),
            (home.path + "/出口", .outsideRoots), (home.path + "/近路", .outsideRoots), (home.path + "/资源/LaunchAgents", .outsideRoots),
            (home.path + "/.ssh", .outsideRoots), (home.path + "/项目/.git/hooks", .outsideRoots), (home.path + "/Library", .outsideRoots),
            (home.path + "/library/LaunchAgents", .outsideRoots), (home.path + "/Downloads/../Library/LaunchAgents", .outsideRoots),
            (file.path, .notAFolder), (home.path + "/没有", .notFound), ("", .illegalName), ("Downloads", .illegalName), ("~/Downloads", .illegalName), (home.path + "\u{0}/x", .illegalName),
        ]
        for (path, kind) in refused {
            let link = try await link(to: host)
            try await link.send(FileRequest.transfer(UUID(), into: path))
            await assertFileProblem(kind) { _ = try await link.ask(.store(files: [self.offer(["x"])], laterBytes: 0)) }
            await assertFileProblem(kind) { _ = try await link.ask(.openFolder(name: "x", source: "f")) }
        }
        for folder in [home, host.outside, sibling, home.appendingPathComponent(".ssh"), home.appendingPathComponent("Library/LaunchAgents")] {
            XCTAssertFalse(try folder.names().contains { $0 == "x" || FileName.isPartial($0) }, folder.path)
        }
        // 只有主目录下面那个「资源库」不行，别处叫这个名字的是人自己的文件夹。
        for name in ["", "/Downloads", "/Applications/某.app/Library"] {
            let link = try await link(to: host)
            try await link.send(FileRequest.transfer(UUID(), into: home.path + name))
            let receipt = try await store(Data("ok".utf8), as: ["x.txt"], on: link)
            XCTAssertEqual(receipt, .saved(path: home.realPath + name + "/x.txt", bytes: 2))
        }
    }

    /// 「.zshrc」「.ssh」这类直接放进主目录就会生效。放在新建的文件夹里、放在接收文件夹里都没关系。
    func testHiddenNamesAreNotPutDirectlyIntoAChosenFolder() async throws {
        let host = try await startFileHost(), chosen = try await link(to: host), usual = try await link(to: host)
        try await chosen.send(FileRequest.transfer(UUID(), into: host.home.path))
        guard case .refused(let problem) = try await standing(of: [".zshrc"], on: chosen) else { return XCTFail("不能收") }
        XCTAssertEqual(problem.kind, .illegalName)
        await assertFileProblem(.illegalName) { _ = try await chosen.ask(.openFolder(name: ".ssh", source: "f")) }
        let ordinary = try await standing(of: ["x"], on: chosen)
        XCTAssertEqual(ordinary, .have(0))
        XCTAssertEqual(try host.home.names(), ["Downloads"])

        _ = try await chosen.ask(.openFolder(name: "项目", source: "f"))
        let inside = try await store(Data("a".utf8), as: [".gitignore"], on: chosen), dropped = try await store(Data("a".utf8), as: [".zshrc"], on: usual)
        XCTAssertEqual(inside, .saved(path: host.home.realPath + "/项目/.gitignore", bytes: 1))
        XCTAssertEqual(dropped, .saved(path: host.drop.realPath + "/.zshrc", bytes: 1))
    }

    /// 选好以后，那个文件夹被换成了指向外面的符号链接。
    func testChosenFolderSwappedForALinkCannotRedirectTheFiles() async throws {
        let host = try await startFileHost(), manager = FileManager.default, folder = host.home.appendingPathComponent("合同"), moved = host.home.appendingPathComponent("搬走")
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        let early = try await link(to: host), late = try await link(to: host)
        for link in [early, late] { try await link.send(FileRequest.transfer(UUID(), into: folder.path)) }
        _ = try await standing(of: ["x"], on: early)
        try manager.moveItem(at: folder, to: moved)
        try manager.createSymbolicLink(at: folder, withDestinationURL: host.outside)
        // 已经打开的跟着原来那个走，还没打开的发现不在范围内。
        let receipt = try await store(Data("ok".utf8), as: ["x.txt"], on: early)
        XCTAssertEqual(receipt, .saved(path: moved.realPath + "/x.txt", bytes: 2))
        await assertFileProblem(.outsideRoots) { _ = try await late.ask(.store(files: [self.offer(["x"])], laterBytes: 0)) }
        XCTAssertEqual(try host.outside.names(), [])
    }

    func testOnlyFilesInsideTheRootsCanBeRevealed() async throws {
        let host = try await startFileHost(), client = host.client(), file = try host.home.addFile("a.txt", Data()), secret = try host.outside.addFile("秘密.txt", Data())
        try FileManager.default.createSymbolicLink(at: host.home.appendingPathComponent("出口"), withDestinationURL: host.outside)
        for path in ["/", "/etc/hosts", secret.path, host.home.path + "/出口/秘密.txt", host.home.path + "/../outside/秘密.txt"] {
            await assertFileProblem(.outsideRoots) { try await client.reveal([path]) }
            await assertFileProblem(.outsideRoots) { try await client.reveal([file.path, path]) }
        }
        await assertFileProblem(.illegalName) { try await client.reveal(["a.txt"]) }
        for count in [0, 65] {
            let link = try await link(to: host)
            try await link.send(FileRequest.reveal(paths: Array(repeating: file.path, count: count)))
            do { while try await link.receive() != nil {} } catch {}
        }
        XCTAssertEqual(host.revealed.all, [])
    }

    /// 旧版的两端。
    func testOlderVersionsStillUnderstandEachOther() async throws {
        enum OlderRequest: Codable { case transfer(UUID) }
        let id = UUID(), older = try JSONEncoder().encode(OlderRequest.transfer(id))
        guard case .transfer(id, nil) = try JSONDecoder().decode(FileRequest.self, from: older) else { return XCTFail() }
        for folder in [nil, "/Users/我/文稿"] {
            guard case .transfer(id) = try JSONDecoder().decode(OlderRequest.self, from: JSONEncoder().encode(FileRequest.transfer(id, into: folder))) else { return XCTFail() }
        }
        XCTAssertEqual(try JSONSerialization.jsonObject(with: JSONEncoder().encode(FileRequest.transfer(id))) as? NSDictionary,
                       try JSONSerialization.jsonObject(with: older) as? NSDictionary)
        // 旧的被控端认不出「显示」，答「不支持」，不断开。
        XCTAssertThrowsError(try JSONDecoder().decode(OlderRequest.self, from: JSONEncoder().encode(FileRequest.reveal(paths: ["/a"]))))
    }

    // MARK: 读到外面去

    func testBrowsingAndFetchingStayInsideTheRoots() async throws {
        let host = try await startFileHost(), client = host.client(), manager = FileManager.default
        let secret = try host.outside.addFile("秘密.txt", Data("秘密".utf8)), sibling = URL(filePath: host.home.path + "-别的"), out = host.home.appendingPathComponent("出口")
        try sibling.addFile("x", Data())
        try manager.createSymbolicLink(at: out, withDestinationURL: host.outside)
        try manager.createSymbolicLink(at: host.home.appendingPathComponent("出口文件"), withDestinationURL: secret)
        for path in ["/", "/etc", host.outside.path, sibling.path, out.path, host.home.path + "/../outside", host.home.path + "/Downloads/../.."] {
            await assertFileProblem(.outsideRoots) { _ = try await client.list(path) }
        }
        for path in ["", "home", "~", ".", host.home.path + "\u{0}/x"] { await assertFileProblem(.illegalName) { _ = try await client.list(path) } }
        let paths = ["/etc/hosts", secret.path, out.path, out.path + "/秘密.txt", host.home.path + "/出口文件", host.home.path + "/../outside/秘密.txt", "秘密.txt"]
        let result = try await client.fetch(paths, into: host.mine)
        XCTAssertEqual(result.skipped.map(\.path), paths)
        XCTAssertEqual(result.skipped.map(\.reason.kind), Array(repeating: .outsideRoots, count: 6) + [.illegalName])
        XCTAssertEqual(try host.mine.names(), [])

        // 跳过清点，直接要
        let link = try await link(to: host)
        for (path, kind) in [(secret.path, FileProblem.Kind.outsideRoots), (host.home.path, .specialFile)] {
            try await link.send(FileRequest.fetch(files: [FileWish(index: 0, path: path, version: offer([]).version!, have: 0)], bytesPerSecond: nil))
            guard case .abandon(let problem, false) = try await link.receive(FileSenderMessage.self) else { return XCTFail("不能给内容") }
            XCTAssertEqual(problem.kind, kind)
            try await link.send(FileReceiverMessage.receipt(index: 0, .failed(problem)))
        }
    }

    // MARK: 内容和说的不一样

    func testSizeThatDoesNotMatchIsRejected() async throws {
        let host = try await startFileHost(), link = try await link(to: host)
        let more = try await store(.random(3_000), as: ["多.bin"], claiming: 2_000, on: link)
        XCTAssertEqual(more, .failed(FileProblem(.wrongSize)))
        let less = try await store(.random(1_000), as: ["少.bin"], claiming: 2_000, on: link)
        XCTAssertEqual(less, .failed(FileProblem(.wrongSize)))
        XCTAssertEqual(try host.drop.names(), [])
        // 超出声称的大小就当场拒收，不等它说完：否则可以一直发，直到写满磁盘。
        _ = try await link.ask(.store(files: [offer(["没完没了.bin"], size: 10)], laterBytes: 0))
        try await link.send(FileSenderMessage.begin(index: 0, version: offer([], size: 10).version!, permissions: 0, offset: 0))
        for _ in 0..<20 { try await link.send(.bytes(.random(1 << 20))) }
        guard case .receipt(0, .failed(FileProblem(.wrongSize))) = try await link.receive(FileReceiverMessage.self) else { return XCTFail() }
        XCTAssertEqual(try host.drop.names(), [])
        try await link.send(FileSenderMessage.abandon(FileProblem(.other), willRetry: false))
        let honest = try await store(.random(2_000), as: ["好.bin"], on: link)
        XCTAssertEqual(honest, .saved(path: host.drop.realPath + "/好.bin", bytes: 2_000))
    }

    func testNonsenseIsAnsweredOrDisconnectedButNeverCrashes() async throws {
        let host = try await startFileHost(), client = host.client(), link = try await link(to: host)
        for text in ["", "null", "{}", "[1]", #"{"格式化磁盘":{}}"#, #"{"fetch":{"files":[{"index":1}]}}"#, String(repeating: "[", count: 100_000)] {
            try await link.send(.message(Data(text.utf8)))
            await assertFileProblem(.unsupported) { _ = try await link.answer(within: .seconds(5)) }
        }
        guard case .folder = try await link.ask(.list(path: nil)) else { return XCTFail("不认识的请求不能影响后面的") }

        let huge = FileVersion(size: .max, seconds: .min, nanoseconds: .max), normal = offer([]).version!
        let starts: [[any Encodable & Sendable]] = [
            [FileRequest.store(files: Array(repeating: offer(["a"]), count: 65), laterBytes: 0)],
            [FileRequest.fetch(files: Array(repeating: FileWish(index: 0, path: "/", version: normal, have: 0), count: 65), bytesPerSecond: nil)],
            [FileRequest.transfer(UUID()), FileRequest.transfer(UUID())],
            [FileRequest.store(files: [offer(["a"])], laterBytes: .min), FileSenderMessage.finish(sha256: Data())],
            [FileRequest.store(files: [offer(["a"])], laterBytes: 0), FileSenderMessage.begin(index: 7, version: normal, permissions: 0, offset: 0)],
            [FileRequest.store(files: [offer(["a"])], laterBytes: 0), FileSenderMessage.begin(index: 0, version: huge, permissions: .max, offset: 0)],
            [FileRequest.store(files: [offer(["a"])], laterBytes: 0), FileSenderMessage.begin(index: 0, version: normal, permissions: 0, offset: .min)],
            [FileRequest.store(files: [offer(["a"])], laterBytes: 0), FileSenderMessage.begin(index: 0, version: normal, permissions: 0, offset: 2)],
            [FileRequest.store(files: [offer(["a"])], laterBytes: 0), FileSenderMessage.begin(index: 0, version: normal, permissions: 0, offset: 0), FileSenderMessage.begin(index: 0, version: normal, permissions: 0, offset: 0)],
        ]
        for (number, messages) in starts.enumerated() {
            let link = try await self.link(to: host)
            for message in messages { try? await link.send(message) }
            // 前面几段答复可能还是正常的，但最后一定断开。
            do { while try await link.receive() != nil {} } catch {}
            let folder = try await client.list()
            XCTAssertEqual(folder.path, host.home.realPath, "第 \(number) 个之后还要能用")
        }
        // 离谱的大小、已有字节数和限速
        let sneaky = try await self.link(to: host)
        let file = try host.home.addFile("a.txt", Data("abcd".utf8))
        let impossible = FileOffer(path: ["a"], source: "s", version: huge, isRetry: true)
        await assertFileProblem(.noSpace) { _ = try await sneaky.ask(.store(files: [impossible], laterBytes: .max)) }
        guard case .standings(let standings) = try await sneaky.ask(.store(files: [impossible], laterBytes: .min)) else { return XCTFail() }
        XCTAssertEqual(standings, [.refused(FileProblem(.wrongSize))])
        for have in [Int64.min, -1, 5, .max] {
            let version = FileVersion(file.status)
            try await sneaky.send(FileRequest.fetch(files: [FileWish(index: .min, path: file.path, version: version, have: have)], bytesPerSecond: have == .max ? .max : .min))
            guard case .begin(.min, version, _, 0) = try await sneaky.receive(FileSenderMessage.self) else { return XCTFail("\(have)") }
            guard case .bytes(Data("abcd".utf8)) = try await sneaky.receive() else { return XCTFail("\(have)") }
            guard case .finish = try await sneaky.receive(FileSenderMessage.self) else { return XCTFail("\(have)") }
            try await sneaky.send(FileReceiverMessage.receipt(index: .min, .failed(FileProblem(.other))))
        }
    }

    func testControllerDisconnectsWhenTheHostMisreportsWhatItHas() async throws {
        let lie = Mutex<[FileStanding]>([])
        let host = try await startFileHost(answer: { channel in
            let link = FileLink(channel, limits: FileLimits())
            while case .message(let data)? = try? await link.receive(), let request = try? FileLink.decode(FileRequest.self, from: data) {
                if case .store = request { try? await link.send(FileReply.standings(lie.withLock { $0 })) }
            }
        })
        let file = try host.mine.addFile("a.txt", Data("abcd".utf8))
        for standings in [[], [.have(-1)], [.have(5)], [.have(.max)], [.have(0), .have(0)]] as [[FileStanding]] {
            lie.withLock { $0 = standings }
            do {
                _ = try await host.client().send([file])
                XCTFail("\(standings)")
            } catch LinkError.malformed {}
        }
    }

    /// 回执对不上时马上断开，正在发的大文件也要停下，不能等它发完。
    func testControllerStopsAtOnceOnAReceiptForTheWrongFile() async throws {
        let host = try await startFileHost(answer: { channel in
            let link = FileLink(channel, limits: FileLimits())
            while case .message(let data)? = try? await link.receive() {
                guard case .store? = try? FileLink.decode(FileRequest.self, from: data) else { continue }
                try? await link.send(FileReply.standings([.have(0)]))
                try? await link.send(FileReceiverMessage.receipt(index: 9, .saved(path: "", bytes: 0)))
                while (try? await link.receive()) != nil {}
            }
        })
        let file = try host.mine.addFile("a.bin", .random(1 << 20)), start = ContinuousClock.now
        do {
            _ = try await host.client(throttle: TransferThrottle(bytesPerSecond: 16 << 10)).send([file])
            XCTFail("本应断开")
        } catch LinkError.malformed {}
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(5), "发完要一分钟")
    }

    /// 被控端也不可信：它给的名字、路径、大小和编号都不能让主控端写到别处或崩溃。
    func testControllerSurvivesADishonestHost() async throws {
        let version = offer([]).version!, huge = FileVersion(size: 1 << 50, seconds: 0, nanoseconds: 0)
        let evil: [SurveyedItem] = [
            SurveyedItem(path: []), SurveyedItem(path: ["..", "跑出去"], version: version), SurveyedItem(path: ["/tmp/x"], version: version), SurveyedItem(path: [""], version: version),
            SurveyedItem(path: ["负数"], version: FileVersion(size: -1, seconds: 0, nanoseconds: 0)), SurveyedItem(path: ["好.txt"], version: version),
        ]
        let host = try await startFileHost(answer: { channel in
            let link = FileLink(channel, limits: FileLimits())
            while case .message(let data)? = try? await link.receive(), let request = try? FileLink.decode(FileRequest.self, from: data) {
                switch request {
                case .survey("/夹"):
                    try? await link.send(FileReply.surveyed(evil))
                    try? await link.send(FileReply.end(omitted: 0))
                case .survey("/大"):
                    try? await link.send(FileReply.surveyed([SurveyedItem(path: [], version: huge)]))
                    try? await link.send(FileReply.end(omitted: 0))
                case .survey(let path):
                    try? await link.send(FileReply.surveyed([SurveyedItem(path: [], version: version)]))
                    try? await link.send(FileReply.end(omitted: 0))
                    if path == "/空" { link.close() }
                case .fetch(let files, _):
                    let isWrongIndex = files[0].path == "/错"
                    try? await link.send(FileSenderMessage.begin(index: isWrongIndex ? 9 : files[0].index, version: isWrongIndex ? version : FileVersion(size: .max, seconds: 0, nanoseconds: 0), permissions: 0, offset: 0))
                default: link.close()
                }
            }
        })
        let client = host.client()
        await assertFileProblem(.noSpace) { _ = try await client.fetch(["/大"], into: host.mine) }
        for path in ["/夹", "/错"] {
            do {
                _ = try await client.fetch([path], into: host.mine)
                XCTFail("本应报错")
            } catch LinkError.malformed {}
        }
        XCTAssertEqual(try host.mine.names().filter { !FileName.isPartial($0) }, ["夹"])
        XCTAssertEqual(try host.outside.names(), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: host.mine.deletingLastPathComponent().appendingPathComponent("跑出去").path))
        for (path, kind) in [("/", FileProblem.Kind.illegalName), ("/..", .illegalName), ("/\u{202E}a", .illegalName)] {
            let result = try await client.fetch([path], into: host.mine)
            XCTAssertEqual(result.skipped.map(\.reason.kind), [kind], path)
        }
    }
}

private extension Data {
    var sha256: Data { Data(SHA256.hash(data: self)) }
}

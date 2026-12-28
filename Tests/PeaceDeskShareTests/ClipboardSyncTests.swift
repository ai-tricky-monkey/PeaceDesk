import AppKit
import PeaceDeskCore
import Network
import Synchronization
import XCTest
@testable import PeaceDeskLink
import PeaceDeskListener
@testable import PeaceDeskShare

/// 每台「Mac」用一个私有命名剪贴板，中间是真实的回环 TLS 通道。绝不碰系统通用剪贴板。
final class ClipboardSyncTests: XCTestCase {
    private let both = ClipboardDirections(sendsLocalChanges: true, appliesRemoteChanges: true)

    // MARK: 同步什么

    func testTextTravelsBothWays() async throws {
        let (a, b) = try await makePair()
        a.copy("你好，PeaceDesk 𠮷")
        try await b.waitForText("你好，PeaceDesk 𠮷")
        b.copy("reply")
        try await a.waitForText("reply")
        let size = "你好，PeaceDesk 𠮷".utf8.count
        try await a.waitForEvents([.sent(bytes: size), .received(bytes: 5)])
        try await b.waitForEvents([.received(bytes: size), .sent(bytes: 5)])
    }

    /// 富文本、HTML 和纯文本要一起到，先后顺序也要保持：粘贴的程序常取第一个认识的类型。
    func testEveryRepresentationTravelsTogetherInOrder() async throws {
        let (a, b) = try await makePair()
        let parts: [(NSPasteboard.PasteboardType, Data)] = [(.html, Data("<b>粗体</b>".utf8)), (.rtf, Data(#"{\rtf1\ansi\b bold}"#.utf8)), (.string, Data("粗体".utf8))]
        a.copy(parts)
        try await b.waitForText("粗体")
        for (type, data) in parts { XCTAssertEqual(b.data(type), data, type.rawValue) }
        let kept = b.types.filter { type in parts.contains { $0.0 == type } }
        XCTAssertEqual(kept, parts.map(\.0))
    }

    /// 多选时一次放进好几项：文字按行接起来；富文本拼不成一份，不能只给第一项；图片取第一张。
    func testSeveralItemsArriveAsLines() async throws {
        let (a, b) = try await makePair()
        a.use { pasteboard in
            pasteboard.clearContents()
            pasteboard.writeObjects(["一", "二", "三"].map { line in
                let item = NSPasteboardItem()
                item.setString("<b>\(line)</b>", forType: .html)
                item.setString(line, forType: .string)
                return item
            })
        }
        try await b.waitForText("一\n二\n三")
        XCTAssertNil(b.data(.html))
        a.use { pasteboard in
            pasteboard.clearContents()
            pasteboard.writeObjects([(.string, "图"), (.png, "第一张"), (.png, "第二张")].map { type, content in
                let item = NSPasteboardItem()
                item.setData(Data(content.utf8), forType: type)
                return item
            })
        }
        try await b.waitForText("图")
        XCTAssertEqual(b.data(.png), Data("第一张".utf8))
    }

    /// 有的来源不直接给 UTF-8 文字：只给 UTF-16，或者只给富文本。
    func testTextGivenInOtherFormsStillArrives() async throws {
        let (a, b) = try await makePair()
        a.copy([(.init("public.utf16-external-plain-text"), try XCTUnwrap("宽字符".data(using: .utf16)))])
        try await b.waitForText("宽字符")
        a.copy([(.init("public.utf16-plain-text"), try XCTUnwrap("另一种".data(using: .utf16LittleEndian)))])
        try await b.waitForText("另一种")
        a.copy([(.rtf, Data(#"{\rtf1\ansi rich}"#.utf8))])
        try await b.waitForText("rich")
        try await a.waitForEvents([.sent(bytes: 9), .sent(bytes: 9), .sent(bytes: 21)])
    }

    /// 图片按 PNG 传，对方的系统会自己补出 TIFF。来源只给 TIFF 时由系统现场转换，像素不变；未压缩的 TIFF 超过 20 MB 也照样能传。
    func testImagesTravel() async throws {
        func makeBitmap(_ width: Int, _ height: Int) throws -> NSBitmapImageRep {
            try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false,
                                           isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        }
        let (a, b) = try await makePair(), noise = try makeBitmap(640, 400)
        arc4random_buf(noise.bitmapData, noise.bytesPerPlane)
        let png = try XCTUnwrap(noise.representation(using: .png, properties: [:]))
        XCTAssertGreaterThan(png.count, ClipboardOffer.segmentBytes * 2, "要分成好几段")
        a.copy([(.png, png)])
        try await a.waitForEvents([.sent(bytes: png.count)])
        XCTAssertEqual(b.data(.png), png)
        XCTAssertEqual(b.data(.tiff).flatMap(NSBitmapImageRep.init)?.pixelsWide, 640)

        a.copy([(.tiff, try XCTUnwrap(noise.tiffRepresentation)), (.string, Data("说明".utf8))])
        try await b.waitForText("说明")
        XCTAssertEqual(b.types.filter { [.png, .string].contains($0) }, [.png, .string], "来源先给的图片，转换之后也要排在前面")
        let arrived = try XCTUnwrap(b.data(.png).flatMap(NSBitmapImageRep.init))
        for (x, y) in [(0, 0), (639, 0), (320, 200), (17, 399), (639, 399)] {
            var expected = [0, 0, 0, 0], actual = [0, 0, 0, 0]
            noise.getPixel(&expected, atX: x, y: y)
            arrived.getPixel(&actual, atX: x, y: y)
            XCTAssertEqual(actual.prefix(3), expected.prefix(3), "\(x), \(y)")
        }

        let huge = try XCTUnwrap(makeBitmap(3200, 2400).tiffRepresentation)
        XCTAssertGreaterThan(huge.count, ClipboardContent.maxBytes)
        a.copy([(.tiff, huge)])
        try await b.waitFor("很大的 TIFF") { $0.data(forType: .png).flatMap(NSBitmapImageRep.init)?.pixelsWide == 3200 }
    }

    /// 接近上限的内容完整到达；超过上限的整份跳过，不截断。
    func testTwentyMegabytesIsTheLimit() async throws {
        let (a, b) = try await makePair()
        let limit = ClipboardContent.maxBytes
        a.copy([(.png, Data(repeating: 7, count: limit + 1))])
        try await a.waitForEvents([.skipped(.tooLarge)])
        a.copy([(.html, Data(repeating: 0x20, count: limit - 10)), (.string, Data(repeating: 0x41, count: 11))])
        try await a.waitForEvents([.skipped(.tooLarge), .skipped(.tooLarge)])
        var exact = Data(count: limit)
        exact.withUnsafeMutableBytes { arc4random_buf($0.baseAddress, limit) }
        a.copy([(.png, exact)])
        try await a.waitForEvents([.skipped(.tooLarge), .skipped(.tooLarge), .sent(bytes: limit)])
        XCTAssertEqual(b.data(.png), exact, "说送到了，对方就得已经能粘贴")
        XCTAssertEqual(b.events, [.skippedByPeer(.tooLarge), .skippedByPeer(.tooLarge), .received(bytes: limit)])
    }

    // MARK: 不同步什么

    /// 密码管理器等标记过的内容。多选时标记可能只在其中一项上。
    func testHiddenContentIsSkipped() async throws {
        let (a, b) = try await makePair()
        let marks = ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType", "org.nspasteboard.AutoGeneratedType", "com.agilebits.onepassword",
                     "de.petermaurer.TransientPasteboardType", "com.typeit4me.clipping", "Pasteboard generator type"]
        for (index, mark) in marks.enumerated() {
            a.use { pasteboard in
                // 最后一个名字带空格，只有旧接口放得进去。
                pasteboard.declareTypes([.string, .init(mark)], owner: nil)
                pasteboard.setString("secret", forType: .string)
                pasteboard.setData(Data(), forType: .init(mark))
            }
            try await a.waitForEvents(Array(repeating: .skipped(.concealed), count: index + 1))
        }
        a.use { pasteboard in
            let plain = NSPasteboardItem(), hidden = NSPasteboardItem()
            plain.setString("name", forType: .string)
            hidden.setString("secret", forType: .string)
            hidden.setData(Data(), forType: .init(marks[0]))
            pasteboard.clearContents()
            pasteboard.writeObjects([plain, hidden])
        }
        try await a.waitForEvents(Array(repeating: .skipped(.concealed), count: marks.count + 1))
        a.copy("公开")
        try await b.waitForText("公开")
        XCTAssertEqual(b.events, [.received(bytes: 6)], "刚复制了密码，也不告诉对方")
    }

    /// 文件有专门的通道；本机路径也不能当成文字发过去。
    func testFilesAreNotSentAsText() async throws {
        let (a, b) = try await makePair()
        a.use { pasteboard in
            pasteboard.clearContents()
            pasteboard.writeObjects([URL(fileURLWithPath: "/Users/me/a b.txt") as NSURL])
        }
        try await a.waitForEvents([.skipped(.files)])
        a.copy([(.fileURL, Data("file:///Users/me/a.txt".utf8)), (.string, Data("a.txt".utf8)), (.png, Data([1]))])
        try await a.waitForEvents([.skipped(.files), .skipped(.files)])
        a.copy("file:///Users/me/a%20b.txt\nfile:///Users/me/c.txt\n")
        try await a.waitForEvents([.skipped(.files), .skipped(.files), .skipped(.files)])
        try await b.waitForEvents([.skippedByPeer(.files), .skippedByPeer(.files), .skippedByPeer(.files)])
        a.copy("file:///etc/hosts 打不开")
        try await b.waitForText("file:///etc/hosts 打不开")
        a.copy("https://example.com/file://x")
        try await b.waitForText("https://example.com/file://x")
    }

    /// 从 iPhone 经通用剪贴板带来的内容不是在这台 Mac 上复制的，而且一读就会触发跨设备传输。
    func testContentFromNearbyDevicesIsNeverRead() async throws {
        let (a, b) = try await makePair(), provider = LazyProvider()
        a.promise([.string], from: provider, alongside: [(.init("com.apple.is-remote-clipboard"), Data())])
        try await a.pollSeveralTimes()
        XCTAssertEqual(provider.requests, 0)
        a.copy("本机")
        try await b.waitForText("本机")
        try await a.waitForEvents([.sent(bytes: 6)])
    }

    /// 两台 Mac 用同一个 Apple 账号时，对方复制的内容还会经通用剪贴板先到一步。那不是本机新复制的，不能因此丢掉正在收的。
    func testContentFromNearbyDevicesDoesNotCancelTheTransfer() async throws {
        let (a, peer) = try await makeRawPair(), half = ClipboardOffer.segmentBytes
        try await peer.send(offer: [(.png, half * 2)], number: 10)
        try await peer.channel.send(.bytes(Data(count: half)))
        _ = try await peer.channel.receive()
        a.copy([(.string, Data("同一份".utf8)), (.init("com.apple.is-remote-clipboard"), Data())])
        try await a.pollSeveralTimes()
        try await peer.channel.send(.bytes(Data(count: half)))
        try await a.waitForEvents([.received(bytes: half * 2)])
    }

    func testUnsupportedAndEmptyContentIsIgnoredQuietly() async throws {
        let (a, b) = try await makePair()
        a.copy([(.pdf, Data([1, 2, 3]))])
        try await a.pollSeveralTimes()
        a.copy("")
        try await a.pollSeveralTimes()
        a.copy([(.string, Data([0xFF, 0xFE, 0x41])), (.html, Data("<i>x</i>".utf8))])
        try await b.waitFor("坏掉的文字去掉，其余照传") { $0.data(forType: .html) == Data("<i>x</i>".utf8) }
        XCTAssertNil(b.data(.string))
        try await a.waitForEvents([.sent(bytes: 8)])
    }

    // MARK: 回环

    func testReceivedContentIsNotSentBack() async throws {
        let (a, b) = try await makePair()
        a.copy([(.rtf, Data(#"{\rtf1\ansi hi}"#.utf8)), (.string, Data("hi".utf8))])
        try await a.waitForEvents([.sent(bytes: 17)])
        let changeAtA = a.changeCount, changeAtB = b.changeCount
        try await b.pollSeveralTimes()
        XCTAssertEqual(a.changeCount, changeAtA)
        XCTAssertEqual(b.changeCount, changeAtB)
        XCTAssertEqual(a.events, [.sent(bytes: 17)])
        XCTAssertEqual(b.events, [.received(bytes: 17)])
    }

    /// 剪贴板管理器会重写刚写进来的内容，有的还只留纯文本，我们的标记随之丢失。
    func testContentRewrittenByAClipboardManagerIsNotSentBack() async throws {
        let (a, b) = try await makePair(timing: .test(echo: 1))
        a.copy([(.rtf, Data(#"{\rtf1\ansi hi}"#.utf8)), (.string, Data("hi".utf8))])
        try await b.waitForText("hi")
        b.copy("hi")
        try await b.pollSeveralTimes()
        XCTAssertEqual(b.events, [.received(bytes: 17)])
        b.copy("hi!")
        try await a.waitForText("hi!")
        // 过了那一小段时间，再复制同样的内容就是人的意思，要照发。
        a.copy("again")
        try await b.waitForText("again")
        try await Task.sleep(for: .seconds(1.1))
        b.copy("again")
        try await b.waitForEvents([.received(bytes: 17), .sent(bytes: 3), .received(bytes: 5), .sent(bytes: 5)])
    }

    /// 两边几乎同时复制：最后停在同一份内容上，不互换，也不来回弹。
    func testSimultaneousCopiesSettleOnOneContent() async throws {
        let (a, b) = try await makePair()
        for round in 0..<6 {
            // 错开 0–25 ms，有时在对方轮询之前，有时在传输途中。
            a.copy("a\(round)")
            try await Task.sleep(for: .milliseconds(round * 5))
            b.copy("b\(round)")
            let expected = Set(["a\(round)", "b\(round)"])
            try await a.waitUntil("第 \(round) 轮收敛") {
                let left = a.text, right = b.text
                return left == right && expected.contains(left ?? "")
            }
            try await a.pollSeveralTimes()
            XCTAssertEqual(a.text, b.text, "停下之后又变了")
            let changes = (a.changeCount, b.changeCount)
            try await a.pollSeveralTimes()
            XCTAssertEqual(a.changeCount, changes.0)
            XCTAssertEqual(b.changeCount, changes.1)
        }
    }

    func testLargeCopiesCrossingEachOtherDoNotStall() async throws {
        let (a, b) = try await makePair(), size = ClipboardContent.maxBytes
        for round in 1...2 {
            let fromA = UInt8(round * 2), fromB = fromA + 1
            a.copy([(.png, Data(repeating: fromA, count: size))])
            b.copy([(.png, Data(repeating: fromB, count: size))])
            try await a.waitUntil("第 \(round) 轮收敛") {
                let left = a.data(.png)?.last, right = b.data(.png)?.last
                return left == right && (left == fromA || left == fromB)
            }
        }
    }

    /// 对方的内容到的时候，本机剪贴板正在变：等它停下来，以本机刚复制的为准，不能把它盖掉。
    func testCopyInProgressIsNotOverwritten() async throws {
        // 不靠定时轮询，只看收到内容之后的那一眼。
        let (a, peer) = try await makeRawPair(timing: .test(poll: 60)), name = a.name
        // 正读着第一份，本机又复制了第二份。
        let provider = LazyProvider { NSPasteboard(name: name).replaceContents([(.string, Data("最后".utf8))]) }
        a.promise([.string], from: provider)
        try await peer.send(offer: [(.text, 1)], number: 10)
        try await peer.channel.send(.bytes(Data([0x41])))
        try await peer.waitForOffer(of: 6)
        XCTAssertEqual(a.text, "最后")
        XCTAssertEqual(provider.requests, 1)
    }

    // MARK: 文件

    /// 两边都会用剪贴板带文件时，只告诉对方复制了文件，由它来取。
    func testCopiedFilesAreAnnouncedInsteadOfSkipped() async throws {
        let picked = PickedRecorder()
        let (a, b) = try await makePair(onLocalCopy: { picked.record($0) })
        a.copy([[(.fileURL, Data("file:///private/etc/hosts".utf8)), (.string, Data("hosts".utf8))], [(.fileURL, Data("file:///private/etc/zshrc".utf8))]])
        try await b.waitUntil("对方知道了") { b.events.count == 1 }
        XCTAssertEqual(picked.files, [["/private/etc/hosts", "/private/etc/zshrc"]])
        XCTAssertEqual(b.events, picked.copies.map { .filesCopiedByPeer($0) })
        XCTAssertEqual(a.events, [], "没有什么要说的")
        XCTAssertNil(b.text, "名字也不过去")

        a.copy([[(.fileURL, Data("file:///private/etc/hosts".utf8)), (.init("org.nspasteboard.ConcealedType"), Data())]])
        try await a.waitForEvents([.skipped(.concealed)])
        a.copy("文字")
        try await b.waitForText("文字")
        XCTAssertEqual(b.events.count, 2, "标成密码的不能说")
        XCTAssertEqual(picked.files.count, 1)
        XCTAssertTrue(picked.wasClearedLast, "又复制了别的，上一次的文件不能再取")
    }

    /// 访达给的地址是编号，移动或改名以后还指着同一个文件。
    func testCopiedFilesAreFoundWhereTheyAreNow() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "peacedesk-test-\(UUID().uuidString)"), file = folder.appending(path: "报告 #1.txt")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        try Data("内容".utf8).write(to: file)
        let address = CFURLGetString(try XCTUnwrap(CFURLCreateFileReferenceURL(nil, file as CFURL, nil)).takeRetainedValue()) as String, picked = PickedRecorder()
        XCTAssertTrue(address.contains("/.file/id="), address)
        let (a, _) = try await makePair(onLocalCopy: { picked.record($0) })
        a.copy([[(.fileURL, Data(address.utf8))]])
        try await a.waitUntil("读到了") { picked.files.count == 1 }
        XCTAssertEqual(picked.files[0].map { URL(fileURLWithPath: $0).resolvingSymlinksInPath() }, [file.resolvingSymlinksInPath()])
    }

    /// 之前复制的大图还有一部分在路上：等对方处理完再动文件，不然它会晚一步盖掉文件。
    func testFilesWaitForOlderContentStillUnderWay() async throws {
        let picked = PickedRecorder(), copy = LocalCopy(isWanted: true)
        let (a, peer) = try await makeRawPair(localCopy: copy, onLocalCopy: { picked.record($0) }), size = ClipboardOffer.segmentBytes * 2
        a.copy([(.png, Data(count: size))])
        try await peer.waitForOffer(of: size)
        for _ in 0..<2 { _ = try await peer.channel.receive() }
        a.copy([[(.fileURL, Data("file:///private/etc/hosts".utf8))]])
        try await a.pollSeveralTimes()
        XCTAssertEqual(picked.files, [])
        XCTAssertEqual(copy.status(at: a.changeCount), .pending, "这时按 ⌘V 要等")
        try await peer.acknowledge(2)
        try await a.waitUntil("轮到文件") { picked.files.count == 1 }
        try await a.waitUntil("可以送了") { if case .files(let files) = copy.status(at: a.changeCount) { files.urls.map(\.path) == ["/private/etc/hosts"] } else { false } }
        XCTAssertEqual(a.events, [])
    }

    /// 本机刚复制的即使不能发（文件、密码、认不出的类型），也比正在收的新，同样不能盖掉。
    func testUnsendableLocalCopyIsNotOverwritten() async throws {
        let (a, peer) = try await makeRawPair(), half = ClipboardOffer.segmentBytes
        for (index, type) in [NSPasteboard.PasteboardType.fileURL, .init("org.nspasteboard.ConcealedType"), .pdf].enumerated() {
            try await peer.send(offer: [(.png, half * 2)], number: UInt64(10 + index))
            try await peer.channel.send(.bytes(Data(count: half)))
            try await peer.waitForAcknowledgement()
            a.copy([(type, Data("本机".utf8))])
            try await peer.channel.send(.bytes(Data(count: half)))
            try await peer.waitForAcknowledgement()
            try await a.pollSeveralTimes()
            XCTAssertEqual(a.data(type), Data("本机".utf8))
        }
        XCTAssertEqual(a.events, [.skipped(.files), .skipped(.concealed)])
        try await peer.send(offer: [(.png, 1)], number: 20)
        try await peer.channel.send(.bytes(Data([7])))
        try await a.waitForEvents([.skipped(.files), .skipped(.concealed), .received(bytes: 1)])
    }

    /// 一台 Mac 同时连着两台：一台写来的内容不转给另一台；两个会话用同一块剪贴板也不能崩。
    func testTwoSessionsShareAPasteboardWithoutRelaying() async throws {
        let (a, b) = try await makePair(), (other, c) = try await makePair(sharing: a.name)
        for round in 0..<4 {
            b.copy("b\(round)")
            try await a.waitForText("b\(round)")
            a.copy("a\(round)")
            try await b.waitForText("a\(round)")
            try await c.waitForText("a\(round)")
        }
        b.copy("只给 a")
        try await a.waitForText("只给 a")
        try await a.pollSeveralTimes()
        XCTAssertEqual(c.text, "a3")
        XCTAssertFalse(other.events.contains { if case .received = $0 { true } else { false } })
    }

    // MARK: 开关

    func testSwitchesAreOffByDefault() {
        XCTAssertEqual(ClipboardDirections(), ClipboardDirections(sendsLocalChanges: false, appliesRemoteChanges: false))
    }

    /// 四种组合，都由本机自己把关：对方的两个开关始终开着。
    func testEachSwitchControlsItsOwnDirection() async throws {
        let (a, b) = try await makePair(ClipboardDirections())
        for (round, directions) in [ClipboardDirections(), .init(sendsLocalChanges: true), .init(appliesRemoteChanges: true), both, .init()].enumerated() {
            a.sync.setDirections(directions)
            let previous = b.text
            a.copy("a\(round)")
            if directions.sendsLocalChanges { try await b.waitForText("a\(round)") } else { try await a.pollSeveralTimes() }
            XCTAssertEqual(b.text, directions.sendsLocalChanges ? "a\(round)" : previous, "\(directions)")
            b.copy("b\(round)")
            if directions.appliesRemoteChanges { try await a.waitForText("b\(round)") } else { try await a.pollSeveralTimes() }
            XCTAssertEqual(a.text, directions.appliesRemoteChanges ? "b\(round)" : "a\(round)", "\(directions)")
        }
    }

    func testTurningOnDoesNotSendWhatWasAlreadyThere() async throws {
        let name = ClipboardMac.newName()
        ClipboardMac.use(name) { $0.clearContents(); $0.setString("开之前", forType: .string) }
        let (a, b) = try await makePair(ClipboardDirections(sendsLocalChanges: true), sharing: name)
        try await a.pollSeveralTimes()
        a.sync.setDirections(ClipboardDirections())
        a.copy("关着的时候")
        a.sync.setDirections(both)
        try await a.pollSeveralTimes()
        // 只动另一个开关，不能把没发出去的这一份重新算作「已有内容」。
        a.copy("新的")
        a.sync.setDirections(ClipboardDirections(sendsLocalChanges: true))
        try await b.waitForText("新的")
        XCTAssertEqual(b.events, [.received(bytes: 6)])
    }

    /// 正在读的时候关掉又打开：读到的是打开之前复制的，不能发。
    func testContentReadAcrossASwitchIsNotSent() async throws {
        let (a, b) = try await makePair()
        let provider = LazyProvider { [sync = a.sync, both] in
            sync.setDirections(ClipboardDirections())
            sync.setDirections(both)
        }
        a.promise([.string], from: provider)
        try await a.waitUntil("开始读") { provider.requests == 1 }
        try await a.pollSeveralTimes()
        XCTAssertEqual(a.events, [])
        a.copy("之后")
        try await b.waitForText("之后")
        XCTAssertEqual(b.events, [.received(bytes: 6)])
    }

    // MARK: 用得着的时候才送

    /// 没在用那台 Mac 时复制的，连读都不读；开始用的那一刻才送，哪怕是打开通道之前复制的。
    func testCopiesWaitUntilTheOtherMacIsInUse() async throws {
        let name = ClipboardMac.newName(), copy = LocalCopy(isWanted: false)
        ClipboardMac.use(name) { $0.replaceContents([(.string, Data("很早".utf8))]) }
        let (a, b) = try await makePair(sharing: name, localCopy: copy)
        try await a.pollSeveralTimes()
        XCTAssertNil(b.text)
        XCTAssertEqual(copy.status(at: a.changeCount), .pending)
        copy.isWanted = true
        a.sync.checkSoon()
        try await b.waitForText("很早")
        try await a.waitUntil("知道送到了") { copy.status(at: a.changeCount) == .settled }

        copy.isWanted = false
        let provider = LazyProvider()
        a.promise([.string], from: provider)
        try await a.pollSeveralTimes()
        XCTAssertEqual(provider.requests, 0)
        a.copy("用的时候又复制了一份")
        copy.isWanted = true
        try await b.waitForText("用的时候又复制了一份")
        try await b.waitForEvents([.received(bytes: 6), .received(bytes: 30)])
        try await a.waitForEvents([.sent(bytes: 6), .sent(bytes: 30)])
    }

    /// 通道断过一次：送到过的不能再送，会盖掉那边后来复制的；没送到的接着送。
    func testAReopenedChannelSendsOnlyWhatIsStillOwed() async throws {
        let name = ClipboardMac.newName(), copy = LocalCopy(isWanted: true)
        let (a, b) = try await makePair(sharing: name, localCopy: copy)
        a.copy("送到过")
        try await a.waitForEvents([.sent(bytes: 9)])
        a.channel.close()
        try await a.waitForEnd("断开")

        let (again, _) = try await makePair(sharing: name, localCopy: copy)
        try await again.pollSeveralTimes()
        XCTAssertEqual(again.events, [])
        again.channel.close()
        try await again.waitForEnd("又断开")
        _ = b

        a.copy("没送到")
        let (left, right) = try await makeChannels()
        let halfway = start(name, on: left, both, .test(), { .alwaysAllow }, localCopy: copy), silent = RawClipboardPeer(channel: right)
        try await silent.waitForOffer(of: 9)
        XCTAssertEqual(copy.status(at: a.changeCount), .pending)
        right.close()
        try await halfway.waitForEnd("半路断了")
        let (_, other) = try await makePair(sharing: name, localCopy: copy)
        try await other.waitForText("没送到")
        try await a.waitUntil("送到了") { copy.status(at: a.changeCount) == .settled }
    }

    /// 按 ⌘V 等不等，全看这里怎么说：没有要送的不能让人等，送不过去的不能当成送到了。
    func testWhatIsStillOwedIsKnownForEveryCopy() async throws {
        let copy = LocalCopy(isWanted: true), (a, b) = try await makePair(localCopy: copy)
        func becomes(_ status: LocalCopy.Status, _ what: String) async throws { try await a.waitUntil(what) { copy.status(at: a.changeCount) == status } }
        a.copy([(.png, Data(count: ClipboardContent.maxBytes + 1))])
        try await becomes(.blocked(.tooLarge), "太大")
        a.copy([(.string, Data("x".utf8)), (.init("org.nspasteboard.ConcealedType"), Data())])
        try await becomes(.blocked(.concealed), "密码")
        a.copy([(.pdf, Data([1]))])
        try await becomes(.blocked(nil), "认不出的类型")
        a.use { _ = $0.clearContents() }
        try await becomes(.settled, "清空了")
        a.use { _ = $0.writeObjects(["后来才写进来" as NSString]) }
        try await b.waitForText("后来才写进来")
        a.copy([(.string, Data("x".utf8)), (.init("com.apple.is-remote-clipboard"), Data())])
        try await becomes(.settled, "别的设备带来的")
        a.copy([(.string, Data("x".utf8)), (.writtenByPeaceDesk, Data())])
        try await becomes(.settled, "别的会话写进来的")
        b.copy("对方复制的")
        try await a.waitForText("对方复制的")
        try await becomes(.settled, "对方的内容")
    }

    /// 从那台的画面上拷下来的图片，不能又送回那台。人是要留着用的，剪贴板历史可以记。
    func testAPictureCopiedFromTheScreenStaysHere() async throws {
        let copy = LocalCopy(isWanted: true), (a, b) = try await makePair(localCopy: copy), png = Data([0x89, 0x50, 0x4E, 0x47])
        XCTAssertTrue(a.use { _ in NSPasteboard.placeCopiedPicture(png, on: a.name) })
        try await a.waitUntil("看过了") { copy.status(at: a.changeCount) == .settled }
        XCTAssertEqual(a.data(.png), png)
        XCTAssertTrue(NSPasteboard.PasteboardType.concealed.isDisjoint(with: a.types), "\(a.types)")
        a.copy("后来复制的")
        try await b.waitForText("后来复制的")
        XCTAssertEqual(b.events, [.received(bytes: Data("后来复制的".utf8).count)], "前面那张图没有送过来")
    }

    /// 还没送完，对方自己又复制了新的：没有什么要等了，粘贴出来的就该是它那份。

    func testANewerCopyOnTheOtherSideSettlesIt() async throws {
        let copy = LocalCopy(isWanted: true), (left, right) = try await makeChannels()
        let a = start(ClipboardMac.newName(), on: left, .init(sendsLocalChanges: true), .test(), { .alwaysAllow }, localCopy: copy), peer = RawClipboardPeer(channel: right)
        a.copy("旧")
        try await peer.waitForOffer(of: 3)
        XCTAssertEqual(copy.status(at: a.changeCount), .pending)
        try await peer.send(offer: [(.text, 1)], number: 10)
        try await a.waitUntil("不用等了") { copy.status(at: a.changeCount) == .settled }
        XCTAssertEqual(a.events, [])
    }

    /// 没在用的时候复制的，也比正在收的新，不能被盖掉。剪贴板管理器重写的不算，否则会把对方的内容又送回去。
    func testCopiesMadeWhileNotInUseStillCount() async throws {
        let copy = LocalCopy(isWanted: false), (left, right) = try await makeChannels(), half = ClipboardOffer.segmentBytes
        let a = start(ClipboardMac.newName(), on: left, both, .test(echo: 1), { .alwaysAllow }, localCopy: copy), peer = RawClipboardPeer(channel: right)
        try await peer.send(offer: [(.png, half * 2)], number: 10)
        try await peer.channel.send(.bytes(Data(count: half)))
        try await peer.waitForAcknowledgement()
        a.copy("本机")
        try await a.pollSeveralTimes()
        try await peer.channel.send(.bytes(Data(count: half)))
        try await peer.waitForAcknowledgement()
        try await a.pollSeveralTimes()
        XCTAssertEqual(a.text, "本机")

        try await peer.send(offer: [(.text, 3)], number: 11)
        try await peer.channel.send(.bytes(Data("旧".utf8)))
        try await a.waitForText("旧")
        a.copy("旧")
        try await a.waitUntil("认出是重写的") { copy.status(at: a.changeCount) == .settled }
        XCTAssertEqual(a.events, [.received(bytes: 3)])
    }

    /// 人看到提示去系统设置里放行以后，刚才那一份接着送，不用回去再复制一遍。
    func testACopyIsSentOnceAccessIsGranted() async throws {
        let access = Mutex(NSPasteboard.AccessBehavior.alwaysDeny), (a, b) = try await makePair(access: { access.withLock { $0 } })
        a.copy("等放行")
        try await a.waitForEvents([.skipped(.accessDenied)])
        try await a.pollSeveralTimes()
        XCTAssertEqual(a.events.count, 1)
        // 这期间对方复制的照样写得进来，不会一直被当成旧的。
        access.withLock { $0 = .alwaysAllow }
        try await b.waitForText("等放行")
        try await a.waitForEvents([.skipped(.accessDenied), .sent(bytes: 9)])
    }

    // MARK: 读取受阻

    /// 本应用自己的界面也在主线程上用剪贴板，例如按 ⌘V 时检查能不能粘贴。恰好撞上我们在读，也不能崩溃。
    func testReadingDoesNotCollideWithTheInterface() async throws {
        let name = ClipboardMac.newName()
        // 每次去读之前都会先看授权，让界面就在这一刻也去看。
        let (a, _) = try await makePair(sharing: name, access: {
            DispatchQueue.main.async {
                let pasteboard = NSPasteboard(name: name)
                _ = (pasteboard.types, pasteboard.data(forType: .string))
            }
            return .alwaysAllow
        })
        for round in 1...12 {
            a.copy([(.html, Data("<i>x</i>".utf8)), (.string, Data("x".utf8))])
            try await a.waitForEvents(Array(repeating: .sent(bytes: 9), count: round))
        }
    }

    /// 系统还会询问或已拒绝时，一次都不去读，否则每复制一次就弹一次窗。
    func testDeniedAccessIsReportedWithoutReading() async throws {
        let access = Mutex(NSPasteboard.AccessBehavior.ask), (a, b) = try await makePair(access: { access.withLock { $0 } }), provider = LazyProvider()
        a.promise([.string], from: provider)
        try await a.waitForEvents([.skipped(.accessDenied)])
        access.withLock { $0 = .alwaysDeny }
        a.promise([.string], from: provider)
        try await a.waitForEvents([.skipped(.accessDenied), .skipped(.accessDenied)])
        a.copy([(.fileURL, Data("file:///a".utf8))])
        try await a.waitForEvents(Array(repeating: .skipped(.accessDenied), count: 3))
        try await a.pollSeveralTimes()
        XCTAssertEqual(provider.requests, 0)
        XCTAssertEqual(a.events.count, 3, "同一份内容只报一次；有哪些类型也不去看，所以不会报成文件")
        // 用户在系统设置里改成允许，不用重连。
        for (index, allowed) in [NSPasteboard.AccessBehavior.alwaysAllow, .default].enumerated() {
            access.withLock { $0 = allowed }
            a.copy("第 \(index) 次")
            try await b.waitForText("第 \(index) 次")
        }
        // 写入不受这项授权限制。
        access.withLock { $0 = .alwaysDeny }
        b.copy("进来")
        try await a.waitForText("进来")
    }

    /// 第一次读取会弹窗，系统随即把状态改成「询问」。剩下的几种表示不能接着读，否则一次复制要弹好几次。
    func testFirstPromptIsNotRepeatedForEveryRepresentation() async throws {
        let access = Mutex(NSPasteboard.AccessBehavior.default), (a, _) = try await makePair(access: { access.withLock { $0 } })
        let provider = LazyProvider { access.withLock { $0 = .ask } }
        a.promise([.string, .html, .rtf], from: provider)
        try await a.waitForEvents([.skipped(.accessDenied)])
        XCTAssertEqual(provider.requests, 1)
        // 用户在弹窗里选了不允许：只有一种表示时读到的是空的，也要报出来，界面才好引导用户去改。
        access.withLock { $0 = .default }
        a.promise([.string], from: LazyProvider(content: nil) { access.withLock { $0 = .ask } })
        try await a.waitForEvents([.skipped(.accessDenied), .skipped(.accessDenied)])
    }

    /// 来源程序卡死，只丢那一次复制。期间两个方向照常，会话也能随时结束。
    func testStuckProviderCostsOnlyThatCopy() async throws {
        let (a, b) = try await makePair(timing: .test(readTimeout: 0.2)), stuck = LazyProvider(isStuck: true)
        defer { stuck.release() }
        a.promise([.string, .html, .rtf], from: stuck)
        try await a.waitForEvents([.skipped(.timedOut)])
        XCTAssertEqual(stuck.requests, 1)
        b.copy("进来")
        // 写进来之前不能去读 a 的文字，那会让测试自己卡在承诺着的内容上。
        try await a.waitForEvents([.skipped(.timedOut), .received(bytes: 6)])
        XCTAssertEqual(a.text, "进来")
        a.copy("出去")
        try await a.waitForEvents([.skipped(.timedOut), .received(bytes: 6), .sent(bytes: 6)])
        stuck.release()
        try await a.pollSeveralTimes()
        XCTAssertEqual(b.text, "出去", "迟到的内容不能再发出去")
        XCTAssertEqual(a.events.count, 3)
    }

    /// 放弃之后，那个线程等到了内容也要马上停手，不能接着读剩下的类型：来源程序每一种都可能再卡 120 秒。
    func testAbandonedReadStopsTouchingThePasteboard() async throws {
        let (a, _) = try await makePair(timing: .test(readTimeout: 0.1)), stuck = LazyProvider(isStuck: true)
        defer { stuck.release() }
        a.promise([.string, .html, .rtf], from: stuck)
        try await a.waitForEvents([.skipped(.timedOut)])
        stuck.release()
        try await a.pollSeveralTimes()
        XCTAssertEqual(stuck.requests, 1)
    }

    /// 来源程序先清空、过一会儿才写入，这中间变化计数不会再动。
    func testContentWrittenLongAfterTheClearIsStillNoticed() async throws {
        let (a, b) = try await makePair()
        a.use { _ = $0.clearContents() }
        try await a.pollSeveralTimes()
        a.use { _ = $0.writeObjects(["迟来的" as NSString]) }
        try await b.waitForText("迟来的")
    }

    /// 界面会在主线程上拨开关，剪贴板正忙也不能让它等。
    func testSwitchingNeverWaitsForThePasteboard() async throws {
        let (a, _) = try await makePair(), gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        ClipboardSync.queue(for: a.name).async { _ = gate.wait(timeout: .now() + 2) }
        let start = ContinuousClock.now
        for _ in 0..<50 {
            a.sync.setDirections(ClipboardDirections())
            a.sync.setDirections(both)
        }
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(1))
    }

    // MARK: 传到一半

    /// 对方收得慢，本机又复制了新的：放弃旧的，直接发新的，不排队。
    func testNewCopyReplacesAnUnfinishedTransfer() async throws {
        let (a, peer) = try await makeRawPair(), big = ClipboardContent.maxBytes
        a.copy([(.png, Data(repeating: 1, count: big))])
        try await peer.waitForOffer(of: big)
        a.copy("新的")
        let received = try await peer.waitForOffer(of: 6)
        XCTAssertLessThanOrEqual(received, 1 << 20, "对方一段都没确认，旧内容不能一直往路上放")
        try await peer.acknowledge(received / ClipboardOffer.segmentBytes)
        let next = try await peer.channel.receive()
        XCTAssertEqual(next, .bytes(Data("新的".utf8)))
        try await a.pollSeveralTimes()
        XCTAssertEqual(a.events, [], "对方还没确认，不算送到")
        try await peer.acknowledge(1)
        try await a.waitForEvents([.sent(bytes: 6)])
    }

    /// 关掉发送，正在发的立刻停；重新打开也不接着发。
    func testTurningSendingOffStopsTheTransfer() async throws {
        let (a, peer) = try await makeRawPair(), big = ClipboardContent.maxBytes
        a.copy([(.png, Data(repeating: 1, count: big))])
        try await peer.waitForOffer(of: big)
        for _ in 0..<4 { _ = try await peer.channel.receive() }
        a.sync.setDirections(ClipboardDirections())
        a.sync.setDirections(both)
        try await peer.acknowledge(4)
        try await a.pollSeveralTimes()
        a.copy("新")
        let received = try await peer.waitForOffer(of: 3)
        XCTAssertEqual(received, 0, "关掉之后，旧内容一段都不能再发")
    }

    /// 关掉接收，已经收了一半的不能写进来；对方之后复制的也只收不写，通道照常。
    func testTurningReceivingOffDropsTheTransfer() async throws {
        let (a, peer) = try await makeRawPair()
        a.copy("本机")
        try await peer.waitForOffer(of: 6)
        let half = ClipboardOffer.segmentBytes
        try await peer.send(offer: [(.png, half * 2)], number: 10)
        try await peer.channel.send(.bytes(Data(count: half)))
        try await a.pollSeveralTimes()
        a.sync.setDirections(ClipboardDirections(sendsLocalChanges: true))
        try await peer.channel.send(.bytes(Data(count: half)))
        try await peer.send(offer: [(.text, 1)], number: 11)
        try await peer.channel.send(.bytes(Data([0x41])))
        try await a.pollSeveralTimes()
        XCTAssertEqual(a.text, "本机")
        a.sync.setDirections(both)
        try await peer.send(offer: [(.text, 1)], number: 12)
        try await peer.channel.send(.bytes(Data([0x42])))
        try await a.waitForText("B")
    }

    // MARK: 对方不守规矩、会话结束

    func testMalformedDataDisconnectsAndIsReported() async throws {
        func offer(_ parts: String) -> ChannelFrame { .message(Data(#"{"revision":{"number":100,"origin":1},"parts":\#(parts)}"#.utf8)) }
        let half = ClipboardOffer.segmentBytes
        let attacks: [(String, [ChannelFrame])] = [
            ("声称 1 GB", [offer(#"[{"kind":"png","byteCount":1073741824}]"#)]),
            ("分段比清单长", [offer(#"[{"kind":"text","byteCount":3}]"#), .bytes(Data(count: 4))]),
            ("分段比清单短", [offer(#"[{"kind":"png","byteCount":\#(half * 2)}]"#), .bytes(Data(count: half - 1))]),
            ("收齐之后多出一段", [offer(#"[{"kind":"text","byteCount":1}]"#), .bytes(Data([0x41])), .bytes(Data([0x42]))]),
            ("没有清单", [.bytes(Data([1]))]),
            ("不是 JSON", [.message(Data([0xFF, 0x00]))]),
            ("多余的确认", [ClipboardExchange.acknowledgement, ClipboardExchange.acknowledgement]),
            ("文字不是 UTF-8", [offer(#"[{"kind":"text","byteCount":2}]"#), .bytes(Data([0xFF, 0xFE]))]),
        ]
        for (name, frames) in attacks {
            let (a, peer) = try await makeRawPair()
            a.copy("原样")
            try await peer.waitForOffer(of: 6)
            for frame in frames { try? await peer.channel.send(frame) }
            try await a.waitForEnd(name)
            XCTAssertTrue(a.channel.isClosed, name)
            XCTAssertTrue(a.events.contains { if case .failed(.malformed) = $0 { true } else { false } }, "\(name)：\(a.events)")
            if name != "收齐之后多出一段" { XCTAssertEqual(a.text, "原样", name) }
            await peer.waitForDisconnect()
        }
    }

    func testRunReturnsWhenTheOtherSideDisconnects() async throws {
        let (a, b) = try await makePair()
        a.channel.close()
        try await a.waitForEnd("自己关闭")
        try await b.waitForEnd("对方关闭")
        XCTAssertEqual(a.events + b.events, [], "正常断开不算出错")

        let (left, _) = try await makeChannels()
        left.close()
        try await start(ClipboardMac.newName(), on: left, both, .test(), { .alwaysAllow }).waitForEnd("一开始就断着")
    }

    /// 来源程序卡着、内容发到一半时取消，也要马上返回并关掉通道。
    func testCancellationReturnsPromptlyEvenWhenBusy() async throws {
        let (a, b) = try await makePair(timing: .test(readTimeout: 3)), stuck = LazyProvider(isStuck: true)
        defer { stuck.release() }
        a.promise([.string], from: stuck)
        try await a.waitUntil("开始读") { stuck.requests == 1 }
        a.running.cancel()
        try await a.waitForEnd("读取卡着", within: 2)
        XCTAssertTrue(a.channel.isClosed)
        try await b.waitForEnd("对方随之结束")

        let (c, peer) = try await makeRawPair()
        c.copy([(.png, Data(count: ClipboardContent.maxBytes))])
        try await peer.waitForOffer(of: ClipboardContent.maxBytes)
        c.running.cancel()
        try await c.waitForEnd("发送途中", within: 2)
    }

    /// 剪贴板正忙时收齐了内容，随后会话结束：轮到写的时候不能再动剪贴板。
    func testNothingIsWrittenAfterTheSessionEnds() async throws {
        let (a, peer) = try await makeRawPair(), gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        a.copy("本机")
        try await peer.waitForOffer(of: 6)
        ClipboardSync.queue(for: a.name).async { gate.wait() }
        try await peer.send(offer: [(.text, 1)], number: 10)
        try await peer.channel.send(.bytes(Data([0x41])))
        try await Task.sleep(for: .milliseconds(100))
        peer.channel.close()
        try await a.waitForEnd("断开")
        gate.signal()
        try await a.pollSeveralTimes()
        XCTAssertEqual(a.text, "本机")
    }

    /// 用公开的初始化方法和默认的节奏走一遍。结束后不能留下还在轮询的定时器，也不能留下对象。
    func testNothingIsLeftBehindAfterTheSession() async throws {
        let (left, right) = try await makeChannels(), names = [ClipboardMac.newName(), ClipboardMac.newName()]
        defer { for name in names { ClipboardMac.use(name) { $0.releaseGlobally() } } }
        func runSession() async throws -> () -> Bool {
            let syncs = zip([left, right], names).map { ClipboardSync(channel: $0, pasteboard: $1, directions: both) { _ in } }
            let running = syncs.map { sync in Task { await sync.run() } }
            ClipboardMac.use(names[0]) { $0.replaceContents([(.string, Data("默认".utf8))]) }
            let deadline = ContinuousClock.now + .seconds(5)
            while ClipboardMac.use(names[1], { $0.string(forType: .string) }) != "默认", ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertEqual(ClipboardMac.use(names[1]) { $0.string(forType: .string) }, "默认")
            left.close()
            for task in running { await task.value }
            return { [weak first = syncs[0], weak second = syncs[1]] in first == nil && second == nil }
        }
        let isReleased = try await runSession(), deadline = ContinuousClock.now + .seconds(5)
        while !isReleased(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(isReleased())
    }

    // MARK: 搭建

    private func makePair(_ directions: ClipboardDirections? = nil, sharing name: NSPasteboard.Name = ClipboardMac.newName(), timing: ClipboardSync.Timing = .test(),
                          access: @escaping @Sendable () -> NSPasteboard.AccessBehavior = { .alwaysAllow }, localCopy: LocalCopy? = nil,
                          onLocalCopy: (@Sendable (LocalFiles?) -> FileCopy?)? = nil) async throws -> (ClipboardMac, ClipboardMac) {
        let (left, right) = try await makeChannels()
        return (start(name, on: left, directions ?? both, timing, access, localCopy: localCopy, onLocalCopy: onLocalCopy), start(ClipboardMac.newName(), on: right, both, timing, { .alwaysAllow }))
    }

    /// 另一端由测试直接收发，用来扮演不守规矩或很慢的对方。
    private func makeRawPair(timing: ClipboardSync.Timing = .test(), localCopy: LocalCopy? = nil,
                             onLocalCopy: (@Sendable (LocalFiles?) -> FileCopy?)? = nil) async throws -> (ClipboardMac, RawClipboardPeer) {
        let (left, right) = try await makeChannels()
        // 等不到想要的数据时，让测试失败而不是一直挂着。
        let watchdog = Task {
            try await Task.sleep(for: .seconds(15))
            right.close()
        }
        addTeardownBlock { watchdog.cancel() }
        return (start(ClipboardMac.newName(), on: left, both, timing, { .alwaysAllow }, localCopy: localCopy, onLocalCopy: onLocalCopy), RawClipboardPeer(channel: right))
    }

    private func start(_ name: NSPasteboard.Name, on channel: SecureChannel, _ directions: ClipboardDirections, _ timing: ClipboardSync.Timing,
                       _ access: @escaping @Sendable () -> NSPasteboard.AccessBehavior, localCopy: LocalCopy? = nil,
                       onLocalCopy: (@Sendable (LocalFiles?) -> FileCopy?)? = nil) -> ClipboardMac {
        let mac = ClipboardMac(name: name, channel: channel, directions: directions, localCopy: localCopy, onLocalCopy: onLocalCopy, timing: timing, access: access)
        addTeardownBlock { await mac.tearDown() }
        return mac
    }

    private func makeChannels() async throws -> (SecureChannel, SecureChannel) {
        let controller = try DeviceIdentity.temporary(), host = try DeviceIdentity.temporary(), peers = try PeerStore(url: nil), accepted = Mutex<SecureChannel?>(nil)
        try peers.add(PairedPeer(id: controller.id, name: "controller", certificate: controller.certificate))
        let listener = try SecureListener.session(port: freePort(), loopbackOnly: true, identity: host.issueConnectionIdentity(validFor: 3_600), peers: peers)
        let port = try await listener.start(onChannel: { channel in accepted.withLock { $0 = channel } })
        addTeardownBlock { listener.stop() }
        let left = try await SecureChannel.connect(to: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!), as: controller.issueConnectionIdentity(validFor: 3_600),
                                                   host: PairedPeer(id: host.id, name: "host", certificate: host.certificate))
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if let right = accepted.withLock({ $0 }) { return (left, right) }
            try await Task.sleep(for: .milliseconds(2))
        }
        throw LinkError.timedOut
    }
}

private extension ClipboardSync.Timing {
    static func test(poll: Double = 0.01, readTimeout: Double = 5, echo: Double = 0.2) -> Self { Self(poll: poll, settle: 0.005, readTimeout: readTimeout, echo: echo) }
}

/// 测试里的一台 Mac：一块命名剪贴板，加上正在运行的同步。
///
/// 测试也用 NSPasteboard 读，同名的它是同一个实例，两个线程同时读会崩溃，所以一律在同步所用的队列上访问。
private final class ClipboardMac: Sendable {
    let name: NSPasteboard.Name, channel: SecureChannel, sync: ClipboardSync, running: Task<Void, Never>
    private let recorded: ClipboardLog, isRunning: ClipboardFlag

    init(name: NSPasteboard.Name, channel: SecureChannel, directions: ClipboardDirections, localCopy: LocalCopy?, onLocalCopy: (@Sendable (LocalFiles?) -> FileCopy?)?,
         timing: ClipboardSync.Timing, access: @escaping @Sendable () -> NSPasteboard.AccessBehavior) {
        let recorded = ClipboardLog(), isRunning = ClipboardFlag()
        let sync = ClipboardSync(channel: channel, pasteboard: name, directions: directions, localCopy: localCopy, timing: timing, accessBehavior: { _ in access() },
                                 onLocalCopy: onLocalCopy) { recorded.append($0) }
        self.name = name
        self.channel = channel
        self.sync = sync
        self.recorded = recorded
        self.isRunning = isRunning
        running = Task {
            await sync.run()
            isRunning.lower()
        }
    }

    static func newName() -> NSPasteboard.Name { NSPasteboard.Name("peacedesk-test-\(UUID().uuidString)") }

    static func use<Value>(_ name: NSPasteboard.Name, _ body: (NSPasteboard) -> Value) -> Value {
        ClipboardSync.queue(for: name).sync { body(NSPasteboard(name: name)) }
    }

    func use<Value>(_ body: (NSPasteboard) -> Value) -> Value { Self.use(name, body) }

    var events: [ClipboardEvent] { recorded.events }
    var text: String? { use { $0.string(forType: .string) } }
    var types: [NSPasteboard.PasteboardType] { use { $0.types ?? [] } }
    var changeCount: Int { use { $0.changeCount } }
    func data(_ type: NSPasteboard.PasteboardType) -> Data? { use { $0.data(forType: type) } }

    // 以下是「用户在这台 Mac 上复制」。

    func copy(_ text: String) { copy([(.string, Data(text.utf8))]) }

    func copy(_ parts: [(NSPasteboard.PasteboardType, Data)]) { use { $0.replaceContents(parts) } }

    /// 一次复制好几项，每项各有几种表示。
    func copy(_ items: [[(NSPasteboard.PasteboardType, Data)]]) {
        use { pasteboard in
            pasteboard.clearContents()
            XCTAssertTrue(pasteboard.writeObjects(items.map { parts in
                let item = NSPasteboardItem()
                for (type, data) in parts { item.setData(data, forType: type) }
                return item
            }))
        }
    }

    /// 内容先承诺着，被要时才给。
    func promise(_ types: [NSPasteboard.PasteboardType], from provider: LazyProvider, alongside parts: [(NSPasteboard.PasteboardType, Data)] = []) {
        use { $0.replaceContents(parts, promising: types, from: provider) }
    }

    // 以下是等待。

    /// 留出好几轮轮询的时间，用来证明「没有发生」。
    func pollSeveralTimes() async throws { try await Task.sleep(for: .milliseconds(60)) }

    func waitUntil(_ what: String, within seconds: Double = 5, file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail("等不到：\(what)。事件 \(events)", file: file, line: line)
                throw LinkError.timedOut
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func waitFor(_ what: String, file: StaticString = #filePath, line: UInt = #line, _ condition: (NSPasteboard) -> Bool) async throws {
        try await waitUntil(what, file: file, line: line) { use(condition) }
    }

    func waitForText(_ text: String, file: StaticString = #filePath, line: UInt = #line) async throws {
        try await waitUntil("文字「\(text)」", file: file, line: line) { self.text == text }
    }

    func waitForEvents(_ expected: [ClipboardEvent], file: StaticString = #filePath, line: UInt = #line) async throws {
        try await waitUntil("事件 \(expected)", file: file, line: line) { events.count >= expected.count }
        XCTAssertEqual(events, expected, file: file, line: line)
    }

    func waitForEnd(_ what: String, within seconds: Double = 5, file: StaticString = #filePath, line: UInt = #line) async throws {
        try await waitUntil("\(what)之后 run 返回", within: seconds, file: file, line: line) { !isRunning.isUp }
    }

    func tearDown() async {
        running.cancel()
        await running.value
        use { $0.releaseGlobally() }
    }
}

private extension NSPasteboard {
    func replaceContents(_ parts: [(PasteboardType, Data)] = [], promising types: [PasteboardType] = [], from provider: LazyProvider? = nil) {
        let item = NSPasteboardItem()
        if let provider { item.setDataProvider(provider, forTypes: types) }
        for (type, data) in parts { item.setData(data, forType: type) }
        clearContents()
        XCTAssertTrue(writeObjects([item]))
    }
}

private final class ClipboardLog: Sendable {
    private let recorded = Mutex<[ClipboardEvent]>([])
    var events: [ClipboardEvent] { recorded.withLock { $0 } }
    func append(_ event: ClipboardEvent) { recorded.withLock { $0.append(event) } }
}

/// 记下每次复制带了哪些文件，并替它们编号。
private final class PickedRecorder: Sendable {
    private let state = Mutex<(files: [[String]], copies: [FileCopy], wasClearedLast: Bool)>(([], [], false))
    var files: [[String]] { state.withLock { $0.files } }
    var copies: [FileCopy] { state.withLock { $0.copies } }
    var wasClearedLast: Bool { state.withLock { $0.wasClearedLast } }

    func record(_ files: LocalFiles?) -> FileCopy? {
        state.withLock { state in
            state.wasClearedLast = files == nil
            guard let files else { return nil }
            let copy = FileCopy(id: UUID(), count: files.urls.count, bytes: files.bytes)
            state.files.append(files.urls.map(\.path))
            state.copies.append(copy)
            return copy
        }
    }
}

private final class ClipboardFlag: Sendable {
    private let value = Mutex(true)
    var isUp: Bool { value.withLock { $0 } }
    func lower() { value.withLock { $0 = false } }
}

/// 被要时才给内容的来源程序，可以卡住不答。
private final class LazyProvider: NSObject, NSPasteboardItemDataProvider, Sendable {
    private let content: String?, count = Mutex(0), isStuck: Mutex<Bool>, gate = DispatchSemaphore(value: 0), whenAsked: @Sendable () -> Void

    init(content: String? = "迟到的内容", isStuck: Bool = false, whenAsked: @escaping @Sendable () -> Void = {}) {
        self.content = content
        self.isStuck = Mutex(isStuck)
        self.whenAsked = whenAsked
    }

    var requests: Int { count.withLock { $0 } }

    func release() {
        if isStuck.withLock({ let was = $0; $0 = false; return was }) { gate.signal() }
    }

    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        count.withLock { $0 += 1 }
        if isStuck.withLock({ $0 }) { gate.wait() }
        whenAsked()
        if let content { item.setString(content, forType: type) }
    }
}

/// 直接在通道上收发的对方。
private struct RawClipboardPeer {
    let channel: SecureChannel

    /// 一直收到大小为 `byteCount` 的清单为止，返回在它之前收到多少内容。
    @discardableResult
    func waitForOffer(of byteCount: Int) async throws -> Int {
        var received = 0
        while let frame = try await channel.receive() {
            switch frame {
            case ClipboardExchange.acknowledgement: break
            case .bytes(let segment): received += segment.count
            case .message(let message): if try ClipboardOffer(message: message).parts.map(\.byteCount) == [byteCount] { return received }
            }
        }
        throw LinkError.closed
    }

    /// 等到下一个确认，中间说了别的不管。
    func waitForAcknowledgement() async throws {
        while let frame = try await channel.receive() {
            if frame == ClipboardExchange.acknowledgement { return }
        }
        throw LinkError.closed
    }

    func acknowledge(_ count: Int) async throws {
        for _ in 0..<count { try await channel.send(ClipboardExchange.acknowledgement) }
    }

    func send(offer parts: [(ClipboardContent.Kind, Int)], number: UInt64) async throws {
        let content = ClipboardContent(parts: parts.map { .init(kind: $0.0, data: Data(count: $0.1)) })
        try await channel.send(json: ClipboardOffer(revision: .init(number: number, origin: 1), content: content))
    }

    func waitForDisconnect() async {
        while let frame = try? await channel.receive() { _ = frame }
    }
}

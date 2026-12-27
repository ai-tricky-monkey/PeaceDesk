import PeaceDeskCore
import PeaceDeskLink
import XCTest
@testable import PeaceDeskShare

/// 纯逻辑：清单和分段的核对，路上放多少，以及两边同时复制时听谁的。
final class ClipboardExchangeTests: XCTestCase {
    private let both = ClipboardDirections(sendsLocalChanges: true, appliesRemoteChanges: true)
    private let acknowledgement = ClipboardExchange.acknowledgement

    private func exchange(_ directions: ClipboardDirections, origin: UInt64 = 1) -> ClipboardExchange {
        var exchange = ClipboardExchange(origin: origin)
        exchange.setDirections(directions)
        return exchange
    }

    // MARK: 来自网络的清单

    func testOfferSurvivesTheWire() throws {
        let content = ClipboardContent(parts: [.init(kind: .html, data: Data("<b>你好</b>".utf8)), .init(kind: .text, data: Data("你好".utf8))])
        let offer = ClipboardOffer(revision: .init(number: 7, origin: .max), content: content)
        XCTAssertEqual(try ClipboardOffer(message: JSONEncoder().encode(offer)), offer)
    }

    func testImpossibleOffersAreRejected() {
        let limit = ClipboardContent.maxBytes
        let claims: [(String, String)] = [
            ("一种表示 1 GB", #"[{"kind":"png","byteCount":1073741824}]"#),
            ("加起来超过上限", #"[{"kind":"png","byteCount":\#(limit)},{"kind":"text","byteCount":1}]"#),
            ("相加会溢出", #"[{"kind":"png","byteCount":9223372036854775807},{"kind":"text","byteCount":9223372036854775807}]"#),
            ("负数", #"[{"kind":"text","byteCount":-1}]"#),
            ("空的表示", #"[{"kind":"text","byteCount":0}]"#),
            ("同一种表示给了两份", #"[{"kind":"text","byteCount":1},{"kind":"text","byteCount":1}]"#),
            ("不认识的表示", #"[{"kind":"file","byteCount":1}]"#),
            ("什么都没有", "[]"),
        ]
        for (name, parts) in claims {
            XCTAssertThrowsError(try ClipboardOffer(message: Data(#"{"revision":{"number":1,"origin":1},"parts":\#(parts)}"#.utf8)), name)
        }
        XCTAssertThrowsError(try ClipboardOffer(message: Data(#"{"revision":{"number":18446744073709551615,"origin":1},"parts":[{"kind":"text","byteCount":1}]}"#.utf8)), "编号到顶，本机再加一就会溢出")
        for garbage in ["", "{}", "null", "[[[[", String(repeating: "[", count: 100_000)] {
            XCTAssertThrowsError(try ClipboardOffer(message: Data(garbage.utf8)))
        }
        let largest = #"{"revision":{"number":1,"origin":1},"parts":[{"kind":"png","byteCount":\#(limit)}]}"#
        XCTAssertNoThrow(try ClipboardOffer(message: Data(largest.utf8)), "正好到上限可以")
        XCTAssertThrowsError(try ClipboardOffer(message: Data((largest + String(repeating: " ", count: 1 << 20)).utf8)), "清单本身长得离谱")
    }

    // MARK: 分段和确认

    private func offer(_ parts: [(ClipboardContent.Kind, Int)], number: UInt64 = 1, origin: UInt64 = 2) throws -> ChannelFrame {
        let content = ClipboardContent(parts: parts.map { .init(kind: $0.0, data: Data(repeating: 0x41, count: $0.1)) })
        return .message(try JSONEncoder().encode(ClipboardOffer(revision: .init(number: number, origin: origin), content: content)))
    }

    func testSegmentsAreReassembledInOrder() throws {
        let segment = ClipboardOffer.segmentBytes
        let content = ClipboardContent(parts: [
            .init(kind: .png, data: Data((0..<segment * 2 + 5).map { UInt8(truncatingIfNeeded: $0 &* 31) })),
            .init(kind: .text, data: Data("文字".utf8)),
        ])
        var sender = exchange(both), receiver = exchange(both, origin: 2), sizes: [Int] = []
        sender.publish(content)
        while let frame = try sender.nextFrame() {
            if case .bytes(let segment) = frame { sizes.append(segment.count) }
            XCTAssertNil(receiver.takeReceived())
            XCTAssertEqual(try receiver.receive(frame), sizes.count == 4 ? .readyToWrite : nil)
        }
        XCTAssertEqual(sizes, [segment, segment, 5, 6])
        XCTAssertEqual(receiver.takeReceived(), content)
        XCTAssertNil(receiver.takeReceived(), "一份只能取走一次")
    }

    func testSegmentsThatDoNotMatchTheOfferAreRejected() throws {
        let segment = ClipboardOffer.segmentBytes
        for (name, lengths) in [("太长", [11]), ("太短", [9]), ("空段", [0]), ("收齐之后还有", [10, 1])] {
            var receiver = exchange(both)
            _ = try receiver.receive(offer([(.text, 10)]))
            XCTAssertThrowsError(try lengths.forEach { _ = try receiver.receive(.bytes(Data(count: $0))) }, name)
        }
        var receiver = exchange(both)
        XCTAssertThrowsError(try receiver.receive(.bytes(Data([1]))), "没有清单就来了内容")
        _ = try receiver.receive(offer([(.png, segment + 10)]))
        XCTAssertThrowsError(try receiver.receive(.bytes(Data(count: segment - 1))), "中间的段必须是满的")
        // 开关关着时内容不要，但长度照样核对。
        var closed = exchange(ClipboardDirections())
        _ = try closed.receive(offer([(.text, 10)]))
        XCTAssertThrowsError(try closed.receive(.bytes(Data(count: 11))))
    }

    func testTextThatIsNotUTF8IsRejected() throws {
        var receiver = exchange(both)
        _ = try receiver.receive(offer([(.text, 2)]))
        XCTAssertThrowsError(try receiver.receive(.bytes(Data([0xFF, 0xFE]))))
    }

    /// 通道自己能攒下十几 MB。不等确认就一直发，慢网上旧内容占着队，想放弃也来不及。
    func testOnlyAFewSegmentsAreUnderWayAtATime() throws {
        let size = ClipboardOffer.segmentBytes * 5 + 1
        var sender = exchange(both), sent = 0
        XCTAssertThrowsError(try sender.receive(acknowledgement), "什么都没发，却来了确认")
        sender.publish(ClipboardContent(parts: [.init(kind: .png, data: Data(count: size))]))
        guard case .message? = try sender.nextFrame() else { return XCTFail("先发清单") }
        while case .bytes(let segment)? = try sender.nextFrame() { sent += segment.count }
        XCTAssertEqual(sent, 1 << 20)
        for remaining in [ClipboardOffer.segmentBytes, 1] {
            XCTAssertNil(try sender.receive(acknowledgement))
            XCTAssertEqual(try sender.nextFrame(), .bytes(Data(count: remaining)), "来一个确认，放行一段")
            XCTAssertNil(try sender.nextFrame())
        }
        for _ in 0..<3 { XCTAssertNil(try sender.receive(acknowledgement)) }
        XCTAssertEqual(try sender.receive(acknowledgement), .delivered(bytes: size), "最后一段也确认了才算送到")
        XCTAssertThrowsError(try sender.receive(acknowledgement))
    }

    /// 不要的内容也得确认，否则对方一直等着。要的内容等写进剪贴板才确认最后一段，对方据此知道可以粘贴了。
    func testEverySegmentIsAcknowledgedOnceHandled() throws {
        for directions in [both, ClipboardDirections()] {
            var receiver = exchange(directions)
            _ = try receiver.receive(offer([(.text, 1), (.html, 1)]))
            XCTAssertNil(try receiver.nextFrame(), "清单不用确认")
            XCTAssertNil(try receiver.receive(.bytes(Data([0x41]))))
            XCTAssertEqual(try receiver.nextFrame(), acknowledgement)
            if try receiver.receive(.bytes(Data([0x41]))) == .readyToWrite {
                XCTAssertNil(try receiver.nextFrame(), "还没写")
                receiver.finishWriting()
            }
            XCTAssertEqual(try receiver.nextFrame(), acknowledgement)
            XCTAssertNil(try receiver.nextFrame())
        }
    }

    /// 不等确认就一直发，不管是一大份还是许多小份，都不能在本机越攒越多。
    func testFloodingIsRejected() throws {
        let segment = Data(count: ClipboardOffer.segmentBytes)
        var receiver = exchange(both)
        _ = try receiver.receive(offer([(.png, segment.count * 5)]))
        for _ in 0..<4 { XCTAssertNil(try receiver.receive(.bytes(segment))) }
        XCTAssertThrowsError(try receiver.receive(.bytes(segment)))

        receiver = exchange(both)
        for number in 1...5 {
            _ = try receiver.receive(offer([(.text, 1)], number: UInt64(number)))
            if number == 5 {
                XCTAssertThrowsError(try receiver.receive(.bytes(Data([0x41]))))
            } else {
                XCTAssertEqual(try receiver.receive(.bytes(Data([0x41]))), .readyToWrite)
            }
        }
    }

    // MARK: 听谁的

    private func text(_ value: String) -> ClipboardContent { ClipboardContent(parts: [.init(kind: .text, data: Data(value.utf8))]) }

    /// 几乎同时复制：两份内容在路上交错。两边必须留下同一份，不能互换。
    func testCrossingCopiesHaveOneWinner() throws {
        var a = exchange(both, origin: 1), b = exchange(both, origin: 2)
        a.publish(text("A"))
        b.publish(text("B"))
        let offerA = try XCTUnwrap(a.nextFrame()), offerB = try XCTUnwrap(b.nextFrame())
        XCTAssertNil(try b.receive(offerA))
        XCTAssertEqual(try b.nextFrame(), .bytes(Data("B".utf8)), "赢的一方要把自己的发完")
        XCTAssertNil(try a.receive(offerB))
        XCTAssertNil(try a.nextFrame(), "输的一方不用再发")
        XCTAssertEqual(try a.receive(.bytes(Data("B".utf8))), .readyToWrite)
        XCTAssertEqual(a.takeReceived(), text("B"))
    }

    /// 输的那份可能已经整份在路上，到了也不能写。
    func testLosingCopyThatWasAlreadySentIsNotWritten() throws {
        var winner = exchange(both, origin: 2)
        winner.publish(text("B"))
        _ = try winner.receive(offer([(.text, 1)], origin: 1))
        XCTAssertNil(try winner.receive(.bytes(Data([0x41]))))
        XCTAssertNil(winner.takeReceived())
    }

    /// 发到一半本机又复制了新的：下一段就是新清单，路上再挤也不等；旧的一段都不再发。
    func testNewCopyReplacesTheOneBeingSent() throws {
        var a = exchange(both)
        a.publish(ClipboardContent(parts: [.init(kind: .png, data: Data(count: ClipboardContent.maxBytes))]))
        while try a.nextFrame() != nil {}
        a.publish(text("中间"))
        a.publish(text("新"))
        guard case .message(let message)? = try a.nextFrame() else { return XCTFail("新清单要立刻发") }
        XCTAssertEqual(try ClipboardOffer(message: message).parts, [.init(kind: .text, byteCount: 3)])
        XCTAssertNil(try a.nextFrame(), "路上还满着")
        XCTAssertNil(try a.receive(acknowledgement))
        XCTAssertEqual(try a.nextFrame(), .bytes(Data("新".utf8)))
        for _ in 0..<3 { XCTAssertNil(try a.receive(acknowledgement), "确认的是旧内容") }
        XCTAssertEqual(try a.receive(acknowledgement), .delivered(bytes: 3))
    }

    /// 对方内容还没收完，本机又复制了新的：以新的为准，剩下的几段照收但不要。
    func testLocalCopySupersedesATransferInProgress() throws {
        var a = exchange(both, origin: 9), b = exchange(both, origin: 1)
        a.publish(text("旧") + .init(kind: .html, data: Data("旧".utf8)))
        let offer = try XCTUnwrap(a.nextFrame()), first = try XCTUnwrap(a.nextFrame()), second = try XCTUnwrap(a.nextFrame())
        XCTAssertNil(try b.receive(offer))
        XCTAssertNil(try b.receive(first))
        b.publish(text("新"))
        XCTAssertNil(try b.receive(second))
        XCTAssertNil(b.takeReceived())
        while let frame = try b.nextFrame() { if try a.receive(frame) == .readyToWrite { break } }
        XCTAssertEqual(a.takeReceived(), text("新"))
    }

    /// 本机又复制了不能发的内容：正在收的比它旧，不能再写；正在发的没有别的可以取代，照发。
    func testUnsendableLocalCopyCancelsOnlyWhatIsComingIn() throws {
        var a = exchange(both)
        _ = try a.receive(offer([(.text, 1)]))
        a.keepLocalCopy()
        XCTAssertNil(try a.receive(.bytes(Data([0x41]))))
        XCTAssertNil(a.takeReceived())
        XCTAssertEqual(try a.nextFrame(), acknowledgement)
        a.publish(text("甲"))
        _ = try a.nextFrame()
        a.keepLocalCopy()
        XCTAssertEqual(try a.nextFrame(), .bytes(Data("甲".utf8)))
    }

    /// 没能发过去，对方也要知道，否则粘贴出来的还是旧内容，不知道哪里不对。
    func testTheOtherSideIsToldWhyACopyDidNotArrive() throws {
        var a = exchange(both, origin: 1), b = exchange(both, origin: 2)
        for reason in [ClipboardEvent.SkipReason.tooLarge, .files, .accessDenied, .timedOut] {
            a.keepLocalCopy(skipping: reason)
            XCTAssertEqual(try b.receive(XCTUnwrap(a.nextFrame())), .skippedByPeer(reason))
            XCTAssertNil(try a.nextFrame(), "只说一次")
        }
        a.keepLocalCopy(skipping: .concealed)
        XCTAssertNil(try a.nextFrame(), "刚复制了密码，不能说")

        // 还没说出口，情况就变了。
        a.keepLocalCopy(skipping: .files)
        a.publish(text("新"))
        XCTAssertNil(try b.receive(XCTUnwrap(a.nextFrame())))
        XCTAssertEqual(try b.receive(XCTUnwrap(a.nextFrame())), .readyToWrite)
        a.keepLocalCopy(skipping: .files)
        a.setDirections(ClipboardDirections(appliesRemoteChanges: true))
        a.setDirections(both)
        XCTAssertNil(try a.nextFrame())
    }

    // MARK: 文件

    /// 只说编号、个数和大小。旧版收到的和以前一样：没有发过去，是文件。
    func testCopiedFilesAreAnnounced() throws {
        struct OlderNotice: Decodable { var skipped: ClipboardEvent.SkipReason }
        var a = exchange(both, origin: 1), b = exchange(both, origin: 2)
        for copy in [FileCopy(id: UUID(), count: 3, bytes: 1 << 40), FileCopy(id: UUID(), count: .max, bytes: nil)] {
            a.keepLocalCopy(skipping: .files, copy: copy)
            guard case .message(let message)? = try a.nextFrame() else { return XCTFail("什么都没说") }
            XCTAssertLessThan(message.count, ClipboardOffer.maxMessageBytes, "再长旧版就会断开")
            XCTAssertEqual(try JSONDecoder().decode(OlderNotice.self, from: message).skipped, .files)
            XCTAssertEqual(try b.receive(.message(message)), .filesCopiedByPeer(copy))
            XCTAssertNil(try exchange(ClipboardDirections(sendsLocalChanges: true)).receiving(.message(message)), "没打开接收")
        }
        for claim in [#"{"skipped":"files"}"#, #"{"skipped":"files","copy":{"id":"\#(UUID())","count":0}}"#, #"{"skipped":"files","copy":{"id":"\#(UUID())","count":1,"bytes":-1}}"#] {
            XCTAssertEqual(try b.receive(.message(Data(claim.utf8))), .skippedByPeer(.files), claim)
        }
    }

    /// 文件走另一条通道，和剪贴板没有先后：之前那份还有一部分在路上时，文件要等它处理完，不然会被它盖掉。
    func testFilesWaitForWhatIsStillUnderWay() throws {
        var a = exchange(both)
        a.publish(ClipboardContent(parts: [.init(kind: .png, data: Data(count: ClipboardOffer.segmentBytes * 3))]))
        for _ in 0..<3 { XCTAssertNotNil(try a.nextFrame(), "清单和前两段") }
        _ = try a.receive(offer([(.text, 1)]))
        XCTAssertFalse(a.retireContent())
        XCTAssertNil(try a.nextFrame(), "没发的不用再发")
        XCTAssertNil(try a.receive(acknowledgement))
        XCTAssertFalse(a.retireContent())
        XCTAssertNil(try a.receive(acknowledgement), "没送完的不能说送到了")
        XCTAssertTrue(a.retireContent())
        XCTAssertNil(try a.receive(.bytes(Data([0x41]))))
        XCTAssertNil(a.takeReceived(), "文件比正在收的新")
    }

    /// 只开一个方向时，没发出去的本机内容不能参与比较，否则对方之后复制的会被当成旧的。
    func testOneWaySyncNeverMistakesRemoteCopiesForStale() throws {
        var sender = exchange(ClipboardDirections(sendsLocalChanges: true), origin: 1)
        var receiver = exchange(ClipboardDirections(appliesRemoteChanges: true), origin: 2)
        for round in 0..<5 {
            for _ in 0..<3 { receiver.publish(text("本机")) }
            sender.publish(text("第 \(round) 次"))
            while let frame = try sender.nextFrame() { _ = try receiver.receive(frame) }
            XCTAssertEqual(receiver.takeReceived(), text("第 \(round) 次"))
            receiver.finishWriting()
            while let frame = try receiver.nextFrame() { _ = try sender.receive(frame) }
        }
        // 反过来打开另一个方向，也要接得上。
        receiver.setDirections(both)
        sender.setDirections(both)
        receiver.publish(text("回答"))
        while let frame = try receiver.nextFrame() { _ = try sender.receive(frame) }
        XCTAssertEqual(sender.takeReceived(), text("回答"))
    }

    func testTurningASwitchOffInvalidatesWhatIsUnderWay() throws {
        var a = exchange(both, origin: 1), b = exchange(both, origin: 2)
        a.publish(text("机密") + .init(kind: .html, data: Data("机密".utf8)))
        _ = try b.receive(XCTUnwrap(a.nextFrame()))
        _ = try b.receive(XCTUnwrap(a.nextFrame()))
        a.setDirections(ClipboardDirections(appliesRemoteChanges: true))
        XCTAssertNil(try a.nextFrame())
        a.setDirections(both)
        XCTAssertNil(try a.nextFrame(), "重新打开也不能把关掉之前的内容发出去")
        XCTAssertNil(try a.receive(XCTUnwrap(b.nextFrame())), "已经发出的那段照样会被确认")

        _ = try b.receive(offer([(.text, 1)], number: 9))
        XCTAssertEqual(try b.receive(.bytes(Data([0x41]))), .readyToWrite)
        b.setDirections(ClipboardDirections(sendsLocalChanges: true))
        b.setDirections(both)
        XCTAssertNil(b.takeReceived(), "收齐了还没写，开关关过就不写")
    }

    /// 随机交错：复制、轮询、发送、送达、写入以任意顺序发生，最后两边必须相同，而且不会越来越多。
    func testAnyInterleavingConverges() throws {
        var random = SplitMix(state: 20_261_226)
        for run in 0..<3_000 {
            let macs = [SimulatedMac(origin: 1, directions: both), SimulatedMac(origin: 2, directions: both)]
            var copies = 0
            for _ in 0..<Int.random(in: 5...80, using: &random) {
                let index = Int.random(in: 0...1, using: &random)
                switch Int.random(in: 0..<10, using: &random) {
                case 0:
                    copies += 1
                    macs[index].copy("第 \(run) 轮第 \(copies) 次")
                case 1: _ = macs[index].look()
                case 2...4: _ = try macs[index].send()
                case 5...8: _ = try macs[index].receive(from: macs[1 - index])
                default: _ = macs[index].apply()
                }
            }
            var isMoving = true
            while isMoving {
                isMoving = false
                for index in 0...1 {
                    let steps = [macs[index].look(), try macs[index].send(), try macs[index].receive(from: macs[1 - index]), macs[index].apply()]
                    if steps.contains(true) { isMoving = true }
                }
            }
            XCTAssertEqual(macs[0].clipboard, macs[1].clipboard, "第 \(run) 轮")
            XCTAssertLessThanOrEqual(macs[0].published + macs[1].published, copies, "写进来的内容又被发回去了")
        }
    }
}

private func + (content: ClipboardContent, part: ClipboardContent.Part) -> ClipboardContent { ClipboardContent(parts: content.parts + [part]) }

/// 只保留交换规则的一台 Mac。剪贴板、队列和网络都换成变量，任意一步可以先做或后做，返回有没有事可做。
private final class SimulatedMac {
    private var exchange: ClipboardExchange
    private(set) var clipboard: ClipboardContent?
    private(set) var published = 0
    private var isUnseen = false, dueWrites = 0
    private var wire: ArraySlice<ChannelFrame> = []

    init(origin: UInt64, directions: ClipboardDirections) {
        exchange = ClipboardExchange(origin: origin)
        exchange.setDirections(directions)
    }

    func copy(_ text: String) {
        clipboard = ClipboardContent(parts: [ClipboardContent.Kind.text, .rtf, .html, .png].map { .init(kind: $0, data: Data("\($0) \(text)".utf8)) })
        isUnseen = true
    }

    func look() -> Bool {
        guard isUnseen, let clipboard else { return false }
        isUnseen = false
        published += 1
        exchange.publish(clipboard)
        return true
    }

    func send() throws -> Bool {
        guard let frame = try exchange.nextFrame() else { return false }
        wire.append(frame)
        return true
    }

    func receive(from other: SimulatedMac) throws -> Bool {
        guard let frame = other.wire.popFirst() else { return false }
        if try exchange.receive(frame) == .readyToWrite { dueWrites += 1 }
        return true
    }

    func apply() -> Bool {
        guard dueWrites > 0 else { return false }
        dueWrites -= 1
        _ = look()
        if let content = exchange.takeReceived() { clipboard = content }
        exchange.finishWriting()
        return true
    }
}

/// 固定种子，失败能重现。
private struct SplitMix: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

private extension ClipboardExchange {
    func receiving(_ frame: ChannelFrame) throws -> Outcome? {
        var copy = self
        return try copy.receive(frame)
    }
}

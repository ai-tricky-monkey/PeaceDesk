import XCTest
@testable import PeaceDeskCore

final class WireTests: XCTestCase {
    func testReaderRefusesTruncatedInput() {
        var reader = ByteReader([1, 2, 3] as [UInt8])
        XCTAssertThrowsError(try reader.get(UInt32.self)) { XCTAssertEqual($0 as? WireError, .truncated) }
        XCTAssertThrowsError(try reader.getRaw(-1))
        XCTAssertThrowsError(try reader.getRaw(4))
    }

    func testNonFiniteCoordinatesAreRefused() throws {
        var writer = ByteWriter()
        writer.put(Float.nan)
        var reader = ByteReader(writer.bytes)
        XCTAssertThrowsError(try reader.getFloat())
    }

    func testRealtimeMessagesRoundTrip() throws {
        let messages: [RealtimeMessage] = [
            .hello,
            .ping(sentAt: 123, latestFrame: nil, epoch: 3),
            .ping(sentAt: .max, latestFrame: FrameID(7), epoch: 255),
            .pong(pingSentAt: 1, receivedAt: 2, sentAt: 3),
            .pointer(PointerPosition(sequence: 9, x: 0.25, y: 1)),
            .resend(epoch: 4, [ResendRequest(frame: FrameID(1), shards: []), ResendRequest(frame: FrameID(2), shards: [0, 65_535])]),
            .inputAck(next: 77),
            .feedback(.init(epoch: 1, decoded: nil, need: .keyFrame(since: FrameID(0)), flow: FlowReport(received: 1, lost: 2, queueDelay: 3, deliveredBitsPerSecond: 4))),
            .feedback(.init(epoch: 2, decoded: DecodedFrames(latest: FrameID(5), earlier: 0b1011), need: .refresh(since: FrameID(6)), flow: FlowReport(received: 0, lost: 0, queueDelay: 0, deliveredBitsPerSecond: 0))),
        ]
        for message in messages {
            XCTAssertEqual(try RealtimeMessage(message.encoded()), message)
            for cut in 1..<message.encoded().count { XCTAssertThrowsError(try RealtimeMessage(message.encoded().prefix(cut))) }
        }
        XCTAssertNil(try RealtimeMessage([RealtimeKind.video.rawValue, 0]))
        XCTAssertThrowsError(try RealtimeMessage([99]))
        XCTAssertThrowsError(try RealtimeMessage([]))
    }

    func testLongResendRequestsAreSplitIntoPacketsAndLoseNothing() throws {
        let requests = (0..<40 as Range<UInt32>).map { ResendRequest(frame: FrameID($0), shards: $0 % 7 == 0 ? [] : Array(0..<UInt16($0 * 30))) }
        let messages = RealtimeMessage.resends(epoch: 1, requests)
        XCTAssertTrue(messages.allSatisfy { $0.encoded().count <= 1_192 - 28 })
        var rebuilt: [FrameID: [UInt16]] = [:]
        for message in messages {
            guard case .resend(1, let parts)? = try RealtimeMessage(message.encoded()) else { return XCTFail() }
            for part in parts { rebuilt[part.frame, default: []] += part.shards }
        }
        XCTAssertEqual(rebuilt, Dictionary(uniqueKeysWithValues: requests.map { ($0.frame, $0.shards) }))
    }

    func testInputEventsSurviveArbitrarySplits() throws {
        let position = PointerPosition(sequence: 4, x: 0.5, y: 0.75)
        let events: [InputEvent] = [
            .key(code: 0x37, isDown: true, isRepeat: false, flags: .command),
            .key(code: 0x30, isDown: true, isRepeat: true, flags: [.command, .shift]),
            .button(0, isDown: true, clickCount: 2, at: position, flags: []),
            .scroll(ScrollDelta(x: -1.5, y: 20, isPrecise: true, phase: 2, momentumPhase: 1), at: position, flags: .option),
            .pointerRested(at: position),
            .releaseAll, .capsLockKey(isDown: true), .capsLockKey(isDown: false),
        ]
        let stream = events.flatMap { $0.framed() }
        for size in [1, 3, 7, stream.count] {
            var parser = InputEventParser(), parsed: [InputEvent] = []
            for start in stride(from: 0, to: stream.count, by: size) {
                parsed += try parser.append(stream[start..<min(stream.count, start + size)])
            }
            XCTAssertEqual(parsed, events, "size \(size)")
        }
    }

    /// 旧版发事件的写法，照抄在这里。两台 Mac 不会同时更新，新版怎么改都要照样读得懂它。
    private func writtenByOldVersion(_ event: InputEvent) -> [UInt8] {
        var writer = ByteWriter()
        func put(_ position: PointerPosition) {
            writer.put(position.sequence)
            writer.put(position.x)
            writer.put(position.y)
        }
        switch event {
        case .button(let button, let isDown, let clickCount, let position, let flags):
            [2, button, isDown ? 1 : 0, clickCount].forEach { writer.put($0) }
            put(position)
            writer.put(flags.rawValue)
        case .scroll(let delta, let position, let flags):
            writer.put(UInt8(3))
            writer.put(delta.x)
            writer.put(delta.y)
            [delta.isPrecise ? 1 : 0, delta.phase, delta.momentumPhase].forEach { writer.put($0) }
            put(position)
            writer.put(flags.rawValue)
        case .pointerRested(let position):
            writer.put(UInt8(6))
            put(position)
        default: XCTFail("这里只管带位置的")
        }
        return writer.bytes
    }

    /// 旧版读事件的写法：认识的读完就停，后面还有什么一概不看。
    private func readByOneOne(_ body: some Collection<UInt8>) throws -> InputEvent {
        var reader = ByteReader(body)
        func position() throws -> PointerPosition { PointerPosition(sequence: try reader.get(), x: try reader.getFloat(), y: try reader.getFloat()) }
        switch try reader.get(UInt8.self) {
        case 2: return .button(try reader.get(), isDown: try reader.get(UInt8.self) != 0, clickCount: try reader.get(), at: try position(), flags: ModifierFlags(rawValue: try reader.get()))
        case 3:
            let delta = ScrollDelta(x: try reader.getFloat(), y: try reader.getFloat(), isPrecise: try reader.get(UInt8.self) != 0, phase: try reader.get(), momentumPhase: try reader.get())
            return .scroll(delta, at: try position(), flags: ModifierFlags(rawValue: try reader.get()))
        case 6: return .pointerRested(at: try position())
        case let other: throw WireError.malformed("\(other)")
        }
    }

    private func events(on display: UInt32) -> [InputEvent] {
        let position = PointerPosition(sequence: 4, x: 0.5, y: 0.75, display: display)
        return [.button(1, isDown: true, clickCount: 2, at: position, flags: [.command, .shift]), .pointerRested(at: position),
                .scroll(ScrollDelta(x: -1.5, y: 20, isPrecise: true, phase: 2, momentumPhase: 1), at: position, flags: .option)]
    }

    /// 屏号是后来加的。旧字节新版要读得出来，新字节给旧的读法也要读得出来，只是不知道在哪块屏上。
    func testTheDisplayInAnEventDoesNotConfuseTheOneOneVersion() throws {
        for (plain, onSeven) in zip(events(on: 0), events(on: 7)) {
            XCTAssertEqual(Array(plain.framed().dropFirst()), writtenByOldVersion(plain), "没有屏号时，发出去的和旧版一模一样")
            var parser = InputEventParser()
            let old = writtenByOldVersion(plain)
            XCTAssertEqual(try parser.append([UInt8(old.count)] + old), [plain])

            // 后面还跟着别的事件，屏号不能把它带歪。
            let following = InputEvent.key(code: 3, isDown: true, isRepeat: false, flags: [])
            XCTAssertEqual(try parser.append(onSeven.framed() + following.framed()), [onSeven, following])
            XCTAssertEqual(try readByOneOne(onSeven.framed().dropFirst()), plain)
        }
    }

    func testTheDisplayInAMoveDoesNotConfuseTheOneOneVersion() throws {
        let plain = PointerPosition(sequence: 9, x: 0.25, y: 1), onSeven = PointerPosition(sequence: 9, x: 0.25, y: 1, display: 7)
        var old = ByteWriter()
        old.put(RealtimeKind.pointer.rawValue)
        old.put(plain.sequence)
        old.put(plain.x)
        old.put(plain.y)
        XCTAssertEqual(RealtimeMessage.pointer(plain).encoded(), old.bytes)
        XCTAssertEqual(try RealtimeMessage(old.bytes), .pointer(plain))
        XCTAssertEqual(try RealtimeMessage(RealtimeMessage.pointer(onSeven).encoded()), .pointer(onSeven))
        XCTAssertEqual(Array(RealtimeMessage.pointer(onSeven).encoded().prefix(old.bytes.count)), old.bytes, "旧版读到这里就停")
        for cut in 1...3 { XCTAssertThrowsError(try RealtimeMessage(RealtimeMessage.pointer(onSeven).encoded().dropLast(cut)), "屏号缺了一截") }
    }

    func testBrokenInputStreamThrows() {
        var parser = InputEventParser()
        XCTAssertThrowsError(try parser.append([0]))
        parser = InputEventParser()
        XCTAssertThrowsError(try parser.append([1, 77]))
        parser = InputEventParser()
        XCTAssertThrowsError(try parser.append([2, 1, 0]), "长度够，内容不够")
    }
}

/// 实时通道里除画面和声音以外的小消息。都允许丢失，所以每条都自带完整状态。
public enum RealtimeMessage: Equatable, Sendable {
    /// 主控端先说话，被控端据此知道往哪里发，主控端的防火墙也因此放行回包。
    case hello
    case feedback(Feedback)
    case ping(sentAt: UInt64, latestFrame: FrameID?, epoch: UInt8)
    case pong(pingSentAt: UInt64, receivedAt: UInt64, sentAt: UInt64)
    case pointer(PointerPosition)
    case resend(epoch: UInt8, [ResendRequest])
    /// 已收齐这个编号之前的所有输入事件。
    case inputAck(next: UInt32)

    public struct Feedback: Equatable, Sendable {
        public var epoch: UInt8
        public var decoded: DecodedFrames?
        public var need: RecoveryNeed
        public var flow: FlowReport

        public init(epoch: UInt8, decoded: DecodedFrames?, need: RecoveryNeed, flow: FlowReport) {
            self.epoch = epoch
            self.decoded = decoded
            self.need = need
            self.flow = flow
        }
    }

    /// 重发请求可能很长，拆成多条，每条都放得进一个包。
    public static func resends(epoch: UInt8, _ requests: [ResendRequest]) -> [RealtimeMessage] {
        var messages: [RealtimeMessage] = [], batch: [ResendRequest] = [], size = 0
        for request in requests {
            for start in stride(from: 0, to: max(1, request.shards.count), by: 400) {
                let part = ResendRequest(frame: request.frame, shards: Array(request.shards.dropFirst(start).prefix(400)))
                let bytes = 6 + part.shards.count * 2
                if size + bytes > 1_000 || batch.count == 255 {
                    messages.append(.resend(epoch: epoch, batch))
                    (batch, size) = ([], 0)
                }
                batch.append(part)
                size += bytes
            }
        }
        return batch.isEmpty ? messages : messages + [.resend(epoch: epoch, batch)]
    }

    public func encoded() -> [UInt8] {
        var writer = ByteWriter()
        switch self {
        case .hello:
            writer.put(RealtimeKind.hello.rawValue)
        case .feedback(let feedback):
            writer.put(RealtimeKind.feedback.rawValue)
            writer.put(feedback.epoch)
            writer.put(UInt8(feedback.decoded == nil ? 0 : 1))
            writer.put(feedback.decoded?.latest.raw ?? 0)
            writer.put(feedback.decoded?.earlier ?? 0)
            switch feedback.need {
            case .nothing: writer.put(UInt8(0)); writer.put(UInt32(0))
            case .refresh(let since): writer.put(UInt8(1)); writer.put(since.raw)
            case .keyFrame(let since): writer.put(UInt8(2)); writer.put(since.raw)
            }
            writer.put(feedback.flow.received)
            writer.put(feedback.flow.lost)
            writer.put(feedback.flow.queueDelay)
            writer.put(feedback.flow.deliveredBitsPerSecond)
        case .ping(let sentAt, let latestFrame, let epoch):
            writer.put(RealtimeKind.ping.rawValue)
            writer.put(sentAt)
            writer.put(UInt8(latestFrame == nil ? 0 : 1))
            writer.put(latestFrame?.raw ?? 0)
            writer.put(epoch)
        case .pong(let pingSentAt, let receivedAt, let sentAt):
            writer.put(RealtimeKind.pong.rawValue)
            writer.put(pingSentAt)
            writer.put(receivedAt)
            writer.put(sentAt)
        case .pointer(let position):
            writer.put(RealtimeKind.pointer.rawValue)
            position.write(to: &writer)
            position.writeDisplay(to: &writer)
        case .resend(let epoch, let requests):
            writer.put(RealtimeKind.resend.rawValue)
            writer.put(epoch)
            writer.put(UInt8(requests.count))
            for request in requests {
                writer.put(request.frame.raw)
                writer.put(UInt16(request.shards.count))
                for shard in request.shards { writer.put(shard) }
            }
        case .inputAck(let next):
            writer.put(RealtimeKind.inputAck.rawValue)
            writer.put(next)
        }
        return writer.bytes
    }

    /// 画面、声音和输入事件各有自己的解析，返回 nil。
    public init?(_ bytes: some Collection<UInt8>) throws {
        guard let first = bytes.first, let kind = RealtimeKind(rawValue: first) else { throw WireError.malformed("kind") }
        var reader = ByteReader(bytes.dropFirst())
        switch kind {
        case .video, .audio, .input:
            return nil
        case .hello:
            self = .hello
        case .feedback:
            let epoch: UInt8 = try reader.get()
            let hasDecoded: UInt8 = try reader.get()
            let latest = FrameID(try reader.get()), earlier: UInt64 = try reader.get()
            let needKind: UInt8 = try reader.get()
            let since = FrameID(try reader.get())
            let need: RecoveryNeed
            switch needKind {
            case 0: need = .nothing
            case 1: need = .refresh(since: since)
            case 2: need = .keyFrame(since: since)
            default: throw WireError.malformed("need")
            }
            let flow = FlowReport(received: try reader.get(), lost: try reader.get(), queueDelay: try reader.get(), deliveredBitsPerSecond: try reader.get())
            self = .feedback(Feedback(epoch: epoch, decoded: hasDecoded == 0 ? nil : DecodedFrames(latest: latest, earlier: earlier), need: need, flow: flow))
        case .ping:
            let sentAt: UInt64 = try reader.get()
            let hasFrame: UInt8 = try reader.get()
            let frame = FrameID(try reader.get())
            self = .ping(sentAt: sentAt, latestFrame: hasFrame == 0 ? nil : frame, epoch: try reader.get())
        case .pong:
            self = .pong(pingSentAt: try reader.get(), receivedAt: try reader.get(), sentAt: try reader.get())
        case .pointer:
            var position = try PointerPosition(from: &reader)
            try position.readDisplay(from: &reader)
            self = .pointer(position)
        case .resend:
            let epoch: UInt8 = try reader.get()
            let count: UInt8 = try reader.get()
            self = .resend(epoch: epoch, try (0..<count).map { _ in
                let frame = FrameID(try reader.get())
                let shards: UInt16 = try reader.get()
                guard Int(shards) * 2 <= reader.remaining else { throw WireError.truncated }
                return ResendRequest(frame: frame, shards: try (0..<shards).map { _ in try reader.get() })
            })
        case .inputAck:
            self = .inputAck(next: try reader.get())
        }
    }
}

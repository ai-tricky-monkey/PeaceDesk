import PeaceDeskCore
import PeaceDeskLink
import Foundation
import Synchronization

/// 一条文件通道上的收发。
///
/// 两边各自定时报一次平安。算校验值、读慢盘、等授权的时候没有内容可发，不能让对方误以为断线；
/// 反过来，网络真的断了，系统要过很久才报错，靠「太久没有动静」才能及时重连。
final class FileLink: Sendable {
    private let channel: SecureChannel
    private let limits: FileLimits
    private let heartbeat: Task<Void, Never>

    init(_ channel: SecureChannel, limits: FileLimits) {
        self.channel = channel
        self.limits = limits
        heartbeat = Task { [interval = limits.heartbeat] in
            while (try? await Task.sleep(for: interval)) != nil, !channel.isClosed { try? await channel.send(Self.beat) }
        }
    }

    deinit { close() }

    private static let beat = ChannelFrame.bytes(Data())

    func close() {
        heartbeat.cancel()
        channel.close()
    }

    func send(_ message: some Encodable) async throws { try await send(.message(JSONEncoder().encode(message))) }

    func send(_ frame: ChannelFrame) async throws {
        // 对方收不动时系统的发送会一直挂着，只有关掉连接才能让它返回。
        try await withTaskCancellationHandler { try await channel.send(frame) } onCancel: { channel.close() }
    }

    /// 下一段内容，对方正常关闭时返回 nil。
    func receive() async throws -> ChannelFrame? {
        while true {
            let silence = Task { [channel, limits] in
                try await Task.sleep(for: limits.silence)
                channel.close()
            }
            defer { silence.cancel() }
            let frame = try await channel.receive()
            if frame != Self.beat { return frame }
        }
    }

    func receive<Message: Decodable>(_ type: Message.Type) async throws -> Message {
        guard let frame = try await receive() else { throw LinkError.closed }
        guard case .message(let data) = frame else { throw LinkError.malformed(String(localized: "预期消息，收到内容")) }
        return try Self.decode(type, from: data)
    }

    static func decode<Message: Decodable>(_ type: Message.Type, from data: Data) throws -> Message {
        do { return try JSONDecoder().decode(type, from: data) } catch { throw LinkError.malformed("\(type)") }
    }

    /// 发出请求并等答复。对方拒绝时抛出它给的原因。
    func ask(_ request: FileRequest) async throws -> FileReply {
        try await send(request)
        return try await answer(within: limits.longPatience)
    }

    /// 平安信号不算答复：对方可能连着却答不上来。
    func answer(within patience: Duration) async throws -> FileReply {
        let isLate = Atomic(false)
        let deadline = Task {
            try await Task.sleep(for: patience)
            isLate.store(true, ordering: .relaxed)
            close()
        }
        defer { deadline.cancel() }
        let reply: FileReply
        do { reply = try await receive(FileReply.self) } catch { throw isLate.load(ordering: .relaxed) ? FileProblem(.noAnswer) : error }
        if case .refused(let problem) = reply { throw problem }
        return reply
    }
}

import CoreGraphics
import Foundation

/// 父进程给小进程的命令。
enum VirtualDisplayCommand: Codable, Equatable, Sendable {
    case create(VirtualDisplaySpec)
    case arrange([VirtualDisplayPlacement])
}

/// 小进程给父进程的答复。
enum VirtualDisplayReply: Codable, Equatable, Sendable {
    case created(CGDirectDisplayID)
    case arranged(Bool)
    case failed(String)
}

/// 一块屏的左上角放在哪里。放在原点的那块就是主屏。
struct VirtualDisplayPlacement: Codable, Equatable, Sendable {
    let id: CGDirectDisplayID
    let x: Int32
    let y: Int32
}

/// 父子进程之间一行一条 JSON。
enum VirtualDisplayLines {
    /// 正常的一行不到 1 KB。
    static let longest = 1 << 16

    static func encode(_ message: some Encodable) -> Data {
        // 这几种消息只有整数、布尔和字符串，编码不会失败；JSON 会转义内容里的换行。
        try! JSONEncoder().encode(message) + [UInt8(ascii: "\n")]
    }

    /// 一直读到对方关闭，或者某一行长得离谱。会占住当前线程。
    static func read(from descriptor: Int32, onLine: (Data) -> Void) {
        var pending = Data(), chunk = [UInt8](repeating: 0, count: 4_096)
        while true {
            let count = Darwin.read(descriptor, &chunk, chunk.count)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { return }
            pending.append(contentsOf: chunk[..<count])
            while let end = pending.firstIndex(of: UInt8(ascii: "\n")) {
                onLine(Data(pending[..<end]))
                pending = Data(pending[(end + 1)...])
            }
            guard pending.count <= longest else { return }
        }
    }
}

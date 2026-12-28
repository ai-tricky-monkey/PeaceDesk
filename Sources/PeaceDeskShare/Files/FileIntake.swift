import PeaceDeskCore
import PeaceDeskLink
import Foundation

/// 接收的一半。被控端收文件、主控端取回，用的是同一段。
struct FileIntake: Sendable {
    struct Item: Sendable {
        var index: Int
        var name: String
        var planned: Int64
    }

    let link: FileLink
    let receiver: FileReceiver
    var meter: ProgressMeter?
    /// 取回时由本机限速：既告诉对方，自己也按它读，几处同时取回时合起来才不超。
    var throttle: TransferThrottle?

    /// - Parameter pace: 请求里已经告诉对方的限速。
    func run(_ items: [Item], pace: Int? = nil, receipts: FileReceipts = FileReceipts()) async throws {
        var pace = pace
        for item in items { try await receive(item, &pace, receipts) }
    }

    /// 不管成没成，都要读到这个文件的结尾，下一个文件才对得上。
    private func receive(_ item: Item, _ pace: inout Int?, _ receipts: FileReceipts) async throws {
        var isOpen = false, isOver = false
        while !isOver {
            let isWanted = receipts[item.index] == nil
            do {
                switch try await link.receive() {
                case nil:
                    throw LinkError.closed
                case .bytes(let piece):
                    guard isOpen else { throw LinkError.malformed(String(localized: "内容没有开头")) }
                    if isWanted { try await receiver.write(piece) }
                    meter?.advance(piece.count)
                    try await followThrottle(piece.count, &pace)
                case .message(let data):
                    switch try FileLink.decode(FileSenderMessage.self, from: data) {
                    case .begin(let index, let version, let permissions, let offset):
                        guard index == item.index, !isOpen, version.isPlausible, (0...version.size).contains(offset) else { throw LinkError.malformed(String(localized: "文件开头")) }
                        isOpen = true
                        meter?.begin(index, item.name, size: version.size, planned: item.planned, offset: offset)
                        if isWanted { try await receiver.begin(index, version: version, permissions: permissions, offset: offset) }
                    case .finish(let digest):
                        guard isOpen else { throw LinkError.malformed(String(localized: "结尾没有开头")) }
                        isOver = true
                        if isWanted {
                            let (path, bytes) = try await receiver.finish(sha256: digest)
                            try await answer(item, .saved(path: path, bytes: bytes), receipts)
                        }
                    case .abandon(let problem, let willRetry):
                        (isOpen, isOver) = (false, !willRetry)
                        // 前后不是同一个版本的内容没有用；其他原因留着半截，下次还能接上。
                        if problem.kind == .keepsChanging { await receiver.discard() }
                        if !willRetry { throw problem }
                    }
                }
            } catch let problem as FileProblem where isWanted {
                try await answer(item, .failed(problem), receipts)
            } catch is FileProblem {}
        }
    }

    private func answer(_ item: Item, _ receipt: FileReceipt, _ receipts: FileReceipts) async throws {
        receipts.put(receipt, for: item.index)
        try await link.send(FileReceiverMessage.receipt(index: item.index, receipt))
    }

    private func followThrottle(_ bytes: Int, _ pace: inout Int?) async throws {
        guard let throttle else { return }
        if throttle.bytesPerSecond != pace {
            pace = throttle.bytesPerSecond
            try await link.send(FileReceiverMessage.pace(bytesPerSecond: pace))
        }
        try await throttle.take(bytes)
    }
}

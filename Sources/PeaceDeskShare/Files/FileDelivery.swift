import PeaceDeskCore
import PeaceDeskLink
import Foundation
import Synchronization

/// 发送的一半。主控端发送、被控端应答取回，用的是同一段。
///
/// 一批文件连着发，不逐个等答复：往返 40 毫秒的网络上，几千个小文件不能把时间都花在等待上。
struct FileDelivery: Sendable {
    struct Item: Sendable {
        var index: Int
        var name: String
        /// 对方知道的版本，以及它已经有了这个版本的前多少字节。
        var version: FileVersion
        var have: Int64
        var open: @Sendable () throws -> OpenedFile
    }

    /// 源文件一直在变时最多从头发几次。
    private static let attempts = 3

    let link: FileLink
    let reader: FileReader
    let throttle: TransferThrottle
    var meter: ProgressMeter?
    /// 被控端按取回的一方说的限速发；主控端自己发送时不听对方的。
    var followsPace = false

    func run(_ items: [Item], receipts: FileReceipts) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await listen(for: Set(items.map(\.index)), receipts) }
            group.addTask { for item in items { try await deliver(item, receipts) } }
            // 哪一边先出错都要立刻停下另一边。waitForAll 会等两边都结束，对方不说话时就卡住了。
            while try await group.next() != nil {}
        }
    }

    private func listen(for expected: Set<Int>, _ receipts: FileReceipts) async throws {
        var expected = expected
        while !expected.isEmpty {
            switch try await link.receive(FileReceiverMessage.self) {
            case .pace(let rate):
                if followsPace { throttle.bytesPerSecond = rate }
            case .receipt(let index, let receipt):
                guard expected.remove(index) != nil else { throw LinkError.malformed(String(localized: "回执编号")) }
                receipts.put(receipt, for: index)
            }
        }
    }

    private func deliver(_ item: Item, _ receipts: FileReceipts) async throws {
        var have = item.have
        for attempt in 1...Self.attempts {
            do {
                let (version, permissions) = try await reader.open(item.open)
                // 和对方那半截不是同一个版本，从头来。
                if version != item.version || !(0...version.size).contains(have) { have = 0 }
                try await link.send(FileSenderMessage.begin(index: item.index, version: version, permissions: permissions, offset: have))
                meter?.begin(item.index, item.name, size: version.size, planned: item.version.size, offset: have)
                try await reader.skip(have)
                while true {
                    // 对方已经说收不了，剩下的不用发了。
                    if receipts[item.index] != nil { return try await link.send(FileSenderMessage.abandon(FileProblem(.other), willRetry: false)) }
                    let piece = try await reader.read(upTo: throttle.pieceSize)
                    if piece.isEmpty { break }
                    try await throttle.take(piece.count)
                    try await link.send(.bytes(piece))
                    meter?.advance(piece.count)
                }
                try await link.send(FileSenderMessage.finish(sha256: reader.finish()))
                return
            } catch let problem as FileProblem {
                let willRetry = problem.kind == .keepsChanging && attempt < Self.attempts
                try await link.send(FileSenderMessage.abandon(problem, willRetry: willRetry))
                guard willRetry else { return }
                have = 0
            }
        }
    }
}

/// 一批文件的回执。连接中途断掉时，已经到手的仍然算数。
final class FileReceipts: Sendable {
    private let state = Mutex<(known: [Int: FileReceipt], told: Int)>(([:], 0))
    private let arrived: @Sendable (_ index: Int, _ receipt: FileReceipt) -> Void

    /// - Parameter arrived: 从第一个起，前面的都有了才轮到，每个说一次。断线以后认的也是这样连着的几个，说过的不会再来一遍。
    init(arrived: @escaping @Sendable (_ index: Int, _ receipt: FileReceipt) -> Void = { _, _ in }) { self.arrived = arrived }

    subscript(index: Int) -> FileReceipt? { state.withLock { $0.known[index] } }
    var all: [Int: FileReceipt] { state.withLock { $0.known } }

    func put(_ receipt: FileReceipt, for index: Int) {
        let ready = state.withLock { state in
            state.known[index] = receipt
            var ready: [(Int, FileReceipt)] = []
            while let next = state.known[state.told] {
                ready.append((state.told, next))
                state.told += 1
            }
            return ready
        }
        for (index, receipt) in ready { arrived(index, receipt) }
    }
}

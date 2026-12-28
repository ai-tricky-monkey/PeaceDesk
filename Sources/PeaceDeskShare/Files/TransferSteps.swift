import PeaceDeskCore
import PeaceDeskLink
import Foundation

/// 要搬的一个文件。
struct TransferMove: Sendable {
    var index: Int
    var name: String
    var location: String
    var version: FileVersion
    var have: Int64
}

/// 两个方向的步骤完全一样，区别只在收的一方是对面还是本机。
protocol TransferSteps: Sendable {
    func openFolder(named name: String, source: String) async throws -> (name: String, path: String)
    func finishFolder(named name: String, source: String) async throws
    func standings(of offers: [FileOffer], laterBytes: Int64) async throws -> [FileStanding]
    func move(_ files: [TransferMove], _ receipts: FileReceipts) async throws
}

struct Upload: TransferSteps {
    let link: FileLink
    let reader: FileReader
    let throttle: TransferThrottle
    let meter: ProgressMeter

    func openFolder(named name: String, source: String) async throws -> (name: String, path: String) {
        guard case .opened(let name, let path) = try await link.ask(.openFolder(name: name, source: source)) else { throw LinkError.malformed(String(localized: "打开文件夹（答复）", defaultValue: "打开文件夹")) }
        return (name, path)
    }

    func finishFolder(named name: String, source: String) async throws {
        guard case .done = try await link.ask(.finishFolder(name: name, source: source)) else { throw LinkError.malformed(String(localized: "收尾")) }
    }

    func standings(of offers: [FileOffer], laterBytes: Int64) async throws -> [FileStanding] {
        guard case .standings(let standings) = try await link.ask(.store(files: offers, laterBytes: laterBytes)) else { throw LinkError.malformed(String(localized: "已有多少")) }
        return standings
    }

    func move(_ files: [TransferMove], _ receipts: FileReceipts) async throws {
        let items = files.map { file in
            FileDelivery.Item(index: file.index, name: file.name, version: file.version, have: file.have) { try OpenedFile(sending: file.location) }
        }
        try await FileDelivery(link: link, reader: reader, throttle: throttle, meter: meter).run(items, receipts: receipts)
    }
}

struct Download: TransferSteps {
    let link: FileLink
    let receiver: FileReceiver
    let throttle: TransferThrottle
    let meter: ProgressMeter

    func openFolder(named name: String, source: String) async throws -> (name: String, path: String) { try await receiver.openFolder(named: name, source: source) }

    func finishFolder(named name: String, source: String) async throws { try await receiver.finishFolder(named: name, source: source) }

    func standings(of offers: [FileOffer], laterBytes: Int64) async throws -> [FileStanding] { try await receiver.standings(of: offers, laterBytes: laterBytes) }

    func move(_ files: [TransferMove], _ receipts: FileReceipts) async throws {
        let pace = throttle.bytesPerSecond
        try await link.send(FileRequest.fetch(files: files.map { FileWish(index: $0.index, path: $0.location, version: $0.version, have: $0.have) }, bytesPerSecond: pace))
        try await FileIntake(link: link, receiver: receiver, meter: meter, throttle: throttle)
            .run(files.map { FileIntake.Item(index: $0.index, name: $0.name, planned: $0.version.size) }, pace: pace, receipts: receipts)
    }
}

extension OpenedFile {
    /// 打开本机要发出去的文件或文件夹。符号链接不跟进去。
    convenience init(sending path: String) throws {
        try self.init(String(localized: "打开")) { open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) }
    }
}

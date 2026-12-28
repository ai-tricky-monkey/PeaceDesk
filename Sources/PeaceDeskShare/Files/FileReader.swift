import CryptoKit
import PeaceDeskCore
import Foundation

/// 发送方读文件，边读边算校验值。
///
/// 读盘可能卡很久（外接盘、iCloud 按需下载、等待授权），所以在自己的队列上做，不占用并发线程池。
actor FileReader {
    private let queue = DispatchSerialQueue(label: "peacedesk.files.read", qos: .utility)
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private struct Reading {
        let file: OpenedFile
        let version: FileVersion
        var offset: Int64 = 0
        var hash = SHA256()
    }

    private var reading: Reading?

    /// 在读盘的队列上做一件别的事。
    func perform<Result: Sendable>(_ work: @Sendable () throws -> Result) rethrows -> Result { try work() }

    func open(_ open: @Sendable () throws -> OpenedFile) throws -> (version: FileVersion, permissions: UInt16) {
        reading = nil
        let file = try open(), status = try file.status
        guard status.isRegularFile else { throw FileProblem(.specialFile) }
        reading = Reading(file: file, version: FileVersion(status))
        return (FileVersion(status), status.permissions)
    }

    /// 对方已有的部分不再发，但校验的是整个文件，所以仍然要读一遍。
    func skip(_ bytes: Int64) throws {
        var left = bytes
        while left > 0 {
            try Task.checkCancellation()
            let count = try read(upTo: Int(min(left, 1 << 20))).count
            guard count > 0 else { throw FileProblem(.keepsChanging) }
            left -= Int64(count)
        }
    }

    /// 读完时返回空数据。
    func read(upTo count: Int) throws -> Data {
        guard let file = reading?.file, let left = reading.map({ $0.version.size - $0.offset }), left > 0 else { return Data() }
        var piece = Data(count: Int(min(Int64(count), left)))
        let got = try piece.withUnsafeMutableBytes { buffer in try OpenedFile.check(String(localized: "读取")) { Darwin.read(file.descriptor, buffer.baseAddress, buffer.count) } }
        // 还没到刚才说的大小就读不出来了，说明文件被截短。
        guard got > 0 else { throw FileProblem(.keepsChanging) }
        piece.removeLast(piece.count - got)
        reading?.hash.update(data: piece)
        reading?.offset += Int64(got)
        return piece
    }

    /// 读完后的校验值。读的过程中文件有过改动就报错，前后两半可能不是同一个版本。
    func finish() throws -> Data {
        guard let done = reading else { throw FileProblem(.keepsChanging) }
        reading = nil
        guard FileVersion(try done.file.status) == done.version else { throw FileProblem(.keepsChanging) }
        return Data(done.hash.finalize())
    }
}

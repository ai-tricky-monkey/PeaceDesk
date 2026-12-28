import AppKit
import PeaceDeskCore
import PeaceDeskLink
import Synchronization

/// 被控端：让已配对的主控端浏览文件夹、发来文件、取回文件。
public final class FileServer: Sendable {
    /// 画面上的这个位置是哪个文件夹，占着哪一块，都是 0 到 1。那里没有文件夹时是 nil。
    public typealias FolderUnderPointer = @Sendable (DropPoint) async -> (folder: URL, area: CGRect)?

    private let roots: AllowedRoots
    private let dropFolder: URL
    private let picked: PickedFiles
    private let clipboard: ClipboardFolder?
    private let folderUnderPointer: FolderUnderPointer?
    private let reveal: @MainActor @Sendable ([URL]) -> Void
    private let limits: FileLimits
    private let partialFolders: PartialFolders
    /// 每次传输现在用的是哪条连接。
    private let connections = Mutex<[UUID: SecureChannel]>([:])

    /// - Parameters:
    ///   - roots: 允许浏览、取回和存进去的位置，第一个是主目录。
    ///   - dropFolder: 没说存到哪的放在这里，不存在就新建。
    ///   - picked: 人在这台 Mac 上刚复制、刚拖动的，不在 `roots` 里也能取。
    ///   - clipboard: 那边复制了、要在这台 Mac 上粘贴的放在这里。不给就不收。
    ///   - partialsRecord: 在哪些文件夹里留下了没传完的，记在这个文件里。
    ///   - folderUnderPointer: 认得出拖着文件停在哪个文件夹上。不给就一律存进接收文件夹。
    ///   - reveal: 在访达里选中这些文件。
    public convenience init(roots: [URL], dropFolder: URL, picked: PickedFiles = PickedFiles(), clipboard: ClipboardFolder? = nil, partialsRecord: URL? = nil,
                            folderUnderPointer: FolderUnderPointer? = nil, reveal: @escaping @MainActor @Sendable ([URL]) -> Void = { NSWorkspace.shared.activateFileViewerSelecting($0) }) {
        self.init(roots: roots, dropFolder: dropFolder, picked: picked, clipboard: clipboard, partialsRecord: partialsRecord, folderUnderPointer: folderUnderPointer, reveal: reveal, limits: FileLimits())
    }

    init(roots: [URL], dropFolder: URL, picked: PickedFiles = PickedFiles(), clipboard: ClipboardFolder? = nil, partialsRecord: URL? = nil, folderUnderPointer: FolderUnderPointer? = nil,
         reveal: @escaping @MainActor @Sendable ([URL]) -> Void = { _ in }, limits: FileLimits) {
        self.roots = AllowedRoots(roots)
        self.dropFolder = dropFolder
        self.picked = picked
        self.clipboard = clipboard
        self.folderUnderPointer = folderUnderPointer
        self.reveal = reveal
        self.limits = limits
        partialFolders = PartialFolders(record: partialsRecord)
    }

    /// 传到一半又一直没人续传的，过了期限就从各个文件夹里删掉。应用打开时叫一次，之后每次有新的传输都会顺便做。
    public func removeAbandonedPartials() async {
        await FileReader().perform { [roots, limits, partialFolders] in
            for path in partialFolders.all {
                // 打不开的先记着，可能只是外接盘没有插上。
                guard let folder = try? roots.open(path), let left = try? FileReceiver.removeAbandonedPartials(in: folder, after: limits.partialLifetime) else { continue }
                if left == 0 { partialFolders.remove(path) }
            }
        }
    }

    /// 在这条通道上依次应答，直到它关闭。取消任务也会关闭通道。
    public func serve(_ channel: SecureChannel) async {
        // 菜单栏应用在后台会被系统降速，定时的平安信号就发不准了。
        let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: String(localized: "PeaceDesk 文件传输"))
        defer { ProcessInfo.processInfo.endActivity(activity) }
        let link = FileLink(channel, limits: limits), reader = FileReader(), files = ReadableFiles(roots: roots, picked: picked)
        var transfer: UUID?, receiver = FileReceiver(destination: dropFolder, limits: limits, partialFolders: partialFolders)
        do {
            while let frame = try await link.receive() {
                guard case .message(let data) = frame else { throw LinkError.malformed(String(localized: "预期请求，收到内容")) }
                do {
                    guard let request = try? FileLink.decode(FileRequest.self, from: data) else { throw FileProblem(.unsupported) }
                    switch request {
                    case .transfer(let id, let folder):
                        guard transfer == nil else { throw LinkError.malformed(String(localized: "一条连接只能用于一次传输")) }
                        transfer = id
                        // 这个请求没有答复，所以文件夹用不了要等到要用它的那一步才说。
                        if let folder { receiver = FileReceiver(chosen: folder, in: roots, limits: limits, partialFolders: partialFolders) }
                        Task.detached(priority: .background) { [self] in await removeAbandonedPartials() }
                        // 主控端已经换了新连接。旧连接可能还不知道自己断了，正占着写了一半的文件，让它立刻放手。
                        connections.withLock { $0.updateValue(channel, forKey: id) }?.close()
                    case .forClipboard:
                        guard let transfer, let clipboard else { throw FileProblem(.unsupported) }
                        await receiver.close()
                        receiver = FileReceiver(destination: clipboard.expect(transfer), limits: limits)
                        try await link.send(FileReply.done)
                    case .putOnClipboard(let count):
                        guard let transfer, let clipboard else { throw FileProblem(.unsupported) }
                        await receiver.close()
                        try await clipboard.putOnPasteboard(transfer, count: count)
                        try await link.send(FileReply.done)
                    default:
                        try await answer(request, on: link, files, receiver, reader)
                    }
                } catch let problem as FileProblem {
                    try await link.send(FileReply.refused(problem))
                }
            }
        } catch {
            files.keep(for: limits.resumption)
        }
        link.close()
        await receiver.close()
        if let transfer {
            connections.withLock {
                // 已经换了新连接的，还在传。
                guard $0[transfer] === channel else { return }
                $0[transfer] = nil
                clipboard?.connectionEnded(transfer)
            }
        }
    }

    private func answer(_ request: FileRequest, on link: FileLink, _ readable: ReadableFiles, _ receiver: FileReceiver, _ reader: FileReader) async throws {
        switch request {
        case .transfer, .forClipboard, .putOnClipboard:
            break
        case .list(let path):
            let folder = try await reader.perform { [limits] in try readable.list(path, limit: limits.listedEntries) }
            try await link.send(FileReply.folder(path: folder.path, parent: folder.parent, roots: folder.roots))
            for part in folder.entries.split(every: FileReply.itemsPerMessage) { try await link.send(FileReply.entries(Array(part))) }
            try await link.send(FileReply.end(omitted: folder.omitted))
        case .survey(let path):
            let items = try await reader.perform { [limits] in try FileTree.survey(readable.open(path), limit: limits.surveyedItems) }
            for part in items.split(every: FileReply.itemsPerMessage) { try await link.send(FileReply.surveyed(Array(part))) }
            try await link.send(FileReply.end(omitted: 0))
        case .openFolder(let name, let source):
            let (name, path) = try await receiver.openFolder(named: name, source: source)
            try await link.send(FileReply.opened(name: name, path: path))
        case .finishFolder(let name, let source):
            try await receiver.finishFolder(named: name, source: source)
            try await link.send(FileReply.done)
        case .store(let files, let laterBytes):
            guard files.count <= FileOffer.maxCount else { throw LinkError.malformed(String(localized: "一批文件太多")) }
            let standings = try await receiver.standings(of: files, laterBytes: laterBytes)
            try await link.send(FileReply.standings(standings))
            let coming = standings.indices.filter { if case .have = standings[$0] { true } else { false } }
            try await FileIntake(link: link, receiver: receiver).run(coming.map { FileIntake.Item(index: $0, name: "", planned: 0) })
        case .fetch(let files, let bytesPerSecond):
            guard files.count <= FileOffer.maxCount else { throw LinkError.malformed(String(localized: "一批文件太多")) }
            let items = files.map { file in
                FileDelivery.Item(index: file.index, name: "", version: file.version, have: file.have) { try readable.open(file.path) }
            }
            try await FileDelivery(link: link, reader: reader, throttle: TransferThrottle(bytesPerSecond: bytesPerSecond), followsPace: true).run(items, receipts: FileReceipts())
        case .reveal(let paths):
            guard (1...FileOffer.maxCount).contains(paths.count) else { throw LinkError.malformed(String(localized: "要显示的个数")) }
            await reveal(try await reader.perform { [roots] in try roots.locate(paths) })
            try await link.send(FileReply.done)
        case .folderUnderPointer(let x, let y):
            guard let folderUnderPointer else { throw FileProblem(.unsupported) }
            let found = await folderUnderPointer(DropPoint(x: min(max(x, 0), 1), y: min(max(y, 0), 1)))
            let folder = await reader.perform { [roots] in
                found.flatMap { found in roots.receivingFolder(at: found.folder.path).map { DropFolder(path: $0.path, home: $0.home, area: found.area) } }
            }
            try await link.send(FileReply.dropFolder(folder))
        }
    }
}

private extension Array {
    func split(every count: Int) -> [ArraySlice<Element>] { stride(from: 0, to: self.count, by: count).map { self[$0..<Swift.min($0 + count, self.count)] } }
}

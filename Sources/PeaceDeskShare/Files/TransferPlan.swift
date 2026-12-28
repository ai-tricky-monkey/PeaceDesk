import PeaceDeskCore
import Foundation

/// 一次传输要传什么、传到哪了。断线重连后从没完成的接着来。
struct TransferPlan {
    struct File {
        /// 在发送方的完整路径。
        var location: String
        /// 相对所在的顶层文件夹；单独选中的文件就是文件名。
        var path: [String]
        /// 空文件夹没有版本。
        var version: FileVersion?
        /// 发过但还没等到回执。
        var wasTried = false

        /// 认出是不是同一个来源，续传靠它。
        ///
        /// 人复制的那几个只有名字，同名的可能是别的文件，所以把版本也算进去。
        var source: String {
            guard let name = FileCopy.pathWithoutID(location), let version else { return FileName.digest(location) }
            return FileName.digest(name + "\0" + version.text)
        }
    }

    /// 一个顶层文件夹，或者所有单独选中的文件。
    struct Group {
        /// `source` 见 `source(of:at:)`。
        var folder: (name: String, location: String, source: String)?
        var files: [File] = []
        /// 之前的都处理完了。
        var next = 0
        var opened: (name: String, path: String)?
        var isFinished = false
    }

    private(set) var groups: [Group] = []
    private(set) var result = TransferResult()
    private(set) var totalBytes: Int64 = 0
    private(set) var doneBytes: Int64 = 0
    private(set) var doneFiles = 0
    /// 所选的一项收好了，或者确定收不成了。
    private let settled: @Sendable (_ location: String, _ result: Result<String, FileProblem>) -> Void

    init(settled: @escaping @Sendable (_ location: String, _ result: Result<String, FileProblem>) -> Void = { _, _ in }) { self.settled = settled }

    var isEmpty: Bool { groups.isEmpty }

    /// - Parameter items: 清点的结果，取回时来自对方，每个名字都要重新检查。
    mutating func add(_ name: String, at location: String, _ items: [SurveyedItem]) {
        do {
            try FileName.check(name)
            guard let top = items.first, top.path.isEmpty else { throw FileProblem(.notFound) }
            if let problem = top.problem { throw problem }
            guard top.version == nil else { return try add(File(location: location, path: [name], version: top.version), toFolder: false) }
        } catch {
            return refuse(location, error as? FileProblem ?? FileProblem(error, String(localized: "清点")))
        }
        groups.append(Group(folder: (name, location, "")))
        for item in items.dropFirst() {
            let path = item.path.joined(separator: "/")
            do {
                try FileName.check(item.path)
                if let problem = item.problem { throw problem }
                try add(File(location: location.appendingComponent(path), path: item.path, version: item.version), toFolder: true)
            } catch {
                skip(location.appendingComponent(path), error)
            }
        }
        let last = groups.count - 1, source = Self.source(of: groups[last].files, at: location)
        groups[last].folder?.source = source
    }

    /// 收的一方靠它认出上次没传完的是不是同一份。里面的东西变过就不算：接着往里放的话，新旧两版会混在一个文件夹里。
    private static func source(of files: [File], at location: String) -> String {
        var text = FileCopy.pathWithoutID(location) ?? location
        for file in files { text += "\0\(file.path.joined(separator: "/"))\0\(file.version?.text ?? "")" }
        return FileName.digest(text)
    }

    private mutating func add(_ file: File, toFolder: Bool) throws {
        guard file.version?.isPlausible ?? true else { throw FileProblem(.wrongSize) }
        // 单独的文件都放在第一组。
        if !toFolder, groups.first?.folder != nil || groups.isEmpty { groups.insert(Group(), at: 0) }
        groups[toFolder ? groups.count - 1 : 0].files.append(file)
        totalBytes = totalBytes.addingClamped(file.version?.size ?? 0)
    }

    /// 所选的一项整个传不成。
    mutating func refuse(_ location: String, _ problem: FileProblem) {
        skip(location, problem)
        settled(location, .failure(problem))
    }

    private mutating func skip(_ location: String, _ error: Error) {
        result.skipped.append(SkippedItem(path: location, reason: error as? FileProblem ?? FileProblem(error, String(localized: "清点"))))
    }

    /// 下一批要传的。
    func batch(in group: Int) -> Range<Int> { groups[group].next..<min(groups[group].files.count, groups[group].next + FileOffer.maxCount) }

    func offers(_ batch: Range<Int>, in group: Int) -> [FileOffer] {
        groups[group].files[batch].map { FileOffer(path: $0.path, source: $0.source, version: $0.version, isRetry: $0.wasTried) }
    }

    /// 这批之后还要传多少，用来一开始就判断放不放得下。
    func bytes(after batch: Range<Int>, in group: Int) -> Int64 {
        groups[group].files[batch].reduce(max(0, totalBytes - doneBytes)) { max(0, $0 - ($1.version?.size ?? 0)) }
    }

    /// 这一批的回执。单独选中的，收好一个就说一个，不等同一批里后面的：它们可能每个都有几个 GB。
    func receipts(for batch: Range<Int>, in group: Int) -> FileReceipts {
        guard groups[group].folder == nil else { return FileReceipts() }
        return FileReceipts { [settled, locations = groups[group].files[batch].map(\.location)] index, receipt in
            switch receipt {
            case .saved(let path, _): settled(locations[index], .success(path))
            case .failed(let problem): settled(locations[index], .failure(problem))
            }
        }
    }

    mutating func markTried(_ batch: Range<Int>, in group: Int) { for index in batch { groups[group].files[index].wasTried = true } }

    /// 记下一批的回执。断线时可能只有前面几个有，剩下的留给下次。
    mutating func record(_ receipts: [Int: FileReceipt], of batch: Range<Int>, in group: Int) {
        for (offset, index) in batch.enumerated() {
            guard let receipt = receipts[offset] else { return }
            let file = groups[group].files[index]
            groups[group].next = index + 1
            doneBytes = doneBytes.addingClamped(file.version?.size ?? 0)
            doneFiles += 1
            switch receipt {
            case .saved(let path, let bytes):
                if groups[group].folder == nil { result.saved.append(path) }
                guard file.version != nil else { continue }
                result.fileCount += 1
                result.byteCount = result.byteCount.addingClamped(bytes)
            case .failed(let problem):
                skip(file.location, problem)
            }
        }
    }

    mutating func open(_ group: Int, as opened: (name: String, path: String)) { groups[group].opened = opened }

    mutating func finish(_ group: Int) {
        groups[group].isFinished = true
        guard let folder = groups[group].folder, let path = groups[group].opened?.path else { return }
        result.saved.append(path)
        settled(folder.location, .success(path))
    }

    /// 整个文件夹都放不进去。
    mutating func giveUp(_ group: Int, _ problem: FileProblem) {
        for file in groups[group].files[groups[group].next...] { doneBytes = doneBytes.addingClamped(file.version?.size ?? 0) }
        groups[group].isFinished = true
        if let folder = groups[group].folder { refuse(folder.location, problem) }
    }
}

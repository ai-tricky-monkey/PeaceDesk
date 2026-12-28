import PeaceDeskCore
import PeaceDeskLink
import Foundation
import Synchronization

/// 主控端：浏览被控端的文件夹，发送和取回文件。
public final class FileClient: Sendable {
    private let connect: @Sendable () async throws -> SecureChannel
    private let limits: FileLimits
    /// 发送和取回共用的限速，随时可以改。
    public let throttle: TransferThrottle

    /// - Parameter connect: 建立一条专门传文件的新通道。每次浏览、发送、取回各用一条，断线重连时也会再调用。
    ///   连不上时照原样抛出 `LinkError`，重连才会接着试；抛别的错误就直接放弃。
    public convenience init(connect: @escaping @Sendable () async throws -> SecureChannel, throttle: TransferThrottle = TransferThrottle()) {
        self.init(connect: connect, throttle: throttle, limits: FileLimits())
    }

    init(connect: @escaping @Sendable () async throws -> SecureChannel, throttle: TransferThrottle, limits: FileLimits) {
        self.connect = connect
        self.throttle = throttle
        self.limits = limits
    }

    // MARK: 浏览

    /// - Parameter path: nil 表示主目录。
    public func list(_ path: String? = nil) async throws -> RemoteFolder {
        do {
            let link = FileLink(try await connect(), limits: limits)
            defer { link.close() }
            return try await readFolder(path, on: link)
        } catch {
            // 取消时先断开的是连接，报出来的却应该是取消，界面才知道不用提示。
            try Task.checkCancellation()
            throw error
        }
    }

    private func readFolder(_ path: String?, on link: FileLink) async throws -> RemoteFolder {
        try await link.send(FileRequest.list(path: path))
        guard case .folder(let path, let parent, let roots) = try await link.answer(within: limits.patience) else { throw LinkError.malformed(String(localized: "文件夹")) }
        var folder = RemoteFolder(path: path, parent: parent, entries: [], omitted: 0, roots: roots)
        while true {
            switch try await link.answer(within: limits.patience) {
            case .entries(let entries):
                guard !entries.isEmpty, folder.entries.count + entries.count <= limits.listedEntries else { throw LinkError.malformed(String(localized: "文件夹内容")) }
                folder.entries += entries
            case .end(let omitted):
                folder.omitted = omitted
                folder.entries.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                return folder
            default:
                throw LinkError.malformed(String(localized: "文件夹内容"))
            }
        }
    }

    /// 让那台 Mac 在访达里选中这些文件，已经不在的略过。
    public func reveal(_ paths: [String]) async throws {
        do {
            let link = FileLink(try await connect(), limits: limits)
            defer { link.close() }
            try await link.send(FileRequest.reveal(paths: Array(paths.prefix(FileOffer.maxCount))))
            guard case .done = try await link.answer(within: limits.patience) else { throw LinkError.malformed(String(localized: "显示文件")) }
        } catch {
            try Task.checkCancellation()
            throw error
        }
    }

    // MARK: 拖进画面

    /// 人拖着文件在画面上移动时，一路问松手会存进哪个文件夹：答完一个再问最新的，全程一条通道，`points` 结束才返回。
    ///
    /// 那边要有 `HostAbility.findsFolderUnderPointer`。
    /// - Parameter found: 每次的答复，nil 表示那里没有能存的文件夹。等它返回才问下一个。
    public func findFolders(under points: AsyncStream<DropPoint>, found: @Sendable (DropPoint, DropFolder?) async -> Void) async throws {
        do {
            let link = FileLink(try await connect(), limits: limits)
            defer { link.close() }
            for await point in points {
                try await link.send(FileRequest.folderUnderPointer(x: point.x, y: point.y))
                guard case .dropFolder(let folder) = try await link.answer(within: limits.glance) else { throw LinkError.malformed(String(localized: "松手处的文件夹")) }
                await found(point, folder)
            }
        } catch {
            try Task.checkCancellation()
            throw error
        }
    }

    /// 只问一个位置。
    public func folder(under point: DropPoint) async throws -> DropFolder? {
        let (points, asking) = AsyncStream.makeStream(of: DropPoint.self), answer = Mutex<DropFolder?>(nil)
        asking.yield(point)
        asking.finish()
        try await findFolders(under: points) { _, folder in answer.withLock { $0 = folder } }
        return answer.withLock { $0 }
    }

    // MARK: 发送和取回

    /// 把本机的文件和文件夹发到那台 Mac。
    ///
    /// 断线会自动重连并接着传；取消任务立刻停下，再次发送同一个文件时从停下的地方继续。
    /// 单个文件的问题记在结果的 `skipped` 里，连不上、放不下这类做不下去的才抛错。
    /// - Parameters:
    ///   - folder: 存进那台 Mac 的哪个文件夹，nil 表示它的接收文件夹。旧版一律存进接收文件夹，实际放在哪看结果。
    ///   - toClipboard: 不进文件夹，写上那台 Mac 的剪贴板；返回时已经可以在那边粘贴。那边要有 `HostAbility.copiesFiles`。
    ///   - throttle: 这一批用的限速，不给就用共用的那个。
    ///   - progress: 每秒最多十次，不在主线程上调用。传输会等它返回，别在里面做费时的事。
    public func send(_ items: [URL], into folder: String? = nil, toClipboard: Bool = false, throttle: TransferThrottle? = nil,
                     progress: @escaping @Sendable (TransferProgress) -> Void = { _ in }) async throws -> TransferResult {
        let reader = FileReader(), meter = ProgressMeter(progress), id = UUID()
        var plan = TransferPlan()
        for item in items {
            let path = item.path
            do {
                plan.add(item.lastPathComponent, at: path, try await reader.perform { [limits] in try FileTree.survey(OpenedFile(sending: path), limit: limits.surveyedItems) })
            } catch let problem as FileProblem {
                plan.refuse(path, problem)
            }
        }
        guard !plan.isEmpty else { return plan.result }
        try await stayConnected(meter) { link in
            try await link.send(FileRequest.transfer(id, into: folder))
            if toClipboard { try await tell(.forClipboard, on: link) }
            try await carryOut(&plan, Upload(link: link, reader: reader, throttle: throttle ?? self.throttle, meter: meter), meter)
            // 一样都没传成，就不去动那边的剪贴板。
            if toClipboard, !plan.result.saved.isEmpty { try await tell(.putOnClipboard(count: plan.result.saved.count), on: link) }
        }
        return plan.result
    }

    private func tell(_ request: FileRequest, on link: FileLink) async throws {
        guard case .done = try await link.ask(request) else { throw LinkError.malformed(String(localized: "答复")) }
    }

    /// 从被控端取回文件和文件夹。断线、取消和出错时的行为与发送相同。
    /// - Parameter paths: 被控端上的完整路径，来自 `RemoteFolder.path(of:)`。
    public func fetch(_ paths: [String], into folder: URL, throttle: TransferThrottle? = nil,
                      progress: @escaping @Sendable (TransferProgress) -> Void = { _ in }) async throws -> TransferResult {
        try await fetch(paths, into: folder, throttle: throttle, progress: progress) { _, _ in }
    }

    /// - Parameter settled: `paths` 里的一项收好了（放在本机哪里）或者确定收不成了。抛错时还没轮到的不会再说。
    func fetch(_ paths: [String], into folder: URL, throttle: TransferThrottle?, progress: @escaping @Sendable (TransferProgress) -> Void,
               settled: @escaping @Sendable (_ path: String, _ result: Result<String, FileProblem>) -> Void) async throws -> TransferResult {
        let receiver = FileReceiver(destination: folder, limits: limits), meter = ProgressMeter(progress)
        // 返回之前就放开所有文件，紧接着再取一次才能接着用那些半截。
        defer { await receiver.close() }
        var plan = TransferPlan(settled: settled), waiting = paths[...]
        guard !paths.isEmpty else { return plan.result }
        try await stayConnected(meter) { link in
            while !waiting.isEmpty {
                // 一次问一批：选了几千个文件时，不能每个都等一个来回。
                let asked = waiting.prefix(FileOffer.maxCount)
                for path in asked { try await link.send(FileRequest.survey(path: path)) }
                for path in asked {
                    do {
                        plan.add((path as NSString).lastPathComponent, at: path, try await surveyedItems(on: link))
                    } catch let problem as FileProblem where !problem.stopsTransfer {
                        plan.refuse(path, problem)
                    }
                    waiting.removeFirst()
                }
            }
            try await carryOut(&plan, Download(link: link, receiver: receiver, throttle: throttle ?? self.throttle, meter: meter), meter)
        }
        return plan.result
    }

    /// 人在被控端拖着的都是哪几个。名字这台 Mac 用不了的不算。
    public func list(_ copy: FileCopy) async throws -> RemoteFolder {
        var picked = try await list(copy.path)
        picked.entries.removeAll { (try? FileName.check($0.name)) == nil }
        guard !picked.entries.isEmpty else { throw FileProblem(.notFound) }
        return picked
    }

    /// 取回人在被控端复制或拖动的那几个。
    public func fetch(_ copy: FileCopy, into folder: URL, progress: @escaping @Sendable (TransferProgress) -> Void = { _ in }) async throws -> TransferResult {
        let picked = try await list(copy.path)
        return try await fetch(picked.entries.map(picked.path(of:)), into: folder, progress: progress)
    }

    private func surveyedItems(on link: FileLink) async throws -> [SurveyedItem] {
        var items: [SurveyedItem] = []
        while true {
            switch try await link.answer(within: limits.longPatience) {
            case .surveyed(let more):
                guard !more.isEmpty, items.count + more.count <= 2 * limits.surveyedItems else { throw LinkError.malformed(String(localized: "清点结果")) }
                items += more
            case .end: return items
            default: throw LinkError.malformed(String(localized: "清点结果"))
            }
        }
    }

    private func carryOut(_ plan: inout TransferPlan, _ steps: some TransferSteps, _ meter: ProgressMeter) async throws {
        for index in plan.groups.indices where !plan.groups[index].isFinished {
            let folder = plan.groups[index].folder
            // 重连后如果只差最后的收尾，就不能再打开：上一次的收尾可能已经做完，只是答复丢了，再打开会多出一个空文件夹。
            if let folder, plan.groups[index].opened == nil || !plan.batch(in: index).isEmpty {
                do {
                    plan.open(index, as: try await steps.openFolder(named: folder.name, source: folder.source))
                } catch let problem as FileProblem where !problem.stopsTransfer {
                    plan.giveUp(index, problem)
                    continue
                }
            }
            while case let batch = plan.batch(in: index), !batch.isEmpty { try await move(batch, in: index, of: &plan, steps, meter) }
            if let folder, let opened = plan.groups[index].opened {
                // 内容都收好了，收尾没做成不影响它们，也不该连累后面的。
                do { try await steps.finishFolder(named: opened.name, source: folder.source) } catch let problem as FileProblem where !problem.stopsTransfer {}
            }
            plan.finish(index)
        }
        meter.finish(total: plan.totalBytes)
    }

    private func move(_ batch: Range<Int>, in group: Int, of plan: inout TransferPlan, _ steps: some TransferSteps, _ meter: ProgressMeter) async throws {
        let standings = try await steps.standings(of: plan.offers(batch, in: group), laterBytes: plan.bytes(after: batch, in: group))
        guard standings.count == batch.count else { throw LinkError.malformed(String(localized: "答复的个数")) }
        let receipts = plan.receipts(for: batch, in: group)
        var moves: [TransferMove] = []
        for (offset, standing) in standings.enumerated() {
            let file = plan.groups[group].files[batch.lowerBound + offset]
            switch standing {
            case .saved(let path): receipts.put(.saved(path: path, bytes: file.version?.size ?? 0), for: offset)
            case .refused(let problem): receipts.put(.failed(problem), for: offset)
            case .have(let bytes):
                guard let version = file.version, (0...version.size).contains(bytes) else { throw LinkError.malformed(String(localized: "已有的字节数")) }
                moves.append(TransferMove(index: offset, name: file.path.last ?? "", location: file.location, version: version, have: bytes))
            }
        }
        let secured = moves.reduce(plan.doneBytes.addingClamped(Int64(plan.doneFiles))) { $0.addingClamped($1.have) }
        meter.settle(done: plan.doneBytes, total: plan.totalBytes, secured: secured)
        plan.markTried(batch, in: group)
        do {
            if !moves.isEmpty { try await steps.move(moves, receipts) }
        } catch {
            plan.record(receipts.all, of: batch, in: group)
            throw error
        }
        plan.record(receipts.all, of: batch, in: group)
        for case .failed(let problem) in receipts.all.values where problem.stopsTransfer { throw problem }
    }

    // MARK: 重连

    /// 断线就重连，从没完成的地方接着来；接连很多次都没有进展才放弃。
    private func stayConnected(_ meter: ProgressMeter, _ body: (FileLink) async throws -> Void) async throws {
        // 传大文件时人可能走开：不让系统中途睡眠，也不让应用在后台被降速。
        let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: String(localized: "PeaceDesk 文件传输"))
        let refreshing = Task { [interval = limits.progressRefresh] in
            while true {
                try await Task.sleep(for: interval)
                meter.refresh()
            }
        }
        // 等它真的停下再返回：结束以后又来一次进度，界面上会多出一条消不掉的。
        defer {
            refreshing.cancel()
            _ = await refreshing.result
            ProcessInfo.processInfo.endActivity(activity)
        }
        var wasConnected = false, secured = meter.secured, failures = 0
        while true {
            do {
                let link = FileLink(try await connect(), limits: limits)
                defer { link.close() }
                wasConnected = true
                return try await body(link)
            } catch {
                try Task.checkCancellation()
                if meter.secured > secured { (secured, failures) = (meter.secured, 0) }
                guard wasConnected, failures < limits.retries, (error as? LinkError)?.isLostConnection == true else { throw error }
                meter.reconnecting()
                try await Task.sleep(for: .milliseconds(min(5_000, 100 << min(failures, 6))))
                failures += 1
            }
        }
    }
}

private extension LinkError {
    var isLostConnection: Bool {
        switch self {
        case .closed, .timedOut, .notListening, .socket: true
        case .identity, .malformed, .refused, .wrongDevice, .localNetworkDenied, .portInUse: false
        }
    }
}

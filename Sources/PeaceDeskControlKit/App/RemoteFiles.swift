import AppKit
import PeaceDeskCore
import PeaceDeskLink
import PeaceDeskShare
import Foundation

/// 文件面板背后的动作：浏览被控机的文件夹，收发文件。
@MainActor final class RemoteFiles {
    private typealias Transfer = FilePanelModel.Transfer

    /// 一次拖进画面：问到哪个位置了，那边怎么答的。
    private struct Aim {
        let points: AsyncStream<DropPoint>.Continuation
        let asking: Task<Void, Never>
        /// 最近一次的答复，和它答的是哪个位置。
        var found: (point: DropPoint, folder: DropFolder?)?
        /// 问不到了。这一次拖动不再问，松手就存进「下载 → PeaceDesk」。
        var hasFailed = false
    }

    private let model: FilePanelModel
    let client: FileClient
    /// 一批传完了，或者没传成。人自己取消的不算。
    var onEnded: (_ transfer: FilePanelModel.Transfer, _ sent: Int, _ begun: ContinuousClock.Instant) -> Void = { _, _, _ in }
    /// 给图片的应用退出以后，这么久没有动静就算给不出来。要比系统有耐心：老式的那种，它等满一分钟才来说。
    var patienceForPictures = Duration.seconds(300)
    private let downloads: URL
    /// 从别的应用里拖来的先放在这里，送走就删。
    private let inbox: ClipboardFolder
    private let reveal: ([URL]) -> Void
    private var browsing: Task<Void, Never>?
    /// 正在传的几批，和各自的限速。
    private var running: [Transfer.ID: (task: Task<Void, Never>, throttle: TransferThrottle, begun: ContinuousClock.Instant)] = [:]
    /// 传好的每一项放在哪，完整路径。
    private var saved: [Transfer.ID: [String]] = [:]
    /// 正在看画面时有。
    private var speedWhileWatching: FileSpeedWhileWatching?
    /// 限速用满了：不给画面让路的话还能更快。
    private var isHeldBack = false
    /// 文件正拖在画面上时有。
    private var aiming: Aim?
    /// 已经拖到访达里、还没开始取的。
    private var promised: [(path: String, destination: URL, done: CheckedContinuation<Void, any Error>)] = []
    private var isClosed = false

    /// - Parameters:
    ///   - downloads: 取回的文件放在这里。
    ///   - connect: 见 `FileClient`。会话断着时要等它恢复再返回。
    init(model: FilePanelModel, downloads: URL, inbox: ClipboardFolder = .inCaches(for: .general).forDraggedPictures, reveal: @escaping ([URL]) -> Void, connect: @escaping @Sendable () async throws -> SecureChannel) {
        self.model = model
        self.downloads = downloads
        self.inbox = inbox
        self.reveal = reveal
        client = FileClient(connect: connect)
        model.perform = { [weak self] in self?.perform($0) }
        model.deliver = { [weak self] path, destination in
            guard let self else { throw CancellationError() }
            try await deliver(path, to: destination)
        }
    }

    func close() {
        isClosed = true
        browsing?.cancel()
        stopAiming()
        for transfer in running.values { transfer.task.cancel() }
        for promise in exchange(&promised, with: []) { promise.done.resume(throwing: CancellationError()) }
    }

    private func perform(_ action: FileAction) {
        switch action {
        case .open(let path): open(path)
        case .send(let items, let folder):
            transfer(items.map(\.lastPathComponent), .toHost) { [client] in try await client.send(items, into: folder, throttle: $0, progress: $1) }
        case .aim(let point):
            if let point { aim(at: point) } else { stopAiming() }
        case .drop(let items, let point): drop(items, at: point)
        case .sendPictures(let pictures, let folder, let point): send(pictures, into: folder, at: point)
        case .fetch(let paths):
            transfer(paths.map { ($0 as NSString).lastPathComponent }, .fromHost) { [client, downloads] in try await client.fetch(paths, into: downloads, throttle: $0, progress: $1) }
        case .cancel(let id):
            running[id]?.task.cancel()
            finish(id, as: .cancelled)
        case .prioritize(let id):
            running[id]?.throttle.release()
            update(id) { $0.yieldsToPicture = false }
        case .clearFinished: clear(\.isComplete)
        case .clearEnded: clear(\.hasEnded)
        case .reveal(let id): reveal(id)
        }
    }

    private func clear(_ isUnwanted: (Transfer) -> Bool) {
        model.transfers.removeAll(where: isUnwanted)
        saved = saved.filter { id, _ in model.transfers.contains { $0.id == id } }
    }

    /// - Parameter isAsked: 是人点的。传完自己刷新的不算：人可能早走开了，不能为它弹指纹框，没刷成也不用说。
    private func open(_ path: String?, isAsked: Bool = true) {
        browsing?.cancel()
        if isAsked { model.isLoading = true }
        browsing = Task { [model, client] in
            do {
                let folder = try await client.list(path)
                guard !Task.isCancelled else { return }
                // 和访达一样，不显示隐藏的。
                model.items = folder.entries.filter { !$0.isHidden }.map { .init(id: folder.path(of: $0), name: $0.name, isFolder: $0.isFolder, bytes: $0.size, modifiedAt: $0.modified) }
                (model.path, model.parent, model.omitted, model.problem) = (folder.path, folder.parent, folder.omitted, nil)
                // 每个都会画成一个按钮。名单来自对方，再长也只要前几个。
                model.roots = Array(folder.roots.prefix(8))
            } catch {
                guard !Task.isCancelled else { return }
                if isAsked { model.problem = error.localizedDescription }
            }
            if isAsked { model.isLoading = false }
        }
    }

    private func reveal(_ id: Transfer.ID) {
        guard let paths = saved[id], let transfer = model.transfers.first(where: { $0.id == id }) else { return }
        guard transfer.direction == .toHost else { return reveal(paths.map { URL(fileURLWithPath: $0) }) }
        Task { [model, client] in
            var problem: String?
            do { try await client.reveal(paths) } catch { problem = error.localizedDescription }
            if let index = model.transfers.firstIndex(where: { $0.id == id }) { model.transfers[index].revealProblem = problem }
        }
    }

    // MARK: 拖进画面

    private func aim(at point: DropPoint) {
        guard !isClosed else { return }
        if aiming == nil {
            model.dropDestination = .asking
            // 那边答得慢时中间的不用问，只问最新的。
            let (asked, points) = AsyncStream.makeStream(of: DropPoint.self, bufferingPolicy: .bufferingNewest(1))
            aiming = Aim(points: points, asking: Task { [weak self, client] in
                do {
                    try await client.findFolders(under: asked) { [weak self] point, folder in
                        await self?.found(folder, under: point)
                        // 一秒问二十次，人看着已经是跟着走的。
                        try? await Task.sleep(for: .milliseconds(50))
                    }
                } catch {
                    guard let self, !Task.isCancelled else { return }
                    aiming?.found = nil
                    aiming?.hasFailed = true
                    model.dropDestination = .receivingFolder
                }
            })
        }
        aiming?.points.yield(point)
    }

    private func found(_ folder: DropFolder?, under point: DropPoint) {
        guard !Task.isCancelled else { return }
        aiming?.found = (point, folder)
        let destination = folder.map(DropDestination.folder) ?? .receivingFolder
        if model.dropDestination != destination { model.dropDestination = destination }
    }

    private func stopAiming() {
        aiming?.points.finish()
        aiming?.asking.cancel()
        aiming = nil
        if model.dropDestination != .receivingFolder { model.dropDestination = .receivingFolder }
    }

    private func drop(_ items: [URL], at point: DropPoint) {
        let folder = folder(under: point)
        transfer(items.map(\.lastPathComponent), .toHost) { [client] in try await client.send(items, into: folder(), throttle: $0, progress: $1) }
    }

    /// 松手处的文件夹，没有是 nil。要在松手的那一刻就调用，再去等它的答复。
    private func folder(under point: DropPoint) -> @Sendable () async throws -> String? {
        // 松手前刚移动过，答复还没到，就为这个位置再问一次。
        let found = aiming?.found, asksAgain = aiming?.hasFailed != true && found?.point != point
        return { [client] in
            let folder = asksAgain ? try? await client.folder(under: point) : found?.folder
            try Task.checkCancellation()
            return folder?.path
        }
    }

    /// 图片先收进这台 Mac 的临时文件夹，到齐了再当成文件送。送完、取消、给不出来，临时的都删掉。
    private func send(_ pictures: DraggedPictures, into path: String?, at point: DropPoint?) {
        let id = UUID(), inbox = inbox, kind = pictures.kind
        let folder: @Sendable () async throws -> String? = if let point { self.folder(under: point) } else { { path } }
        let arriving = Result { try pictures.receive(into: inbox.folder(for: id)) }.mapError { PictureNotDelivered(kind, because: $0) }
        transfer((try? arriving.get().names) ?? [kind], .toHost, id: id, startsOver: true, waitsFor: kind) { [weak self, client, patienceForPictures] throttle, progress in
            // 等的时候人多半走开了，这台 Mac 自己睡着就下载不下来。
            let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: String(localized: "PeaceDesk 等别的应用给图片"))
            defer {
                inbox.remove(id)
                ProcessInfo.processInfo.endActivity(activity)
            }
            let folder = try await folder(), (files, missing) = try await arriving.get().all(patience: patienceForPictures)
            guard !files.isEmpty else { throw missing.first(where: \.isDiskFull) ?? PictureNotDelivered(kind) }
            await self?.received(files, missing: missing, for: id)
            var result = try await client.send(files, into: folder, throttle: throttle, progress: progress)
            // 说得出是哪一项就行。临时放在哪人没见过，这就要删了。
            for index in result.skipped.indices { result.skipped[index].path = result.skipped[index].path.components(separatedBy: "/\(id.uuidString)/").last ?? "" }
            return result
        }
    }

    /// 等到了：换上真正的名字，没给出来的几个记下来。
    private func received(_ files: [URL], missing: [PictureNotDelivered], for id: Transfer.ID) {
        update(id) {
            ($0.name, $0.waitsFor) = (Self.name(of: files.map(\.lastPathComponent)), nil)
            $0.skipped = missing.map(\.asSkipped)
        }
    }

    // MARK: 给画面让路

    /// 在看画面时文件让着画面，没在看就不限。换了一种网络，以前量到的快慢就不作数了。
    /// - Parameter isLocal: 两台 Mac 在不在同一个网络里。
    func makeRoomForPicture(_ isWatching: Bool, isLocal: Bool) {
        guard speedWhileWatching?.isLocal != (isWatching ? isLocal : nil) else { return }
        speedWhileWatching = isWatching ? FileSpeedWhileWatching(isLocal: isLocal) : nil
        client.throttle.bytesPerSecond = speedWhileWatching?.bytesPerSecond
        _ = client.throttle.takeUsed()
        isHeldBack = false
    }

    /// 每秒一次，照画面那条线刚量到的往返（毫秒）和丢包（0 到 1）来调。
    func adjustSpeed(roundTrip: Double, loss: Double) {
        guard let allowed = speedWhileWatching?.bytesPerSecond else { return }
        let used = client.throttle.takeUsed()
        // 差得多了才改口，不然那句「先保证流畅」会一闪一闪。
        isHeldBack = used > allowed / 10 * (isHeldBack ? 5 : 8)
        speedWhileWatching?.update(roundTrip: roundTrip, loss: loss, used: used, at: .now)
        client.throttle.bytesPerSecond = speedWhileWatching?.bytesPerSecond
    }

    // MARK: 收发

    private typealias Move = @Sendable (_ throttle: TransferThrottle, _ progress: @escaping @Sendable (TransferProgress) -> Void) async throws -> TransferResult

    private static func name(of names: [String]) -> String { names.count == 1 ? names[0] : String(localized: "\(names[0]) 等 \(names.count) 项") }

    private func transfer(_ names: [String], _ direction: Transfer.Direction, id: UUID = UUID(), startsOver: Bool = false, waitsFor: String? = nil, _ move: @escaping Move) {
        guard !names.isEmpty else { return }
        let transfer = Transfer(id: id, name: Self.name(of: names), direction: direction, startsOver: startsOver, waitsFor: waitsFor)
        let throttle = TransferThrottle(sharing: client.throttle)
        model.transfers.insert(transfer, at: 0)
        let task = Task { [weak self] in
            let outcome: Transfer.State
            var skipped: [SkippedItem] = [], sent = 0
            do {
                let result = try await move(throttle) { progress in DispatchQueue.main.async { MainActor.assumeIsolated { self?.show(progress, of: id) } } }
                (skipped, sent) = (result.skipped, result.fileCount)
                if !result.saved.isEmpty { self?.saved[id] = result.saved }
                // 一样都没传成就不能说「已完成」。
                outcome = result.saved.isEmpty && !skipped.isEmpty ? .failed(reason: skipped.count == 1 ? skipped[0].reason.localizedDescription : String(localized: "一项都没有传成")) : .finished
            } catch is SessionEnded {
                outcome = .failed(reason: String(localized: "\(SessionEnded().localizedDescription)。\(transfer.unfinishedFiles.afterStopping)"))
            } catch {
                outcome = error is CancellationError ? .cancelled : .failed(reason: error.localizedDescription)
            }
            self?.finish(id, as: outcome, skipped: skipped.map { String(localized: "\(($0.path as NSString).abbreviatingWithTildeInPath)：\($0.reason.localizedDescription)") }, sent: sent)
        }
        running[id] = (task, throttle, .now)
    }

    /// 从面板拖到访达里的一项：取到正好这个位置，放好了才返回。
    ///
    /// 一起拖的几项，系统会各要各的。稍等一下凑成一批：只连一次，面板里也只有一行。
    private func deliver(_ path: String, to destination: URL) async throws {
        guard !isClosed else { throw CancellationError() }
        try await withCheckedThrowingContinuation { done in
            promised.append((path, destination, done))
            guard promised.count == 1 else { return }
            Task {
                try? await Task.sleep(for: .milliseconds(100))
                fetchPromised()
            }
        }
    }

    private func fetchPromised() {
        let batch = exchange(&promised, with: [])
        transfer(batch.map { ($0.path as NSString).lastPathComponent }, .fromHost, startsOver: true) { [client] throttle, progress in
            try await client.fetch(batch.map { ($0.path, $0.destination) }, throttle: throttle, progress: progress) { index, problem in
                if let problem { batch[index].done.resume(throwing: problem) } else { batch[index].done.resume() }
            }
        }
    }

    private func show(_ progress: TransferProgress, of id: Transfer.ID) {
        let isHeldBack = isHeldBack && running[id]?.throttle.bytesPerSecond != nil
        update(id) {
            ($0.doneBytes, $0.totalBytes, $0.secondsLeft) = (progress.completedBytes, progress.totalBytes, progress.secondsLeft)
            // 几秒就传完的不用说，来不及看。
            $0.yieldsToPicture = isHeldBack && ($0.yieldsToPicture || progress.secondsLeft != nil)
            if progress.isReconnecting { $0.state = .waitingToResume } else { $0.run(at: Int(progress.bytesPerSecond)) }
        }
    }

    private func finish(_ id: Transfer.ID, as outcome: Transfer.State, skipped: [String] = [], sent: Int = 0) {
        let begun = running.removeValue(forKey: id)?.begun
        let folder = saved[id]?.first.map { ($0 as NSString).deletingLastPathComponent }
        let isNews = update(id) {
            ($0.state, $0.savedIn) = (outcome, folder)
            $0.skipped += skipped
            ($0.secondsLeft, $0.yieldsToPicture) = (nil, false)
        }
        guard isNews, let transfer = model.transfers.first(where: { $0.id == id }) else { return }
        if let begun, outcome != .cancelled { onEnded(transfer, sent, begun) }
        // 传成了不打扰人，没传成或者漏了几样才打开面板。
        if case .failed = outcome { model.isShown = true } else if !transfer.skipped.isEmpty { model.isShown = true }
        // 刚存进来的要看得到。
        if transfer.direction == .toHost, folder == model.path, !model.isLoading, !isClosed { open(folder, isAsked: false) }
    }

    /// 已经结束的不再改：取消之后，迟到的进度和结果都不算数。
    @discardableResult
    private func update(_ id: Transfer.ID, _ change: (inout Transfer) -> Void) -> Bool {
        guard let index = model.transfers.firstIndex(where: { $0.id == id }), !model.transfers[index].hasEnded else { return false }
        change(&model.transfers[index])
        return true
    }
}

import AppKit
import PeaceDeskCore
import PeaceDeskShare

/// 在那台 Mac 上复制了文件，要在这台 Mac 上粘贴。
///
/// 在那边复制的多半只在那边用，所以先记着；人离开了远程画面，才取过来放上这台 Mac 的剪贴板。
@MainActor final class CopiedFilesFetcher {
    typealias Fetch = @MainActor (_ copy: FileCopy, _ folder: URL, _ progress: @escaping @Sendable (TransferProgress) -> Void) async throws -> TransferResult

    private struct Fetching {
        let copy: FileCopy
        /// 开始取的时候，这台 Mac 剪贴板的变化计数。
        let change: Int
        let files: PasteboardFiles
        /// 先占了位置，取完之前就可以去粘贴。
        let isReserved: Bool
        var task: Task<Void, Never>?
    }

    /// 几秒就能取完的，先在剪贴板上占好位置，马上去粘贴也对。太多的不占：要是出了事，粘贴的一方要一个一个等过去。
    private static let quick = 3.0, mostReserved = 20
    /// 再久、再大的不自动取，由人来点。
    private static let patience = 30.0, largest: Int64 = 1 << 30

    private let pasteboard: NSPasteboard.Name
    private let folder: ClipboardFolder
    private let seconds: (_ bytes: Int64) -> Double
    private let fetch: Fetch
    private let show: (CopiedFilesStatus?) -> Void
    private let notify: (String) -> Void
    /// 记着、还没取的，和记下时这台 Mac 剪贴板的变化计数。
    private var waiting: (copy: FileCopy, change: Int)?
    private var fetching: Fetching?

    /// - Parameters:
    ///   - seconds: 估一下取这么多要多久。
    ///   - fetch: 取到这个文件夹里。
    ///   - show: 一直显示着的情况，nil 表示没有要说的。
    ///   - notify: 说一声就过去的。
    init(pasteboard: NSPasteboard.Name, folder: ClipboardFolder, seconds: @escaping (_ bytes: Int64) -> Double, fetch: @escaping Fetch,
         show: @escaping (CopiedFilesStatus?) -> Void, notify: @escaping (String) -> Void) {
        self.pasteboard = pasteboard
        self.folder = folder
        self.seconds = seconds
        self.fetch = fetch
        self.show = show
        self.notify = notify
    }

    private var change: Int { NSPasteboard.changeCount(of: pasteboard) }

    /// 那台 Mac 上刚复制了文件。
    func remember(_ copy: FileCopy) {
        forget()
        waiting = (copy, change)
    }

    /// 那台 Mac 上又复制了别的，或者窗口要关了。
    func forget() {
        guard waiting != nil || fetching != nil else { return }
        waiting = nil
        if let fetching {
            self.fetching = nil
            fetching.task?.cancel()
            fetching.files.stop()
        }
        show(nil)
    }

    /// 不自动取的那一份，人点了「取到这台 Mac」。
    func takeWaiting() -> FileCopy? {
        defer { forget() }
        return waiting?.copy
    }

    /// 人离开了远程画面，多半是要粘贴到这边。
    func start() {
        guard let (copy, change) = waiting else { return }
        // 之后在这台 Mac 上又复制过，那边的就不是最新的了。
        guard change == self.change else { return forget() }
        let seconds = copy.bytes.map(seconds) ?? .infinity
        guard seconds <= Self.patience, copy.bytes ?? .max <= Self.largest else { return show(.notFetched(copy)) }
        waiting = nil
        let files = PasteboardFiles(pasteboard), isReserved = seconds <= Self.quick && copy.count <= Self.mostReserved
        if isReserved { files.reserve(copy.count) }
        fetching = Fetching(copy: copy, change: change, files: files, isReserved: isReserved)
        fetching?.task = Task { [weak self, fetch, folder] in
            do {
                let result = try await fetch(copy, folder.folder(for: copy.id)) { progress in DispatchQueue.main.async { MainActor.assumeIsolated { self?.advance(copy, progress) } } }
                guard !result.saved.isEmpty else { throw result.skipped.first?.reason ?? FileProblem(.notFound) }
                guard let self else { return folder.remove(copy.id) }
                finish(copy, result)
            } catch {
                folder.remove(copy.id)
                self?.fail(copy, error)
            }
        }
    }

    private func advance(_ copy: FileCopy, _ progress: TransferProgress) {
        guard let fetching, fetching.copy == copy, !fetching.isReserved else { return }
        show(.fetching(count: copy.count, progress: progress.fraction))
    }

    private func finish(_ copy: FileCopy, _ result: TransferResult) {
        guard let done = fetching, done.copy == copy else { return folder.remove(copy.id) }
        fetching = nil
        show(nil)
        // 取的时候在这台 Mac 上又复制了别的，那个更新，不去盖掉。
        guard done.isReserved || done.change == change, done.files.fill(result.saved.map { URL(fileURLWithPath: $0) }), let placed = done.files.change else { return folder.remove(copy.id) }
        folder.removeWhenReplaced(copy.id, change: placed)
        if let skipped = result.skipped.first {
            notify(String(localized: "那台 Mac 上复制的文件有 \(result.skipped.count) 个没取过来：\(skipped.reason.localizedDescription)。其余的可以粘贴了"))
        } else if !done.isReserved {
            notify(String(localized: "那台 Mac 上复制的文件取过来了，可以粘贴了"))
        }
    }

    private func fail(_ copy: FileCopy, _ error: Error) {
        guard let failed = fetching, failed.copy == copy else { return }
        forget()
        notify(String(localized: "那台 Mac 上复制的文件没取过来：\(error.localizedDescription)"))
    }
}

extension TransferProgress {
    /// 从 0 到 1。
    var fraction: Double { totalBytes > 0 ? min(1, Double(completedBytes) / Double(totalBytes)) : 0 }
}

/// 最近传得多快，拿来估下一次要多久。
struct RecentSpeed {
    private var measured: [ConnectionRoute.Kind: Double] = [:]

    /// 小的不算：时间都花在一来一回上，量出来的不是速度。
    /// - Parameter limit: 开始传的那一刻的，见 `seconds`。
    mutating func record(_ bytes: Int64, in elapsed: Duration, over network: ConnectionRoute.Kind?, limit: Int?) {
        guard let network, bytes >= 1 << 20, elapsed > .zero else { return }
        let seconds = elapsed / .seconds(1), speed = Double(bytes) / seconds
        // 和线路再快也要花的时间差不多：是给画面让路才这么慢，线路有多快还是不知道。
        let isHeldBack = limit.map { seconds < 2 * Self.seconds(for: bytes, over: network, limit: Double($0), full: .infinity) } ?? false
        measured[network] = isHeldBack ? max(speed, full(on: network)) : speed
    }

    /// - Parameter limit: 正给画面让路时，现在每秒最多这么多字节。这只是起步，网络有富余就一秒秒加上去，见 `FileSpeedWhileWatching`。
    func seconds(for bytes: Int64, over network: ConnectionRoute.Kind?, limit: Int?) -> Double {
        Self.seconds(for: bytes, over: network, limit: limit.map(Double.init) ?? .infinity, full: full(on: network ?? .privateNetwork))
    }

    /// 还没在这种网络上传过时，局域网按 30 MB/s，私有网络按 1 MB/s。
    private func full(on network: ConnectionRoute.Kind) -> Double { measured[network] ?? (network == .localNetwork ? 30_000_000 : 1_000_000) }

    private static func seconds(for bytes: Int64, over network: ConnectionRoute.Kind?, limit: Double, full: Double) -> Double {
        // 同一个网络碰到过头以后，也是慢慢来的那种。比那种的起点还低，是线路刚堵过，量出来就这么宽，加不上去。
        let ramps: [FileSpeedWhileWatching.Ramp] = network == .localNetwork ? [.sameNetwork, .careful] : [.careful]
        guard limit < full, let growth = ramps.first(where: { limit >= Double($0.start) })?.growth else { return Double(bytes) / min(limit, full) }
        let untilFull = log(full / limit) / log(growth), sentUntilFull = (full - limit) / (growth - 1)
        guard Double(bytes) > sentUntilFull else { return log(1 + Double(bytes) * (growth - 1) / limit) / log(growth) }
        return untilFull + (Double(bytes) - sentUntilFull) / full
    }
}

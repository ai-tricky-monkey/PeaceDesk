import PeaceDeskCore
import PeaceDeskShare
import Foundation

/// 在这台 Mac 上复制了文件，要在那台 Mac 上粘贴：传过去，放上那边的剪贴板。
///
/// 小的一开始用那台 Mac 就传，在那边点菜单里的「粘贴」也对；大的等按了 ⌘V 再传，免得白传。
@MainActor final class CopiedFilesSender {
    typealias Send = @MainActor (_ files: [URL], _ progress: @escaping @Sendable (TransferProgress) -> Void) async throws -> TransferResult

    private struct Sending {
        /// 同一份停下以后可以再传一次。读盘卡住时，上一次很久以后才报出结果，不能算到这一次头上。
        let id = UUID()
        let change: Int
        let count: Int
        /// 人按过 ⌘V，在等它。
        var isAwaited = false
        var progress = 0.0
        var task: Task<Void, Never>?
    }

    private static let quick = 3.0

    private let paste: PasteHold
    private let newestCopy: () -> (change: Int, status: LocalCopy.Status)
    private let seconds: (_ bytes: Int64) -> Double
    private let send: Send
    private let arrived: (_ change: Int) -> Void
    private let show: (CopiedFilesStatus?) -> Void
    private let notify: (String) -> Void
    private let gaveWay: () -> Void
    private var sending: Sending?

    /// - Parameters:
    ///   - newestCopy: 本机剪贴板眼前这一份，和它送到了没有。
    ///   - seconds: 估一下传这么多要多久。
    ///   - send: 传过去并放上那边的剪贴板，返回时已经可以粘贴。
    ///   - arrived: 这一份不用再送了。
    ///   - show: 一直显示着的情况，nil 表示没有要说的。
    ///   - notify: 说一声就过去的。
    ///   - gaveWay: 又复制了别的，人在等的这一份没传完就停了。
    init(paste: PasteHold, newestCopy: @escaping () -> (change: Int, status: LocalCopy.Status), seconds: @escaping (_ bytes: Int64) -> Double, send: @escaping Send,
         arrived: @escaping (_ change: Int) -> Void, show: @escaping (CopiedFilesStatus?) -> Void, notify: @escaping (String) -> Void, gaveWay: @escaping () -> Void) {
        self.paste = paste
        self.newestCopy = newestCopy
        self.seconds = seconds
        self.send = send
        self.arrived = arrived
        self.show = show
        self.notify = notify
        self.gaveWay = gaveWay
    }

    /// 本机剪贴板有了变化，或者人刚开始用那台 Mac。
    func refresh() {
        let copy = newestCopy()
        guard case .files(let files) = copy.status else { return giveWay() }
        guard sending?.change != copy.change else { return }
        giveWay()
        if let bytes = files.bytes, seconds(bytes) <= Self.quick { start(files.urls, copy.change) }
    }

    private func giveWay() {
        let wasAwaited = sending?.isAwaited == true
        stop()
        if wasAwaited { gaveWay() }
    }

    /// 人在那边按了 ⌘V，正等着，再大也传。
    func hurry() {
        let copy = newestCopy()
        guard case .files(let files) = copy.status else { return }
        if sending?.change != copy.change {
            stop()
            start(files.urls, copy.change)
        }
        sending?.isAwaited = true
        report()
    }

    /// 已经收下的留在那边的缓存里，过后自己会清掉。
    func stop() {
        guard let stopped = sending else { return }
        sending = nil
        stopped.task?.cancel()
        if stopped.isAwaited { show(nil) }
    }

    private func start(_ files: [URL], _ change: Int) {
        let new = Sending(change: change, count: files.count), id = new.id
        sending = new
        sending?.task = Task { [weak self, send] in
            do {
                let result = try await send(files) { progress in DispatchQueue.main.async { MainActor.assumeIsolated { self?.advance(id, progress) } } }
                guard !result.saved.isEmpty else { throw result.skipped.first?.reason ?? FileProblem(.notFound) }
                self?.finish(id, result)
            } catch {
                self?.fail(id, error)
            }
        }
    }

    private func advance(_ id: UUID, _ progress: TransferProgress) {
        guard sending?.id == id else { return }
        sending?.progress = progress.fraction
        report()
    }

    /// 没有人在等的时候不提。
    private func report() {
        guard let sending, sending.isAwaited else { return }
        show(.sending(count: sending.count, progress: sending.progress, pastes: paste.isHeld))
    }

    private func finish(_ id: UUID, _ result: TransferResult) {
        guard let done = sending, done.id == id else { return }
        sending = nil
        if done.isAwaited { show(nil) }
        if let skipped = result.skipped.first {
            notify(String(localized: "有 \(result.skipped.count) 个文件没有传到那台 Mac：\(skipped.reason.localizedDescription)"))
        } else if done.isAwaited, !paste.isHeld {
            // 等的时候人又去做别的了，这时自己粘贴，会粘到不该粘的地方。
            notify(String(localized: "文件传好了，再按一次 ⌘V"))
        }
        arrived(done.change)
    }

    private func fail(_ id: UUID, _ error: Error) {
        guard let failed = sending, failed.id == id else { return }
        sending = nil
        if failed.isAwaited {
            show(nil)
            paste.giveUp(nil)
            notify(String(localized: "文件没有传到那台 Mac：\(error.localizedDescription)"))
        }
        // 那边又复制了别的，那个更新，再按 ⌘V 要粘贴的是它。
        if (error as? FileProblem)?.kind == .clipboardChanged { arrived(failed.change) }
    }
}

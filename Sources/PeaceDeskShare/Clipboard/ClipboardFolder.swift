import AppKit
import PeaceDeskCore
import Synchronization

/// 从另一台 Mac 复制过来的文件放在这里，一次复制一个文件夹，名字就是它的编号。
///
/// 不放进「下载」：人只是想粘贴，不想多留一份。
public final class ClipboardFolder: Sendable {
    /// 只有测试会改。
    struct Timing: Sendable {
        /// 隔多久看一眼剪贴板换了没有。
        var check = Duration.seconds(60)
        /// 剪贴板换了以后再留多久。访达拷大文件、聊天软件发文件时可能还在读。传到一半断了线的也留这么久，等对方回来接着传。
        var grace = Duration.seconds(600)
    }

    private enum Stage {
        /// 对方正在传。开始的时候，这边剪贴板的变化计数是 `since`。连接断了就有 `removal`，到时候还没有再连上来就删。
        case arriving(since: Int, removal: Task<Void, Never>? = nil)
        /// 放上过剪贴板了，什么时候删已经有人管。
        case placed
    }

    private let root: URL
    private let pasteboard: NSPasteboard.Name
    private let timing: Timing
    private let stages = Mutex<[UUID: Stage]>([:])

    /// - Parameter root: 专给这个用，别的东西不能放在里面。
    public convenience init(root: URL, pasteboard: NSPasteboard.Name) { self.init(root: root, pasteboard: pasteboard, timing: Timing()) }

    init(root: URL, pasteboard: NSPasteboard.Name, timing: Timing) { (self.root, self.pasteboard, self.timing) = (root, pasteboard, timing) }

    /// 在应用自己的缓存里。
    public static func inCaches(for pasteboard: NSPasteboard.Name) -> ClipboardFolder {
        ClipboardFolder(root: URL.cachesDirectory.appending(path: "\(Bundle.main.bundleIdentifier ?? "PeaceDesk")/Clipboard"), pasteboard: pasteboard)
    }

    /// 从别的应用里拖来的图片放在旁边另一个文件夹里。它们不上剪贴板，没有别人在读，打开应用时可以当场清空。
    public var forDraggedPictures: ClipboardFolder { ClipboardFolder(root: root.deletingLastPathComponent().appending(path: "DraggedPictures"), pasteboard: pasteboard, timing: timing) }

    /// 这一次复制的放在哪。不去建它，收的时候会建。
    public func folder(for id: UUID) -> URL { root.appending(path: id.uuidString, directoryHint: .isDirectory) }

    /// 是另一台 Mac 带过来的，不是人在这台 Mac 上另外复制的。
    public func contains(_ file: URL) -> Bool {
        Self.id(of: file).map { folder(for: $0).resolvingSymlinksInPath().path == file.deletingLastPathComponent().resolvingSymlinksInPath().path } ?? false
    }

    private static func id(of file: URL) -> UUID? { UUID(uuidString: file.deletingLastPathComponent().lastPathComponent) }

    // MARK: 对方传来，放上这台 Mac 的剪贴板

    /// 对方要开始传了。断线重连时会再说一遍，以第一次为准。
    func expect(_ id: UUID) -> URL {
        // 应用中途退出，没来得及删的。
        removeLeftovers(untouchedFor: 86_400)
        let change = NSPasteboard.changeCount(of: pasteboard)
        stages.withLock { stages in
            switch stages[id] {
            case nil: stages[id] = .arriving(since: change)
            case .arriving(let since, let removal):
                removal?.cancel()
                stages[id] = .arriving(since: since)
            case .placed: break
            }
        }
        return folder(for: id)
    }

    /// 连接没了，不管是断了线还是人不要了，这边看不出来。过一阵还没有再连上来，收下的就删掉。
    func connectionEnded(_ id: UUID) {
        stages.withLock { stages in
            guard case .arriving(let since, nil) = stages[id] else { return }
            stages[id] = .arriving(since: since, removal: Task.detached(priority: .background) { [self] in
                try? await Task.sleep(for: timing.grace)
                // 在锁里再认一次：正好这时候又连上来的，会先取消这个任务。
                let isAbandoned = self.stages.withLock { stages in
                    guard !Task.isCancelled else { return false }
                    stages[id] = nil
                    return true
                }
                if isAbandoned { remove(id) }
            })
        }
    }

    /// 收齐了，放上剪贴板。开始传以后这边又复制了别的，那个更新，不去盖掉。
    /// - Parameter count: 应该有几项。断线很久才回来时，先前收下的可能已经被清掉了。
    func putOnPasteboard(_ id: UUID, count: Int) async throws {
        let stage = stages.withLock { $0[id] }
        // 上一次放好了，只是答复丢在了路上。
        if case .placed = stage { return }
        guard case .arriving(let since, _) = stage else { throw FileProblem(.notFound) }
        let folder = folder(for: id), names = try OpenedFile(String(localized: "打开文件夹")) { open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }.names()
        let files = names.filter { !FileName.isPartial($0) }.sorted().map { folder.appending(path: $0) }
        guard count > 0, files.count >= count else { throw FileProblem(.notFound) }
        let isPlaced = await withCheckedContinuation { done in
            ClipboardSync.queue(for: pasteboard).async { [self] in
                let change = NSPasteboard.withExclusiveUse(of: pasteboard) { $0.changeCount == since ? PasteboardFiles.write(files, to: $0) : nil }
                if let change { removeWhenReplaced(id, change: change) } else { remove(id) }
                done.resume(returning: change != nil)
            }
        }
        guard isPlaced else { throw FileProblem(.clipboardChanged) }
    }

    // MARK: 清理

    /// 已经在剪贴板上了，等换了别的再删。应用要是先退出了，下次打开时删。
    /// - Parameter change: 放上去的那一次变化。
    public func removeWhenReplaced(_ id: UUID, change: Int) {
        stages.withLock { $0[id] = .placed }
        Task.detached(priority: .background) { [self] in
            repeat { try? await Task.sleep(for: timing.check) } while NSPasteboard.changeCount(of: pasteboard) == change
            await removeAfterGrace(id)
        }
    }

    /// 已经给出去了，不在剪贴板上。
    public func removeLater(_ id: UUID) {
        stages.withLock { $0[id] = .placed }
        Task.detached(priority: .background) { [self] in await removeAfterGrace(id) }
    }

    private func removeAfterGrace(_ id: UUID) async {
        try? await Task.sleep(for: timing.grace)
        remove(id)
    }

    /// 只会删掉一次复制的那个文件夹：位置是从编号算出来的，出不了这里。
    public func remove(_ id: UUID) {
        stages.withLock { $0[id] = nil }
        let folder = folder(for: id)
        var status = stat()
        guard lstat(folder.path, &status) == 0, status.isFolder else { return }
        try? FileManager.default.removeItem(at: folder)
    }

    /// 打开应用时调：上次崩了、被强退，没来得及删的。这一次打开以后才来的不动。
    public func removeLeftoversAtLaunch() {
        forDraggedPictures.removeAll()
        removeLeftovers()
        // 刚动过的先留着，访达可能还在读。应用一开就是几个星期，不能留到下一次打开。
        Task.detached(priority: .background) { [self, launched = Date.now] in
            try? await Task.sleep(for: timing.grace)
            removeLeftovers(changedBefore: launched)
        }
    }

    /// 名单现在就列好，删的时候又有新的来也不会删到。
    private func removeAll() {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        DispatchQueue.global(qos: .background).async { [self] in names.compactMap(UUID.init(uuidString:)).forEach(remove) }
    }

    /// 以前没来得及删的。还在剪贴板上的不动，随时会被粘贴。
    /// - Parameter age: 这么多秒没有动静的才删。
    public func removeLeftovers(untouchedFor age: TimeInterval = 600) { removeLeftovers(changedBefore: .now - age) }

    private func removeLeftovers(changedBefore time: Date) {
        ClipboardSync.queue(for: pasteboard).async { [self] in
            guard let folder = try? OpenedFile(String(localized: "打开文件夹"), { open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }), let names = try? folder.names() else { return }
            let old = names.compactMap { name in UUID(uuidString: name).flatMap { $0.uuidString == name ? $0 : nil } }.filter { id in
                if case .placed = stages.withLock({ $0[id] }) { return false }
                guard let status = try? folder.status(of: id.uuidString) else { return false }
                return status.changed < time
            }
            guard !old.isEmpty else { return }
            let reader = ClipboardReader(pasteboard)
            var kept: Set<UUID> = []
            if reader.types.contains(.writtenByPeaceDesk) {
                // 系统不让读，就不知道剪贴板上是哪一份，都先留着。
                guard ![.ask, .alwaysDeny].contains(NSPasteboard.withExclusiveUse(of: pasteboard) { $0.accessBehavior }) else { return }
                kept = Set(reader.fileURLs.compactMap(Self.id))
            }
            for id in old where !kept.contains(id) { DispatchQueue.global(qos: .background).async { self.remove(id) } }
        }
    }
}

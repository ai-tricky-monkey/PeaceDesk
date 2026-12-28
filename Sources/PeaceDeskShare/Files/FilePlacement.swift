import PeaceDeskCore
import Foundation
import Synchronization

extension FileClient {
    /// 把每一项取到正好给定的位置，名字也照给的：拖到访达里时，放在哪、叫什么由系统定。
    ///
    /// 先取到同一个磁盘上的临时文件夹，收好一项就搬过去一项：在那边看不到半截的，没取成的什么都不留下。
    /// 断线会自动重连并接着传；取消和出错后再取，要从头来。
    /// - Parameter settled: 第几项放好了（nil），或者确定放不成了。每一项恰好说一次，返回或抛错之前都会说完。
    public func fetch(_ items: [(path: String, destination: URL)], throttle: TransferThrottle? = nil, progress: @escaping @Sendable (TransferProgress) -> Void = { _ in },
                      settled: @escaping @Sendable (_ index: Int, _ problem: (any Error)?) -> Void) async throws -> TransferResult {
        guard let first = items.first else { return TransferResult() }
        let placements = FilePlacements(items, settled)
        do {
            let folder = try Self.temporaryFolder(beside: first.destination)
            defer { try? FileManager.default.removeItem(at: folder) }
            var result = try await fetch(items.map(\.path), into: folder, throttle: throttle, progress: progress, settled: placements.place)
            result.saved = placements.placed
            result.skipped += placements.skipped
            placements.giveUp(FileProblem(.notFound))
            return result
        } catch {
            placements.giveUp(error)
            throw error
        }
    }

    private static func temporaryFolder(beside destination: URL) throws -> URL {
        let parent = destination.deletingLastPathComponent()
        if let folder = try? FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: parent, create: true) { return folder }
        // 有的网络盘给不出临时文件夹，就在旁边建一个看不见的。
        let folder = parent.appendingPathComponent(".peacedesk-" + UUID().uuidString)
        do { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false) } catch { throw FileProblem(error, String(localized: "新建临时文件夹")) }
        return folder
    }
}

/// 每一项各有各的去处，也各有一个人在等：漏掉哪一项，访达就会一直等着它。
private final class FilePlacements: Sendable {
    private struct State {
        var waiting: [(index: Int, path: String, destination: URL)]
        var placed: [String] = []
        var skipped: [SkippedItem] = []
    }

    private let state: Mutex<State>
    private let settled: @Sendable (Int, (any Error)?) -> Void

    init(_ items: [(path: String, destination: URL)], _ settled: @escaping @Sendable (Int, (any Error)?) -> Void) {
        state = Mutex(State(waiting: items.enumerated().map { ($0.offset, $0.element.path, $0.element.destination) }))
        self.settled = settled
    }

    var placed: [String] { state.withLock { $0.placed } }
    /// 取回来了，却放不到要去的地方。
    var skipped: [SkippedItem] { state.withLock { $0.skipped } }

    /// `path` 收好了，现在在 `received` 里说的地方，把它搬过去。
    func place(_ path: String, _ received: Result<String, FileProblem>) {
        guard let item = state.withLock({ state in state.waiting.firstIndex { $0.path == path }.map { state.waiting.remove(at: $0) } }) else { return }
        do {
            try Self.move(received.get(), to: item.destination)
            state.withLock { $0.placed.append(item.destination.path) }
            settled(item.index, nil)
        } catch {
            // 没取回来的，结果里已经有了。
            if case .success = received { state.withLock { $0.skipped.append(SkippedItem(path: path, reason: error as? FileProblem ?? FileProblem(error, String(localized: "放过去")))) } }
            settled(item.index, error)
        }
    }

    private static func move(_ received: String, to destination: URL) throws {
        do { try FileManager.default.moveItem(atPath: received, toPath: destination.path) } catch CocoaError.fileWriteFileExists {
            throw FileProblem(.illegalName, String(localized: "那里已经有同名的了"))
        } catch {
            throw FileProblem(error, String(localized: "放过去"))
        }
    }

    /// 还没交代的都不会来了。
    func giveUp(_ error: any Error) {
        for item in state.withLock({ exchange(&$0.waiting, with: []) }) { settled(item.index, error) }
    }
}

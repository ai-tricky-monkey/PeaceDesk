import PeaceDeskCore
import Foundation
import Synchronization

/// 人在这台 Mac 上刚复制或正拖着的文件。
public struct LocalFiles: Equatable, Sendable {
    public let urls: [URL]
    /// 一共多大。里面有文件夹、一时数不完时是 nil。
    public let bytes: Int64?
}

extension LocalFiles {
    /// 顺便数一数有多大，最多花半秒。
    public init(_ urls: [URL]) { self.init(urls: urls, bytes: FileTree.totalBytes(of: urls)) }
}

/// 人在这台 Mac 上复制或拖动的文件，另一台 Mac 凭编号就能取，不管它们在不在平时允许的范围里：是人自己选中的。
///
/// 只认最近一次复制和最近一次拖动，又来一次，上一次就作废，只有正在取的能取完。路径只记在这里，对方只说编号和名字。
public final class PickedFiles: Sendable {
    public enum Action: Sendable { case copy, drag }

    /// 一次选中的。
    fileprivate final class Pick: Sendable {
        let id = UUID()
        /// 给对方看的名字，和它真正在哪。
        let paths: [String: String]

        init(_ urls: [URL]) {
            paths = urls.reduce(into: [:]) { paths, url in
                let name = url.lastPathComponent, folder = url.deletingLastPathComponent().path
                // 整个启动盘的名字是「/」，不能这样取。几个文件夹里各选了一个同名的，后面的换个名字。
                guard name != "/", let unique = FileName.candidates(for: name).first(where: { paths[$0] == nil }) else { return }
                paths[unique] = ((try? AllowedRoots.realPath(folder)) ?? folder).appendingComponent(name)
            }
        }

        /// 打开选中的某一个，或者它里面的某一项。中间哪一级是符号链接都不行。
        func open(_ path: ArraySlice<String>) throws -> OpenedFile {
            guard let name = path.first, let top = paths[name] else { throw FileProblem(.notFound) }
            let inner = Array(path.dropFirst())
            if !inner.isEmpty { try FileName.check(inner) }
            let real = inner.reduce(top) { $0.appendingComponent($1) }
            return try OpenedFile(String(localized: "打开")) { Darwin.open(real, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC) }
        }

        func folder(_ copy: String) -> RemoteFolder {
            let entries = paths.map { name, path in
                var status = stat()
                // 查不到的也列出来，取的时候再说明原因。
                lstat(path, &status)
                return RemoteFolder.Entry(name: name, isFolder: status.isFolder, size: status.isFolder ? 0 : status.st_size, modified: FileVersion(status).modified, isHidden: false)
            }
            return RemoteFolder(path: copy, parent: nil, entries: entries, omitted: 0, roots: [])
        }
    }

    private struct State {
        var latest: [Action: Pick] = [:]
        /// 有连接拿着的。作废以后，还在取的那条连接断了换一条，也要找得到。
        var held: [Held] = []
    }

    private struct Held { weak var pick: Pick? }

    private let state = Mutex(State())

    public init() {}

    /// 登记这一次的，上一次就此作废。一个能取的都没有时返回 nil。
    public func pick(_ files: LocalFiles, by action: Action) -> FileCopy? {
        let pick = Pick(files.urls)
        state.withLock { $0.latest[action] = pick.paths.isEmpty ? nil : pick }
        return pick.paths.isEmpty ? nil : FileCopy(id: pick.id, count: pick.paths.count, bytes: files.bytes)
    }

    /// 又复制了别的，或者松了手。
    public func forget(_ action: Action) { state.withLock { $0.latest[action] = nil } }

    /// 剪贴板换了内容。
    /// - Parameters:
    ///   - files: 复制的是文件时带着它们。
    ///   - folder: 对方带过来的放在这里。它们又被剪贴板管理器重写了一遍，不算人复制的。
    public func copied(_ files: LocalFiles?, besides folder: ClipboardFolder) -> FileCopy? {
        guard let files, !files.urls.allSatisfy(folder.contains) else {
            forget(.copy)
            return nil
        }
        return pick(files, by: .copy)
    }

    fileprivate func hold(_ id: UUID) -> Pick? {
        state.withLock { state in
            state.held.removeAll { $0.pick == nil }
            if let pick = state.held.lazy.compactMap(\.pick).first(where: { $0.id == id }) { return pick }
            guard let pick = state.latest.values.first(where: { $0.id == id }) else { return nil }
            state.held.append(Held(pick: pick))
            return pick
        }
    }
}

extension FileCopy {
    fileprivate static let prefix = "picked:"

    /// 浏览和取回时当文件夹的路径用，里面就是选中的那几项。平常的路径都以「/」开头，不会混。
    public var path: String { Self.prefix + id.uuidString }

    /// 去掉编号。每复制一次编号都不同，去掉了才看得出是不是同一个文件。平常的路径返回 nil。
    static func pathWithoutID(_ path: String) -> String? {
        // 编号固定 36 个字。
        path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count + 36)) : nil
    }
}

/// 一条连接能看到的文件：平时允许的范围，加上人刚复制、正拖着的。
final class ReadableFiles: Sendable {
    private let roots: AllowedRoots, picked: PickedFiles
    /// 这条连接取过的。作废以后也让它取完：取到一半，人在那边又复制了别的，不该半途而废。
    private let held = Mutex<[UUID: PickedFiles.Pick]>([:])

    init(roots: AllowedRoots, picked: PickedFiles) { (self.roots, self.picked) = (roots, picked) }

    func open(_ path: String) throws -> OpenedFile {
        guard let (pick, inner) = try find(path) else { return try roots.open(path) }
        return try pick.open(inner)
    }

    func list(_ path: String?, limit: Int) throws -> RemoteFolder {
        guard let path, let (pick, inner) = try find(path) else { return try roots.list(path, limit: limit) }
        // 里面的文件夹整个取走，用不着一层层看。
        guard inner.isEmpty else { throw FileProblem(.unsupported) }
        return pick.folder(path)
    }

    /// 断了线。对方可能隔一阵才换一条连接回来接着取，这期间人又复制了别的也要接得上。
    func keep(for time: Duration) {
        let picks = held.withLock { Array($0.values) }
        guard !picks.isEmpty else { return }
        Task.detached(priority: .background) {
            try? await Task.sleep(for: time)
            withExtendedLifetime(picks) {}
        }
    }

    /// 平常的路径返回 nil。
    private func find(_ path: String) throws -> (PickedFiles.Pick, inner: ArraySlice<String>)? {
        guard path.hasPrefix(FileCopy.prefix) else { return nil }
        // 按字节分：斜杠后面跟着组合字符时，Swift 把它们当成一个字。
        let parts = path.utf8.dropFirst(FileCopy.prefix.utf8.count).split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
        guard let id = UUID(uuidString: parts[0]) else { throw FileProblem(.notFound) }
        let pick = held.withLock { held in
            if held[id] == nil { held[id] = picked.hold(id) }
            return held[id]
        }
        guard let pick else { throw FileProblem(.notFound, String(localized: "那台 Mac 上又复制了别的")) }
        return (pick, parts.dropFirst())
    }
}

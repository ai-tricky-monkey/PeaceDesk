import PeaceDeskCore
import Foundation

/// 被控端允许浏览、取回和存进去的范围。
struct AllowedRoots: Sendable {
    private let folders: [String]

    init(_ folders: [URL]) { self.folders = folders.map(\.path) }

    /// 几个起点，符号链接已解析。外接盘会插拔，所以每次重新算。
    private var resolved: [String] { folders.compactMap { try? Self.realPath($0) } }

    /// 打开范围内的文件或文件夹。
    ///
    /// 先解析符号链接再比对范围，然后要求整条路径都没有符号链接才打开：
    /// 比对之后中间某一级被换掉，打开会失败，不会读到范围之外。
    func open(_ path: String) throws -> OpenedFile {
        let real = try resolve(path)
        return try OpenedFile(String(localized: "打开")) { Darwin.open(real, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC) }
    }

    /// 打开要往里存东西的文件夹。
    ///
    /// 比浏览严：以点开头的文件夹和「资源库」里放的是会自动运行、会改变系统行为的东西，不许远程往里加。
    func openForReceiving(_ path: String) throws -> OpenedFile {
        let folder = try open(path)
        guard try folder.status.isFolder else { throw FileProblem(.notAFolder) }
        // 按打开的这个再认一次它在哪。
        try Self.checkReceiving(folder.path, in: resolved)
        return folder
    }

    /// 能往里存东西的话，它的完整路径和主目录。
    ///
    /// 只看属性、不打开：人拖着文件经过「文稿」时还没松手，一打开那台 Mac 上就弹出授权提示。
    func receivingFolder(at path: String) -> (path: String, home: String)? {
        let roots = resolved
        var status = stat()
        guard let home = roots.first, let real = try? resolve(path), lstat(real, &status) == 0, status.isFolder, (try? Self.checkReceiving(real, in: roots)) != nil,
              // 列着各个外接盘的那一层，自己不能存东西。
              real == home || !roots.contains(real) else { return nil }
        return (real, home)
    }

    private static func checkReceiving(_ real: String, in roots: [String]) throws {
        guard let root = roots.first(where: { contains(real, in: [$0]) }) else { throw FileProblem(.outsideRoots) }
        let below = real.utf8.dropFirst(root.utf8.count).split(separator: UInt8(ascii: "/"))
        let isLibrary = root == roots.first && below.first.map { String(Substring($0)).lowercased() } == "library"
        guard !isLibrary, !below.contains(where: { $0.first == UInt8(ascii: ".") }) else { throw FileProblem(.outsideRoots, String(localized: "这里存的是系统和应用自己用的东西")) }
    }

    /// 范围内的几个文件现在在哪，已经不在的略过。
    func locate(_ paths: [String]) throws -> [URL] {
        let found = try paths.compactMap { path throws -> URL? in
            do { return URL(filePath: try resolve(path)) } catch let problem as FileProblem where problem.kind == .notFound { return nil }
        }
        guard !found.isEmpty else { throw FileProblem(.notFound) }
        return found
    }

    /// - Parameter path: nil 表示第一个起点。
    func list(_ path: String?, limit: Int) throws -> RemoteFolder {
        let roots = resolved
        guard let start = path ?? roots.first else { throw FileProblem(.notFound) }
        let folder = try open(start)
        guard try folder.status.isFolder else { throw FileProblem(.notAFolder) }
        let real = try folder.path, names = try folder.names()
        let entries = names.prefix(limit).map { name in
            // 查不到详情的也要列出名字，点开时再说明原因。
            var status = (try? folder.status(of: name)) ?? stat(), isStartupDisk = false
            if status.isSymbolicLink {
                let link = real.appendingComponent(name)
                // 外接盘那一层里总有启动盘，它是指向「/」的链接，那里不让看。
                isStartupDisk = (try? Self.realPath(link)) == "/"
                // 指向范围之内的按目标显示，指到外面的不去查。只看属性、不打开：目标在「文稿」里的话，打开会弹出授权提示。
                if let target = try? folder.status(of: resolve(link)) { status = target }
            }
            return RemoteFolder.Entry(name: name, isFolder: status.isFolder, size: status.isFolder ? 0 : status.st_size, modified: FileVersion(status).modified,
                                      isHidden: name.hasPrefix(".") || status.st_flags & UInt32(UF_HIDDEN) != 0 || isStartupDisk)
        }
        let above = (real as NSString).deletingLastPathComponent
        return RemoteFolder(path: real, parent: real != above && Self.contains(above, in: roots) ? above : nil, entries: entries,
                            omitted: names.count - min(limit, names.count), roots: roots)
    }

    private func resolve(_ path: String) throws -> String {
        guard path.utf8.first == UInt8(ascii: "/"), !path.utf8.contains(0) else { throw FileProblem(.illegalName, String(localized: "要给出完整路径")) }
        let real = try Self.realPath(path)
        guard Self.contains(real, in: resolved) else { throw FileProblem(.outsideRoots) }
        return real
    }

    /// 逐字节比。Swift 的字符串比较把写法不同的同一个字算作相等，磁盘上却可能是两个文件。
    private static func contains(_ path: String, in roots: [String]) -> Bool {
        roots.contains { root in
            path.utf8.elementsEqual(root.utf8) || path.utf8.starts(with: (root == "/" ? root : root + "/").utf8)
        }
    }

    static func realPath(_ path: String) throws -> String {
        guard let real = realpath(path, nil) else { throw FileProblem(code: errno, String(localized: "查找")) }
        defer { free(real) }
        return String(cString: real)
    }
}

extension String {
    /// 不用 NSString 的拼接：它会改写连续的斜杠和「~」。
    func appendingComponent(_ name: String) -> String { hasSuffix("/") ? self + name : self + "/" + name }
}

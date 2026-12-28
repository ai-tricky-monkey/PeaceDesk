import CryptoKit
import PeaceDeskCore
import PeaceDeskLink
import Foundation

/// 把对方发来的内容安全地放进一个文件夹。被控端收文件、主控端取回，用的都是它。
///
/// 路径逐级打开，每一级都不跟随符号链接，之后只通过打开的描述符读写：检查之后再把某一级换成符号链接，内容也写不到别处。
actor FileReceiver {
    private let queue = DispatchSerialQueue(label: "peacedesk.files.write", qos: .utility)
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    /// 还没收完的临时文件，一直独占着。
    private struct Partial {
        let file: OpenedFile
        let folder: OpenedFile
        let name: String
        var size: Int64
        /// 名字是随机的，下次找不到，停下时留着没有用。
        var isOneTime = false
    }

    private struct Incoming {
        var partial: Partial
        let name: String
        let version: FileVersion
        let permissions: UInt16
        var hash = SHA256()
    }

    private static let partialMark = "io.peacedesk.partial"
    private static let folderMark = "io.peacedesk.unfinished"
    private static let quarantineMark = "com.apple.quarantine"

    private let openDestination: @Sendable () throws -> OpenedFile
    private let refusesHiddenNames: Bool
    private let limits: FileLimits
    /// 在哪里留下了半截，记在这里。
    private let partialFolders: PartialFolders?
    /// 要用的文件被占着时等到什么时候。
    ///
    /// 占着的多半是一条已经断了、自己还不知道的旧连接，它太久没有动静就会放手。等到了就能接着传，不用从头来。
    private var lockDeadline = ContinuousClock.now

    private var root: OpenedFile?
    private var folder: OpenedFile?
    /// 当前文件夹是上次没传完的，里面已经有一些了。
    private var isContinuing = false
    private var batch: [FileOffer] = []
    private var partials: [Int: Partial] = [:]
    private var incoming: Incoming?
    private var quarantine: Data?

    /// 放进本机指定的位置，不存在就新建。
    init(destination: URL, limits: FileLimits = FileLimits(), partialFolders: PartialFolders? = nil) {
        openDestination = {
            do { try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true) } catch { throw FileProblem(error, String(localized: "新建文件夹")) }
            // 这个位置由本机指定，它自己可以是符号链接；里面的每一级都不行。
            return try OpenedFile(String(localized: "打开文件夹")) { open(destination.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC) }
        }
        refusesHiddenNames = false
        self.limits = limits
        self.partialFolders = partialFolders
    }

    /// 放进对方选的文件夹。
    ///
    /// 直接放在里面的不收以点开头的名字：主目录里的「.zshrc」这类，一放进去下次开终端就会运行。
    init(chosen folder: String, in roots: AllowedRoots, limits: FileLimits, partialFolders: PartialFolders?) {
        openDestination = { try roots.openForReceiving(folder) }
        refusesHiddenNames = true
        self.limits = limits
        self.partialFolders = partialFolders
    }

    private func checkTopName(_ name: String) throws {
        try FileName.check(name)
        guard !refusesHiddenNames || !name.hasPrefix(".") else { throw FileProblem(.illegalName, String(localized: "以点开头的只能存到「下载 → PeaceDesk」")) }
    }

    /// 停下来，半截留着，下次接着传。
    func suspend() {
        letGo()
        partials = [:]
        batch = []
    }

    /// 新的一批或另一个文件夹开始了。
    private func startOver() {
        suspend()
        lockDeadline = .now + limits.silence + .seconds(1)
    }

    /// 放下正在收的这一个。
    private func letGo() {
        if let partial = incoming?.partial {
            if partial.isOneTime { remove(partial) } else { rememberPartial(in: partial.folder) }
        }
        incoming = nil
    }

    private func remove(_ partial: Partial) { partial.folder.remove(partial.name) }

    private func rememberPartial(in folder: OpenedFile) {
        if let partialFolders, let path = try? folder.path { partialFolders.add(path) }
    }

    /// 收工，放开所有文件。
    func close() {
        suspend()
        folder = nil
        root = nil
    }

    // MARK: 文件夹

    /// 打开这次要放的顶层文件夹。已有同名的不合并，另起「名字 2」；上次没传完的同一个文件夹接着用。
    func openFolder(named name: String, source: String) throws -> (name: String, path: String) {
        startOver()
        folder = nil
        try checkTopName(name)
        let root = try openRoot(), mark = Data(FileName.digest(source).utf8)
        for candidate in FileName.candidates(for: name) {
            let opened: OpenedFile
            if mkdirat(root.descriptor, candidate, 0o755) == 0 {
                do { opened = try prepareNewFolder(candidate, in: root, mark) } catch {
                    // 只能删掉空的，里面有东西就不会动。
                    unlinkat(root.descriptor, candidate, AT_REMOVEDIR)
                    throw error
                }
                isContinuing = false
            } else {
                let code = errno
                guard code == EEXIST else { throw FileProblem(code: code, String(localized: "新建文件夹")) }
                // 同名的是文件、符号链接，或者别的文件夹，都换下一个名字。等到锁以后再看一次：对方可能刚好传完了。
                guard let found = try? openSubfolder(candidate, in: root), found.attribute(Self.folderMark) == mark,
                      found.lock(until: lockDeadline), found.attribute(Self.folderMark) == mark else {
                    try Task.checkCancellation()
                    continue
                }
                (opened, isContinuing) = (found, true)
            }
            folder = opened
            return (candidate, try opened.path)
        }
        throw FileProblem(.illegalName, String(localized: "同名的太多"))
    }

    private func prepareNewFolder(_ name: String, in parent: OpenedFile, _ mark: Data) throws -> OpenedFile {
        guard let made = try openSubfolder(name, in: parent), made.lock(until: lockDeadline) else { throw FileProblem(.notFound) }
        try markAsDownloaded(made)
        try made.setAttribute(Self.folderMark, mark)
        return made
    }

    /// 文件夹走完一遍了，去掉「没传完」的记号。重复调用没有影响：上一次的答复可能丢在路上。
    ///
    /// 有个别没传成的也算传完，以后再发就是新的一份。
    func finishFolder(named name: String, source: String) throws {
        startOver()
        defer { folder = nil }
        try FileName.check(name)
        if folder == nil {
            guard let found = try openSubfolder(name, in: openRoot()), found.lock(until: lockDeadline) else { return }
            folder = found
        }
        guard let folder, folder.attribute(Self.folderMark) == Data(FileName.digest(source).utf8) else { return }
        // 没传成的，半截会一直藏在里面。
        for item in (try? FileTree.survey(folder, limit: .max)) ?? [] where item.problem?.kind == .unfinishedTransfer {
            try? subfolder(item.path.dropLast(), creating: false).remove(item.path[item.path.count - 1])
        }
        folder.removeAttribute(Self.folderMark)
    }

    private func openRoot() throws -> OpenedFile {
        if let root { return root }
        let opened = try openDestination()
        root = opened
        _ = try? Self.removeAbandonedPartials(in: opened, after: limits.partialLifetime)
        return opened
    }

    /// 从当前文件夹逐级往下走。
    private func subfolder(_ path: ArraySlice<String>, creating: Bool) throws -> OpenedFile {
        var current = try folder ?? openRoot()
        for name in path {
            if let next = try openSubfolder(name, in: current) {
                current = next
                continue
            }
            guard creating else { throw FileProblem(.notFound) }
            let code = mkdirat(current.descriptor, name, 0o755) == 0 ? 0 : errno
            guard code == 0 || code == EEXIST else { throw FileProblem(code: code, String(localized: "新建文件夹")) }
            guard let made = try openSubfolder(name, in: current) else { throw FileProblem(.notFound) }
            if code == 0 { try markAsDownloaded(made) }
            current = made
        }
        return current
    }

    /// 不存在时返回 nil，是文件或符号链接时报错。
    private func openSubfolder(_ name: String, in parent: OpenedFile) throws -> OpenedFile? {
        do {
            return try OpenedFile(String(localized: "打开文件夹")) { openat(parent.descriptor, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
        } catch let problem as FileProblem where problem.kind == .notFound {
            return nil
        } catch let problem as FileProblem where problem.kind == .notAFolder {
            // 系统对符号链接报的也是「不是文件夹」。
            throw try parent.status(of: name)?.isSymbolicLink == true ? FileProblem(.symbolicLink) : problem
        }
    }

    // MARK: 一批文件

    /// 这批文件各自已经有多少，并确认磁盘放得下。
    func standings(of offers: [FileOffer], laterBytes: Int64) throws -> [FileStanding] {
        startOver()
        // 接收文件夹本身用不了时整个报错，不用每个文件各报一遍。
        _ = try openRoot()
        batch = offers
        // 接着上次的文件夹传时，后面的可能大多已经有了，这时只看这一批，免得明明放得下却说空间不足。
        var needed = folder != nil && isContinuing ? 0 : min(max(0, laterBytes), 1 << 60)
        let standings = offers.indices.map { index -> FileStanding in
            do {
                let standing = try standing(of: index)
                if case .have(let bytes) = standing, let size = offers[index].version?.size { needed += size - bytes }
                return standing
            } catch {
                return .refused(error as? FileProblem ?? FileProblem(error, String(localized: "查看文件")))
            }
        }
        try Task.checkCancellation()
        try requireSpace(for: needed)
        return standings
    }

    private func standing(of index: Int) throws -> FileStanding {
        let offer = batch[index], isInFolder = folder != nil
        try FileName.check(offer.path)
        guard isInFolder || (offer.path.count == 1 && offer.version != nil) else { throw FileProblem(.illegalName, String(localized: "没有先打开文件夹")) }
        if !isInFolder { try checkTopName(offer.path[0]) }
        // 逐级往下建时系统不拦超长的路径，可是建好以后谁都打不开，查路径时还会误报「磁盘空间不足」。留出临时文件名的长度。
        let length = try offer.path.reduce((folder ?? openRoot()).path.utf8.count) { $0 + 1 + $1.utf8.count }
        guard length + 48 < MAXPATHLEN else { throw FileProblem(.illegalName, String(localized: "路径太长")) }
        guard let version = offer.version else { return .saved(path: try subfolder(offer.path[...], creating: true).path) }
        guard version.isPlausible else { throw FileProblem(.wrongSize) }
        let parent: OpenedFile
        do { parent = try subfolder(offer.path.dropLast(), creating: false) } catch let problem as FileProblem where problem.kind == .notFound { return .have(0) }
        // 同一批里选了两次的，后一个不去等前一个放手。
        if !batch[..<index].contains(where: { $0.source == offer.source }), let partial = resumablePartial(of: offer.source, version, in: parent) {
            partials[index] = partial
            return .have(partial.size)
        }
        // 上次没传完的文件夹，或断线前没等到回执的文件，可能其实已经收好了，不能再收一份。
        if isInFolder || offer.isRetry, let saved = try savedCopy(of: offer.path[offer.path.count - 1], version, in: parent) { return .saved(path: saved) }
        return .have(0)
    }

    private func savedCopy(of name: String, _ version: FileVersion, in parent: OpenedFile) throws -> String? {
        for candidate in FileName.candidates(for: name) {
            guard let status = try parent.status(of: candidate) else { return nil }
            if status.isRegularFile, version.isKept(as: FileVersion(status)) { return try parent.path.appendingComponent(candidate) }
        }
        return nil
    }

    private func requireSpace(for bytes: Int64) throws {
        guard bytes > 0 else { return }
        let wanted = bytes + limits.reservedSpace, available = limits.availableSpace(try openRoot().path, wanted)
        guard available >= wanted else {
            let sizes = [bytes, available, limits.reservedSpace].map { $0.formatted(.byteCount(style: .file)) }
            throw FileProblem(.noSpace, String(localized: "还要写入 \(sizes[0])，可用 \(sizes[1])，另外要留出 \(sizes[2])"))
        }
    }

    /// 先看现成的空闲空间，不够再问系统能腾出多少（清缓存、删本地快照）；后一个接口要好几毫秒。
    static func availableSpace(in folder: String, wanted: Int64) -> Int64 {
        var volume = statfs()
        guard statfs(folder, &volume) == 0 else { return 0 }
        // 有的网络盘会报出离谱的大数。
        let (bytes, isTooLarge) = volume.f_bavail.multipliedReportingOverflow(by: UInt64(volume.f_bsize))
        let free = isTooLarge ? .max : Int64(clamping: bytes)
        guard free < wanted else { return free }
        let values = try? URL(fileURLWithPath: folder).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return max(free, values?.volumeAvailableCapacityForImportantUsage ?? 0)
    }

    // MARK: 临时文件

    /// 上次留下的半截。来源变过、别的传输正在写、来历不明的都不用。
    private func resumablePartial(of source: String, _ version: FileVersion, in parent: OpenedFile) -> Partial? {
        let name = FileName.partial(of: source)
        guard let file = try? Self.claimPartial(name, in: parent, creating: false, until: lockDeadline), let record = file.attribute(Self.partialMark),
              (try? JSONDecoder().decode(FileVersion.self, from: record)) == version,
              let size = try? file.status.st_size, size <= version.size else { return nil }
        return Partial(file: file, folder: parent, name: name, size: size)
    }

    private func makePartial(for offer: FileOffer) throws -> Partial {
        let parent = try subfolder(offer.path.dropLast(), creating: true), name = FileName.partial(of: offer.source)
        // 现在就记，应用中途退出也找得到。文件夹里可能有几千层，停下来时才记停在哪一层。
        if folder == nil { rememberPartial(in: parent) }
        if let file = try? Self.claimPartial(name, in: parent, creating: true, until: lockDeadline) { return Partial(file: file, folder: parent, name: name, size: 0) }
        // 这个名字被占着：另一次传输正在写同一个文件，或者有人放了个符号链接。换个随机的，只是断线后续不上。
        let other = FileName.partial(of: UUID().uuidString)
        let file = try OpenedFile(String(localized: "新建临时文件")) { openat(parent.descriptor, other, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0o600) }
        return Partial(file: file, folder: parent, name: other, size: 0, isOneTime: true)
    }

    private static func claimPartial(_ name: String, in parent: OpenedFile, creating: Bool, until deadline: ContinuousClock.Instant) throws -> OpenedFile? {
        let file = try OpenedFile(String(localized: "打开临时文件")) {
            openat(parent.descriptor, name, O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | (creating ? O_CREAT : 0), 0o600)
        }
        guard file.lock(until: deadline) else { return nil }
        // 等锁的时候，前一个传输可能已经写完并改成了正式名字，再写下去会毁掉那个文件。
        // 有别的硬链接或不属于自己的也不碰，写进去会改到别处。
        let mine = try file.status
        guard mine.isRegularFile, mine.st_nlink == 1, mine.st_uid == geteuid(), try parent.status(of: name)?.isSame(as: mine) == true else { return nil }
        return file
    }

    /// 传到一半又一直没人续传的，过几天就删：隐藏文件用户看不见，会一直占着磁盘。
    /// 只看这一层：逐个打开用户的文件夹会弹出授权提示。
    /// - Returns: 还剩几个半截没到期限。
    static func removeAbandonedPartials(in folder: OpenedFile, after lifetime: TimeInterval) throws -> Int {
        let partials = try folder.names().filter(FileName.isPartial)
        let abandoned = partials.filter { name in
            guard let status = try? folder.status(of: name), status.changed.timeIntervalSinceNow < -lifetime,
                  let file = try? claimPartial(name, in: folder, creating: false, until: .now) else { return false }
            withExtendedLifetime(file) { folder.remove(name) }
            return true
        }
        return partials.count - abandoned.count
    }

    // MARK: 收一个文件

    /// - Parameter offset: 0 表示从头来，否则必须正好接在已有的半截后面。
    func begin(_ index: Int, version: FileVersion, permissions: UInt16, offset: Int64) throws {
        letGo()
        guard batch.indices.contains(index), let name = batch[index].path.last, version.isPlausible, (0...version.size).contains(offset) else {
            throw LinkError.malformed(String(localized: "文件开头"))
        }
        try requireSpace(for: version.size - offset)
        let partial = try partials.removeValue(forKey: index) ?? makePartial(for: batch[index])
        var starting = Incoming(partial: partial, name: name, version: version, permissions: permissions)
        incoming = starting
        if offset > 0 {
            guard partial.size == offset, version == batch[index].version else { throw LinkError.malformed(String(localized: "续传位置")) }
            do { try Self.hash(partial.file, upTo: offset, into: &starting.hash) } catch let problem as FileProblem {
                // 半截自己都读不出来了，留着只会次次卡在这里。
                discard()
                throw problem
            }
        } else {
            // 先清空再写记录：反过来的话，中途断电会留下「新记录配旧内容」。
            try OpenedFile.check(String(localized: "清空临时文件")) { ftruncate(partial.file.descriptor, 0) }
            try partial.file.setAttribute(Self.partialMark, JSONEncoder().encode(version))
            starting.partial.size = 0
        }
        incoming = starting
    }

    /// 校验的是整个文件，已有的部分也要算进去。
    private static func hash(_ file: OpenedFile, upTo end: Int64, into hash: inout SHA256) throws {
        var offset: Int64 = 0
        try withUnsafeTemporaryAllocation(byteCount: 1 << 20, alignment: 16) { buffer in
            while offset < end {
                try Task.checkCancellation()
                let count = try OpenedFile.check(String(localized: "读取临时文件")) { pread(file.descriptor, buffer.baseAddress, min(buffer.count, Int(end - offset)), offset) }
                guard count > 0 else { throw FileProblem(.wrongContent) }
                hash.update(bufferPointer: UnsafeRawBufferPointer(rebasing: buffer[..<count]))
                offset += Int64(count)
            }
        }
    }

    func write(_ piece: Data) throws {
        guard let current = incoming else { throw LinkError.malformed(String(localized: "内容没有开头")) }
        guard Int64(piece.count) <= current.version.size - current.partial.size else {
            discard()
            throw FileProblem(.wrongSize)
        }
        do {
            try piece.withUnsafeBytes { bytes in
                var written = 0
                while written < bytes.count {
                    let count = try OpenedFile.check(String(localized: "写入")) {
                        pwrite(current.partial.file.descriptor, bytes.baseAddress! + written, bytes.count - written, current.partial.size + Int64(written))
                    }
                    guard count > 0 else { throw FileProblem(.disk, String(localized: "写不进去")) }
                    written += count
                }
            }
        } catch {
            letGo()
            throw error
        }
        incoming?.hash.update(data: piece)
        incoming?.partial.size += Int64(piece.count)
    }

    /// 这份内容已经不可信，删掉。
    func discard() {
        if let partial = incoming?.partial { remove(partial) }
        incoming = nil
    }

    /// 校验通过才换成正式名字，返回最后的完整路径。
    func finish(sha256: Data) throws -> (path: String, bytes: Int64) {
        guard let done = incoming else { throw LinkError.malformed(String(localized: "结尾没有开头")) }
        let partial = done.partial, file = partial.file
        do {
            guard partial.size == done.version.size else { throw FileProblem(.wrongSize) }
            guard Data(done.hash.finalize()) == sha256 else { throw FileProblem(.wrongContent) }
        } catch {
            discard()
            throw error
        }
        // 从这里开始内容都是好的，哪一步没做成都留着，下次不用重新传。
        defer { letGo() }
        // 标记写在改名之前：文件一以正式名字出现，就已经受系统检查。
        try markAsDownloaded(file)
        // 去掉别人可写和 setuid 之类的位。可执行位留着，否则应用和脚本传过去就不能用；第一次打开有隔离标记把关。
        // FAT 和网络盘不一定支持权限和时间，不影响内容，失败就算了。
        fchmod(file.descriptor, done.permissions & 0o755 | 0o600)
        let times = [timespec(tv_sec: 0, tv_nsec: Int(UTIME_NOW)), timespec(tv_sec: Int(done.version.seconds), tv_nsec: Int(done.version.nanoseconds))]
        futimens(file.descriptor, times)
        try OpenedFile.check(String(localized: "写入磁盘")) { fsync(file.descriptor) }
        let folder = try partial.folder.path, name = try giveFinalName(to: partial, done.name)
        incoming = nil
        file.removeAttribute(Self.partialMark)
        return (folder.appendingComponent(name), done.version.size)
    }

    /// 改名是原子的，并且绝不覆盖：名字被占用就换下一个。
    private func giveFinalName(to partial: Partial, _ name: String) throws -> String {
        guard try partial.folder.status(of: partial.name)?.isSame(as: partial.file.status) == true else { throw FileProblem(.disk, String(localized: "临时文件被别的程序动过")) }
        for candidate in FileName.candidates(for: name) {
            var code = renameatx_np(partial.folder.descriptor, partial.name, partial.folder.descriptor, candidate, UInt32(RENAME_EXCL)) == 0 ? 0 : errno
            if code == ENOTSUP { code = Self.renameByReserving(partial.name, to: candidate, in: partial.folder) }
            if code == 0 { return candidate }
            guard code == EEXIST else { throw FileProblem(code: code, String(localized: "改名")) }
        }
        throw FileProblem(.illegalName, String(localized: "同名的太多"))
    }

    /// FAT 之类的盘没有「不覆盖」的改名：先新建一个空文件占住名字，再换成真正的内容。返回错误号。
    static func renameByReserving(_ name: String, to final: String, in folder: OpenedFile) -> Int32 {
        let reserved = openat(folder.descriptor, final, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard reserved >= 0 else { return errno }
        Darwin.close(reserved)
        guard renameat(folder.descriptor, name, folder.descriptor, final) != 0 else { return 0 }
        let code = errno
        folder.remove(final)
        return code
    }

    /// 系统的「来自网络」标记，第一次打开时系统会照常检查。
    ///
    /// 系统接口一次要 5 毫秒，还会在系统的下载记录里加一行（2026-12-26 实测），所以同一次传输的其余文件直接复制第一份。
    private func markAsDownloaded(_ file: OpenedFile) throws {
        if let quarantine { return try file.setAttribute(Self.quarantineMark, quarantine) }
        var values = URLResourceValues()
        values.quarantineProperties = [kLSQuarantineAgentNameKey as String: "PeaceDesk", kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload as String]
        var url = URL(fileURLWithPath: try file.path)
        do { try url.setResourceValues(values) } catch { throw FileProblem(error, String(localized: "写隔离标记")) }
        // 系统接口只认路径，从描述符再读一遍，确认写在了这个文件上。
        guard let written = file.attribute(Self.quarantineMark) else { throw FileProblem(.disk, String(localized: "写不上隔离标记")) }
        quarantine = written
    }
}

private extension stat {
    func isSame(as other: stat) -> Bool { st_ino == other.st_ino && st_dev == other.st_dev }
}

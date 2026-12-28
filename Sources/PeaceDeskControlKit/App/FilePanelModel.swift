import PeaceDeskCore
import PeaceDeskShare
import Foundation
import Observation

/// 文件面板：浏览被控机的目录，收发文件。
@MainActor @Observable public final class FilePanelModel {
    public struct Item: Equatable, Identifiable, Sendable {
        /// 被控机上的完整路径。
        public var id: String
        public var name: String
        public var isFolder: Bool
        public var bytes: Int64
        public var modifiedAt: Date
        public init(id: String, name: String, isFolder: Bool, bytes: Int64, modifiedAt: Date) {
            self.id = id
            self.name = name
            self.isFolder = isFolder
            self.bytes = bytes
            self.modifiedAt = modifiedAt
        }
    }

    public struct Transfer: Equatable, Identifiable, Sendable {
        public enum Direction: Equatable, Sendable { case toHost, fromHost }
        public enum State: Equatable, Sendable {
            case running(bytesPerSecond: Int)
            /// 断线了，连上后接着传。
            case waitingToResume
            case finished
            case failed(reason: String)
            case cancelled
        }
        public var id: UUID
        public var name: String
        public var direction: Direction
        public var doneBytes: Int64
        public var totalBytes: Int64
        public var state: State
        /// 跳过的条目和原因，每条一行。
        public var skipped: [String]
        /// 大约还要多少秒。说不准时是 nil。
        public var secondsLeft: Double?
        /// 正在给画面让路，不然还能更快。
        public var yieldsToPicture: Bool
        /// 传好的放在哪个文件夹。发送的在那台 Mac 上，取回的在这台 Mac 上。
        public var savedIn: String?
        /// 点了「在那台 Mac 上显示」却没显示出来的原因。
        public var revealProblem: String?
        /// 拖到访达里的，和从别的应用里拖来的图片：停下就什么都不留，再传要从头来。其余的会从停下的地方接着传。
        public var startsOver: Bool
        /// 还在等别的应用把它给过来，这里写着等的是什么：「图片」或者「文件」。
        public var waitsFor: String?
        public init(id: UUID = UUID(), name: String, direction: Direction, doneBytes: Int64 = 0, totalBytes: Int64 = 0, state: State = .running(bytesPerSecond: 0), skipped: [String] = [],
                    secondsLeft: Double? = nil, yieldsToPicture: Bool = false, savedIn: String? = nil, revealProblem: String? = nil, startsOver: Bool = false,
                    waitsFor: String? = nil) {
            self.id = id
            self.name = name
            self.direction = direction
            self.doneBytes = doneBytes
            self.totalBytes = totalBytes
            self.state = state
            self.skipped = skipped
            self.secondsLeft = secondsLeft
            self.yieldsToPicture = yieldsToPicture
            self.savedIn = savedIn
            self.revealProblem = revealProblem
            self.startsOver = startsOver
            self.waitsFor = waitsFor
        }

        /// 正在传。速度差得不多就不换数字，不然最后一位一直在跳。
        mutating func run(at bytesPerSecond: Int) {
            if case .running(let shown) = state, abs(bytesPerSecond - shown) <= shown / 10 { return }
            state = .running(bytesPerSecond: bytesPerSecond)
        }

        var hasEnded: Bool {
            switch state {
            case .running, .waitingToResume: false
            case .finished, .failed, .cancelled: true
            }
        }

        /// 一样不少地传好了，不用再看它。
        var isComplete: Bool { state == .finished && skipped.isEmpty }
    }

    public var isShown = false
    /// 当前目录的完整路径；空表示还没打开过。
    public var path = ""
    public var parent: String?
    /// 那台 Mac 让看的几个位置，第一个是主目录。打开过一次才知道。
    public var roots: [String] = []
    public var items: [Item] = []
    /// 太多，被控端没有列出来的还有多少项。
    public var omitted = 0
    public var isLoading = false
    public var problem: String?
    public var transfers: [Transfer] = []
    /// 拖着文件停在面板上，松手就存进正开着的文件夹。
    public var isReceivingDrop = false
    /// 拖着文件停在画面上时，松手会存到哪。
    public var dropDestination = DropDestination.receivingFolder
    /// 还没传完的那些合起来传了多少，0 到 1。没有在传的是 nil。
    public var progress: Double? {
        let running = transfers.filter { !$0.hasEnded }
        guard !running.isEmpty else { return nil }
        // 大小是那台 Mac 报来的，用整数加会溢出。
        let total = running.reduce(0) { $0 + Double($1.totalBytes) }
        return total > 0 ? min(1, max(0, running.reduce(0) { $0 + Double($1.doneBytes) } / total)) : 0
    }
    public var perform: (FileAction) -> Void = { _ in }
    /// 把那台 Mac 上的一项取到正好这个位置，放好了才返回。从面板拖到访达时用。
    public var deliver: @MainActor @Sendable (_ path: String, _ destination: URL) async throws -> Void = { _, _ in throw CancellationError() }

    public init() {}
}

public enum DropDestination: Equatable, Sendable {
    /// 正在问那台 Mac，还不知道。
    case asking
    /// 「下载 → PeaceDesk」：那里没有能存东西的文件夹，或者那台 Mac 认不出来。
    case receivingFolder
    case folder(DropFolder)
}

public enum FileAction: Equatable, Sendable {
    /// nil 表示主目录。
    case open(path: String?)
    /// 发送到那台 Mac 的这个文件夹。nil 表示「下载 → PeaceDesk」。
    case send([URL], into: String? = nil)
    /// 拖着文件停在画面的这个位置，去问松手会存进哪个文件夹。nil 表示不在画面上了。
    case aim(at: DropPoint?)
    /// 在画面的这个位置松手：存进那里的文件夹，没有就存进「下载 → PeaceDesk」。
    case drop([URL], at: DropPoint)
    /// 从别的应用里拖来的图片：先收到这台 Mac，再存进那台 Mac 的这个文件夹，或者画面的这个位置。只能在松手的那一刻说。
    case sendPictures(DraggedPictures, into: String? = nil, at: DropPoint? = nil)
    /// 取回到本机的「下载」。
    case fetch([String])
    case cancel(UUID)
    /// 这一批不再给画面让路。
    case prioritize(UUID)
    /// 从列表里去掉传好了的。没传成的、跳过了几项的留着，不然人不知道少了什么。
    case clearFinished
    /// 只剩那些了，人看过以后也去掉。
    case clearEnded
    /// 在访达里显示传好的文件：取回的在这台 Mac 上，发送的在那台 Mac 上。
    case reveal(UUID)
}

/// 关掉窗口、退出应用就会停在半路的文件。不说几个：一行可以是一起选的几百项。
struct UnfinishedFiles: OptionSet {
    let rawValue: Int
    /// 再传同一个文件，会从停下的地方接着传。
    static let resumable = Self(rawValue: 1)
    /// 停下就什么都不留：复制粘贴的，拖到访达里的，和从别的应用里拖来的图片。
    static let startingOver = Self(rawValue: 2)

    /// 停下以后怎么办。问人要不要停的几处都这么说。
    var afterStopping: String {
        if self == .resumable { return String(localized: "下次再传同一个文件，会接着传。") }
        return self == .startingOver ? String(localized: "下次要从头再来。") : String(localized: "复制粘贴的、拖到访达的，还有从别的应用拖来的图片和附件，下次要从头再来，其余的会接着传。")
    }
}

extension FilePanelModel.Transfer {
    var unfinishedFiles: UnfinishedFiles { hasEnded ? [] : startsOver ? .startingOver : .resumable }
}

extension RemoteSessionModel {
    /// 会话已经结束的，文件早就停下了，关不关都一样。
    var unfinishedFiles: UnfinishedFiles {
        if case .ended = phase { return [] }
        let copied: UnfinishedFiles = switch copiedFiles {
        case .sending, .fetching: .startingOver
        case .notFetched, nil: []
        }
        return files.transfers.reduce(copied) { $0.union($1.unfinishedFiles) }
    }
}

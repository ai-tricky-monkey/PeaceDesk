import Foundation

/// 主控端的请求。
///
/// 两端版本可能不同，而新版本要靠这条通道送过去，所以只加新请求和可选字段，不改已有的含义；
/// 被控端遇到不认识的请求答「不支持」，不断开。
enum FileRequest: Codable, Sendable {
    /// 后面的内容属于哪次传输。重连后会再说一遍，被控端据此让旧连接放手。
    /// `into` 是存进哪个文件夹，nil 表示接收文件夹。旧版不认识它，一律存进接收文件夹。
    case transfer(UUID, into: String? = nil)
    case list(path: String?)
    /// 取回之前先清点：是文件还是文件夹，里面有什么。
    case survey(path: String)
    case openFolder(name: String, source: String)
    case finishFolder(name: String, source: String)
    /// 发送一批文件。`laterBytes` 是这批之后还有多少，空间不够一开始就能知道。
    case store(files: [FileOffer], laterBytes: Int64)
    case fetch(files: [FileWish], bytesPerSecond: Int?)
    /// 在访达里选中这些文件。
    case reveal(paths: [String])
    /// 紧跟在 `transfer` 后面说：这次传来的是要粘贴的，放进剪贴板的缓存，不进接收文件夹。
    case forClipboard
    /// 都传完了，放上剪贴板，答复了「好了」就可以粘贴。`count` 是一共几项，对不上就不放：少一个也看不出来。
    case putOnClipboard(count: Int)
    /// 在画面的这个位置松手，会存进哪个文件夹。左上角是原点，0 到 1。
    case folderUnderPointer(x: Float, y: Float)
}

enum FileReply: Codable, Sendable {
    case refused(FileProblem)
    case done
    /// 目录和清点结果可能有几万项，分成多段，最后跟一个 `end`。
    case folder(path: String, parent: String?, roots: [String])
    case entries([RemoteFolder.Entry])
    case surveyed([SurveyedItem])
    case end(omitted: Int)
    case opened(name: String, path: String)
    case standings([FileStanding])
    /// 松手处没有能存东西的文件夹时是 nil。
    case dropFolder(DropFolder?)

    /// 名字最长 765 字节，控制字符在 JSON 里占 6 倍，路径再加 1024 字节：这么多项也不到单条消息上限的 4 MB。
    static let itemsPerMessage = 250
}

/// 发送方 → 接收方。一批文件连着发，中间不等答复。
enum FileSenderMessage: Codable, Sendable {
    /// `offset` 之前的内容对方已经有了。
    case begin(index: Int, version: FileVersion, permissions: UInt16, offset: Int64)
    case finish(sha256: Data)
    case abandon(FileProblem, willRetry: Bool)
}

/// 接收方 → 发送方。每个文件恰好一份回执。
enum FileReceiverMessage: Codable, Sendable {
    case receipt(index: Int, FileReceipt)
    /// 取回途中改了限速。
    case pace(bytesPerSecond: Int?)
}

enum FileReceipt: Codable, Equatable, Sendable {
    case saved(path: String, bytes: Int64)
    case failed(FileProblem)
}

/// 大小和修改时间。任何一个变了，之前传的半截就作废。
struct FileVersion: Codable, Equatable, Sendable {
    var size: Int64
    var seconds: Int64
    var nanoseconds: Int64

    init(size: Int64, seconds: Int64, nanoseconds: Int64) {
        self.size = size
        self.seconds = seconds
        self.nanoseconds = nanoseconds
    }

    init(_ status: stat) {
        self.init(size: status.st_size, seconds: Int64(status.st_mtimespec.tv_sec), nanoseconds: Int64(status.st_mtimespec.tv_nsec))
    }

    /// 数值来自对方，先排除会让加减溢出的。
    var isPlausible: Bool { (0...(1 << 50)).contains(size) && (-(1 << 40)...(1 << 40)).contains(seconds) && (0..<1_000_000_000).contains(nanoseconds) }

    /// 混进来源里，用来认出是不是同一份。
    var text: String { "\(size) \(seconds) \(nanoseconds)" }

    var modified: Date { Date(timeIntervalSince1970: Double(seconds) + Double(nanoseconds) / 1e9) }

    /// 收好的那个文件是不是这个版本。
    ///
    /// 有的盘存不下这么细的修改时间，会舍去尾数：网络盘到 100 纳秒，exFAT 到 10 毫秒，Mac OS 扩展格式到 1 秒，FAT 到 2 秒。
    func isKept(as saved: FileVersion) -> Bool {
        guard size == saved.size, saved.seconds == seconds || saved.seconds == seconds - 1 else { return false }
        let kept = saved.seconds % 2 * 1_000_000_000 + saved.nanoseconds
        let lost = (seconds - saved.seconds) * 1_000_000_000 + nanoseconds - saved.nanoseconds
        return [1, 100, 10_000_000, 1_000_000_000, 2_000_000_000].contains { unit in kept % unit == 0 && (0..<unit).contains(lost) }
    }
}

extension Int64 {
    /// 大小来自对方，加起来不能溢出。
    func addingClamped(_ other: Int64) -> Int64 {
        let (sum, isTooLarge) = addingReportingOverflow(other)
        return isTooLarge ? .max : sum
    }
}

/// 想发送的一个文件。
struct FileOffer: Codable, Equatable, Sendable {
    static let maxCount = 64

    /// 相对当前打开的顶层文件夹；没有打开文件夹时只能是一个文件名。
    var path: [String]
    /// 认出是不是同一个来源，续传靠它。
    var source: String
    /// 空文件夹没有版本。
    var version: FileVersion?
    /// 断线前已经发过，但没等到回执。
    var isRetry: Bool
}

/// 想取回的一个文件，以及本机已有这个版本的前多少字节。
struct FileWish: Codable, Equatable, Sendable {
    var index: Int
    var path: String
    var version: FileVersion
    var have: Int64
}

/// 接收方对一个文件的打算。
enum FileStanding: Codable, Equatable, Sendable {
    case have(Int64)
    case saved(path: String)
    case refused(FileProblem)
}

/// 清点出来的一项。
struct SurveyedItem: Codable, Equatable, Sendable {
    /// 相对所清点的那一项；空的就是它自己。
    var path: [String]
    /// 文件夹没有版本。
    var version: FileVersion?
    /// 有值表示不传，以及为什么。
    var problem: FileProblem?
}

/// 各种上限和节奏。只有测试会改。
struct FileLimits: Sendable {
    /// 读盘、算校验值时没有内容可发，靠它让对方知道还连着。
    var heartbeat: Duration = .seconds(3)
    /// 这么久没有任何动静就当作断线。
    var silence: Duration = .seconds(15)
    /// 浏览时最多等多久。对方可能连着却答不上来，例如它的屏幕上正弹着授权提示。
    var patience: Duration = .seconds(30)
    /// 问松手处是哪个文件夹，最多等多久。人正拖着，问不到就照旧存进接收文件夹。
    var glance: Duration = .seconds(2)
    /// 清点大文件夹这类要做很多事的请求，最多等多久。
    var longPatience: Duration = .seconds(120)
    /// 接连重连这么多次，对方都没有多收下任何内容，就放弃。间隔逐渐拉长到 5 秒，合起来有几分钟。
    var retries = 30
    /// 取人复制的那几个，取到一半断了线，以后多久之内还能接着取。对方可能合上盖子过了一夜才回来。
    var resumption: Duration = .seconds(86_400)
    /// 没有进展时隔多久也报一次进度，让界面上的速度降下来。
    var progressRefresh: Duration = .milliseconds(500)
    var listedEntries = 100_000
    var surveyedItems = 200_000
    /// 写完以后磁盘上至少还要剩这么多。
    var reservedSpace: Int64 = 1 << 30
    var availableSpace: @Sendable (_ folder: String, _ wanted: Int64) -> Int64 = { FileReceiver.availableSpace(in: $0, wanted: $1) }
    /// 没传完又一直没人续传的临时文件留多久。
    var partialLifetime: TimeInterval = 7 * 86_400
}

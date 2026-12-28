import AppKit
import PeaceDeskCore
import ImageIO
import UniformTypeIdentifiers

/// 从别的应用里拖来、还不是文件的图片。浏览器、「照片」和邮件附件只答应松手以后给一个文件，还有的应用只带着图片数据。
@MainActor public final class DraggedPictures {
    /// 拖着的东西里有这几种，系统才会来问要不要收。
    static let types = NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) } + imageTypes
    /// 只带着数据时认这几种，有几种就取排在前面的。
    private static let imageTypes = [UTType.gif, .jpeg, .heic, .webP, .png, .tiff].map { NSPasteboard.PasteboardType($0.identifier) }
    private static let queue = OperationQueue()

    /// 怎么称呼它们。邮件附件答应给的不一定是图片。
    let kind: String
    private let promises: [NSFilePromiseReceiver]
    private let images: [(type: UTType, data: Data)]
    /// 答应给文件的是哪个应用。系统不说，只能当作松手时最前面的那个。
    private let giver: pid_t?

    init(promises: [NSFilePromiseReceiver], images: [(type: UTType, data: Data)] = [], giver: pid_t? = nil) {
        (self.promises, self.images, self.giver) = (promises, images, giver)
        kind = promises.allSatisfy { $0.fileTypes.contains { (UTType($0) ?? UTType(filenameExtension: $0))?.conforms(to: .image) == true } } ? String(localized: "图片（句子中间）", defaultValue: "图片") : String(localized: "文件（句子中间）", defaultValue: "文件")
    }

    /// 松手时全读出来：这次拖动一结束，剪贴板上的就没有了。
    convenience init?(on pasteboard: NSPasteboard) {
        guard Self.areOn(pasteboard) else { return nil }
        // 两样都有时要文件：带着的数据多半是缩小过的，也没有名字。
        let promises = pasteboard.readObjects(forClasses: [NSFilePromiseReceiver.self]) as? [NSFilePromiseReceiver] ?? []
        self.init(promises: promises, images: promises.isEmpty ? (pasteboard.pasteboardItems ?? []).compactMap(Self.image) : [], giver: NSWorkspace.shared.frontmostApplication?.processIdentifier)
        if promises.isEmpty, images.isEmpty { return nil }
    }

    static func areOn(_ pasteboard: NSPasteboard) -> Bool {
        if pasteboard.canReadObject(forClasses: [NSFilePromiseReceiver.self]) { return true }
        // 拖一段文字、几格表格时，有的应用也会附一张图。
        return pasteboard.availableType(from: imageTypes) != nil && pasteboard.availableType(from: [.string]) == nil
    }

    private static func image(on item: NSPasteboardItem) -> (type: UTType, data: Data)? {
        guard let type = item.availableType(from: imageTypes), let format = UTType(type.rawValue), let data = item.data(forType: type) else { return nil }
        return (format, data)
    }

    /// 开口去要，收进 `folder`。要在松手的那一刻就调用，过后系统不再替人转达。
    func receive(into folder: URL) throws -> ArrivingPictures {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let (answers, answered) = AsyncStream.makeStream(of: Result<URL, any Error>.self)
        let answer: @Sendable (Result<URL, any Error>) -> Void = { result in
            guard case .terminated = answered.yield(result), case .success(let file) = result else { return }
            // 已经不等了才来的。先来的可能还在传，所以只删它自己，文件夹空了才一起删。
            try? FileManager.default.removeItem(at: file)
            rmdir(folder.path)
        }
        var names: [String] = []
        for promise in promises {
            promise.receivePromisedFiles(atDestination: folder, operationQueue: Self.queue) { @Sendable file, problem in answer(problem.map { .failure($0) } ?? .success(file)) }
            // 老式的应用一次能答应好几个，要过以后才知道都叫什么；新式的只有一个，这时多半还不知道名字。
            names += promise.fileNames.isEmpty ? [kind] : promise.fileNames
        }
        let images = images.enumerated().map { (name: $0 == 0 ? kind : "\(kind) \($0 + 1)", type: $1.type, data: $1.data) }
        if !images.isEmpty {
            // 转格式、写磁盘要一会儿，不占着主线程。
            Task.detached(priority: .userInitiated) {
                for image in images { answer(Result { try Self.save(image.data, image.type, as: image.name, in: folder) }) }
            }
        }
        return ArrivingPictures(names: names + images.map(\.name), kind: kind, giver: giver, answers: answers, stopWaiting: { answered.finish() })
    }

    /// 原样存下。TIFF 除外：多半是应用临时转的，又大又没几个地方能打开，存成 PNG。
    private nonisolated static func save(_ data: Data, _ type: UTType, as name: String, in folder: URL) throws -> URL {
        let format = type == .tiff ? UTType.png : type, file = folder.appendingPathComponent(name, conformingTo: format)
        // 转好了再写：边转边写时，磁盘满了系统也不说。
        try (type == .tiff ? png(from: data) : data).write(to: file)
        return file
    }

    private nonisolated static func png(from tiff: Data) throws -> Data {
        let png = NSMutableData()
        guard let source = CGImageSourceCreateWithData(tiff as CFData, nil), let target = CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil) else { throw CocoaError(.fileReadCorruptFile) }
        // 同一张图有大小两份时取大的。
        let sizes = (0..<CGImageSourceGetCount(source)).map { (CGImageSourceCopyPropertiesAtIndex(source, $0, nil) as? [CFString: Any])?[kCGImagePropertyPixelWidth] as? Int ?? 0 }
        CGImageDestinationAddImageFromSource(target, source, sizes.indices.max { sizes[$0] < sizes[$1] } ?? 0, nil)
        guard CGImageDestinationFinalize(target) else { throw CocoaError(.fileReadCorruptFile) }
        return png as Data
    }
}

extension DraggedPictures: Equatable {
    public nonisolated static func == (one: DraggedPictures, other: DraggedPictures) -> Bool { one === other }
}

/// 正在从别的应用那里收下来的一批。
struct ArrivingPictures: Sendable {
    /// 一项一个。名字还不知道的先叫「图片」。
    let names: [String]
    fileprivate let kind: String, giver: pid_t?
    fileprivate let answers: AsyncStream<Result<URL, any Error>>
    fileprivate let stopWaiting: @Sendable () -> Void

    /// 等到每一项都有了回音，多久都等：「照片」要先从 iCloud 下载原件，一段视频十几分钟也有可能。
    ///
    /// 给图片的应用中途退出时，系统会替它说一声。怕万一没有：它退出以后，这么久没有新的来就不等了。
    /// - Returns: 拿到的那些，和没拿到的几项各是为什么。
    func all(patience: Duration) async throws -> (files: [URL], missing: [PictureNotDelivered]) {
        func startTimer() -> Task<Void, Never> {
            Task { [giver, stopWaiting] in
                guard let giver else { return }
                await Self.untilQuit(giver)
                // 睡着的时候谁也不会来说，不算。
                try? await Task.sleep(for: patience, clock: .suspending)
                if !Task.isCancelled { stopWaiting() }
            }
        }
        var files: [URL] = [], missing: [PictureNotDelivered] = [], timer = startTimer()
        defer { timer.cancel() }
        for await answer in answers {
            switch answer {
            case .success(let file): files.append(file)
            case .failure(let problem): missing.append(PictureNotDelivered(kind, because: problem))
            }
            guard files.count + missing.count < names.count else { break }
            timer.cancel()
            timer = startTimer()
        }
        try Task.checkCancellation()
        // 一直没有回音的。
        missing += Array(repeating: PictureNotDelivered(kind), count: names.count - files.count - missing.count)
        return (files, missing)
    }

    /// 这个应用退出了才返回。已经退出了就马上返回。
    private static func untilQuit(_ app: pid_t) async {
        let (quits, quit) = AsyncStream.makeStream(of: Void.self), watch = DispatchSource.makeProcessSource(identifier: app, eventMask: .exit)
        watch.setEventHandler { quit.finish() }
        watch.activate()
        for await _ in quits {}
        watch.cancel()
    }
}

/// 有一项没拿到。
struct PictureNotDelivered: LocalizedError {
    private let kind: String
    /// 要单独说：不然人以为是原来的应用的毛病，一遍遍重拖。
    let isDiskFull: Bool

    /// - Parameter problem: 一直没有回音的是 nil。
    init(_ kind: String, because problem: (any Error)? = nil) {
        (self.kind, isDiskFull) = (kind, problem.map(Self.isDiskFull) ?? false)
    }

    /// 一项都没拿到时这样说。
    var errorDescription: String? { isDiskFull ? String(localized: "这台 Mac 的磁盘空间不足") : String(localized: "没能拿到\(kind)") }
    /// 别的几项拿到了，只少了这一项时这样说。
    var asSkipped: String { String(localized: "\(kind.capitalized)：\(isDiskFull ? String(localized: "这台 Mac 的磁盘空间不足") : String(localized: "原来的应用没有给出来"))") }

    /// 有的应用把真正的原因包在里面。
    private static func isDiskFull(_ problem: any Error) -> Bool {
        (problem as? CocoaError)?.code == .fileWriteOutOfSpace || (problem as? POSIXError)?.code == .ENOSPC || (problem as NSError).underlyingErrors.contains(where: isDiskFull)
    }
}

import AppKit

/// 把从另一台 Mac 带来的文件放上剪贴板。
///
/// 一个文件一项，放的是真的地址，哪个应用都认；文件承诺只有拖放时才有人收。
/// 还没取完的可以先占个位置，这时就去粘贴也对，只是要等一等。
@MainActor public final class PasteboardFiles: NSObject, NSPasteboardItemDataProvider {
    private let pasteboard: NSPasteboard.Name
    /// 有人来要、还没取完时最多等多久。访达在等的时候整个不动，不能太久。
    private let patience: TimeInterval
    private var items: [NSPasteboardItem] = []
    private var files: [URL] = []
    private var isStopped = false
    /// 几个文件是一个接一个来要的，合起来只等这么久。
    private var deadline: Date?
    /// 自己放上去的那一次。
    public private(set) var change: Int?

    public init(_ pasteboard: NSPasteboard.Name, patience: TimeInterval = 5) { (self.pasteboard, self.patience) = (pasteboard, patience) }

    /// 剪贴板上还是自己放的。不是就别再动它：人又复制了别的。
    private var isCurrent: Bool { NSPasteboard.changeCount(of: pasteboard) == change }

    /// 先占好位置。只给马上就能取完的用。
    public func reserve(_ count: Int) {
        items = (0..<count).map { _ in
            let item = Self.makeItem()
            item.setDataProvider(self, forTypes: [.fileURL])
            return item
        }
        change = NSPasteboard.withExclusiveUse(of: pasteboard) { Self.write(items, to: $0) }
    }

    /// 取完了，放上真的地址。占过的位置已经被人换掉时什么都不做，返回 false。
    public func fill(_ files: [URL]) -> Bool {
        NSPasteboard.withExclusiveUse(of: pasteboard) { pasteboard in
            guard items.isEmpty || pasteboard.changeCount == change else {
                isStopped = true
                return false
            }
            // 就地补上，变化计数不变。个数和占的对不上时只能重写一次。
            if items.count != files.count || !zip(items, files).allSatisfy({ $0.setString($1.absoluteString, forType: .fileURL) }) { change = Self.write(files, to: pasteboard) }
            self.files = files
            return change != nil
        }
    }

    /// 没取成，或者应用要退出了。正等着的马上放手，占着的位置清掉：不然系统会一个个来要，退出也得等它。
    public func stop() {
        isStopped = true
        NSPasteboard.withExclusiveUse(of: pasteboard) { if !items.isEmpty, files.isEmpty, $0.changeCount == change { $0.clearContents() } }
    }

    /// 返回这次写入的变化计数；正好被别的程序抢先时返回 nil。
    nonisolated static func write(_ files: [URL], to pasteboard: NSPasteboard) -> Int? {
        write(files.map { file in
            let item = makeItem()
            item.setString(file.absoluteString, forType: .fileURL)
            return item
        }, to: pasteboard)
    }

    nonisolated private static func write(_ items: [NSPasteboardItem], to pasteboard: NSPasteboard) -> Int? {
        // 别的设备拿到这台 Mac 上的路径也没有用。
        let change = pasteboard.prepareForNewContents(with: .currentHostOnly)
        return pasteboard.writeObjects(items) ? change : nil
    }

    nonisolated private static func makeItem() -> NSPasteboardItem {
        let item = NSPasteboardItem()
        item.setData(Data(), forType: .writtenByPeaceDesk)
        // 剪贴板历史一看到新东西就来读，会把还没取完的提前要走。
        item.setData(Data(), forType: .transient)
        return item
    }

    /// 有人来粘贴了。系统总在主线程上叫它。
    public nonisolated func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        guard Thread.isMainThread else { return }
        nonisolated(unsafe) let item = item
        MainActor.assumeIsolated { provide(item, type) }
    }

    private func provide(_ item: NSPasteboardItem, _ type: NSPasteboard.PasteboardType) {
        let deadline = deadline ?? .now + patience
        self.deadline = deadline
        // 转着 runloop 等，主线程上别的事才照常走，取完的消息也才轮得到。死等的话谁也等不来。
        while files.isEmpty, !isStopped, isCurrent, Date.now < deadline { RunLoop.current.run(mode: .default, before: min(deadline, .now + 0.05)) }
        guard let index = items.firstIndex(where: { $0 === item }), files.indices.contains(index) else { return }
        item.setString(files[index].absoluteString, forType: type)
    }
}

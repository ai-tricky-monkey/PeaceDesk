import AppKit

/// 剪贴板此刻的内容，只读。
///
/// 不用 NSPasteboard 读：同名的它在进程里是同一个实例，本应用的界面也在主线程上用。剪贴板变了之后，两个线程碰巧同时去看有哪些类型，
/// 近一半会让整个进程崩溃。这套更底层的接口每次给出自己的引用，和主线程同时读 2.8 万次没有崩过（2026-12-26 实测）。
/// 写入、看变化计数、看授权只有 NSPasteboard 能做，要排着队用（见 `withExclusiveUse`）。
struct ClipboardReader {
    private let pasteboard: Pasteboard?
    private let items: [PasteboardItemID]

    init(_ name: NSPasteboard.Name) {
        var pasteboard: Pasteboard?, count = 0, items: [PasteboardItemID] = []
        // 通用剪贴板在这套接口里另有名字，其余的名字通用。
        PasteboardCreate((name == .general ? kPasteboardClipboard : name.rawValue) as CFString, &pasteboard)
        if let pasteboard {
            PasteboardSynchronize(pasteboard)
            PasteboardGetItemCount(pasteboard, &count)
            for index in 0..<count {
                var item: PasteboardItemID?
                if PasteboardGetItemIdentifier(pasteboard, index + 1, &item) == noErr, let item { items.append(item) }
            }
        }
        self.pasteboard = pasteboard
        self.items = items
    }

    var count: Int { items.count }

    /// 各项的类型合在一起，保持来源程序给出的先后。系统能现场转换出来的也在内。
    var types: [NSPasteboard.PasteboardType] {
        var types: [NSPasteboard.PasteboardType] = []
        for item in items {
            var flavors: CFArray?
            guard let pasteboard, PasteboardCopyItemFlavors(pasteboard, item, &flavors) == noErr, let flavors = flavors as? [String] else { continue }
            for type in flavors.map(NSPasteboard.PasteboardType.init(rawValue:)) where !types.contains(type) { types.append(type) }
        }
        return types
    }

    /// 复制的文件在哪。访达给的地址是编号，要换成路径。
    var fileURLs: [URL] {
        items.compactMap { item in data(.fileURL, of: item).flatMap { URL(dataRepresentation: $0, relativeTo: nil) }.flatMap { ($0 as NSURL).filePathURL } }
    }

    func data(for kind: ClipboardContent.Kind) -> Data? {
        switch kind {
        case .text:
            // 多选时按行接起来，和系统的做法一样。
            let lines = items.compactMap(text)
            guard var text = lines.first else { return nil }
            for line in lines.dropFirst() {
                text.append(0x0A)
                text.append(line)
            }
            return text
        case .rtf, .html:
            // 多选的各项拼不成一份，只给第一项会丢内容，不如让对方粘贴纯文本。
            return items.count == 1 ? data(kind.type, of: items[0]) : nil
        case .png:
            for item in items {
                if let image = data(kind.type, of: item) { return image }
            }
            return nil
        }
    }

    private func text(of item: PasteboardItemID) -> Data? {
        // 有的来源只给 UTF-16；只有富文本时，系统转出来的纯文本也是 UTF-16。
        data(.string, of: item) ?? data(.utf16Text, of: item).flatMap { String(data: $0, encoding: .utf16) }.map { Data($0.utf8) }
    }

    private func data(_ type: NSPasteboard.PasteboardType, of item: PasteboardItemID) -> Data? {
        var data: CFData?
        guard let pasteboard, PasteboardCopyItemFlavorData(pasteboard, item, type.rawValue as CFString, &data) == noErr else { return nil }
        return data as Data?
    }
}

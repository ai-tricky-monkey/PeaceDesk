import PeaceDeskCore
import PeaceDeskLink
import Foundation

/// 一份内容的先后。两边各自往上数，数字相同（几乎同时复制）时比来源，这样两边总能挑出同一份。
struct ClipboardRevision: Codable, Comparable, Sendable {
    var number: UInt64
    var origin: UInt64

    static func < (left: Self, right: Self) -> Bool { (left.number, left.origin) < (right.number, right.origin) }
}

/// 发内容之前先发的清单，后面跟着每种表示的原始字节。没发完就来了新的清单，说明对方放弃了前一份。
struct ClipboardOffer: Codable, Equatable, Sendable {
    struct Part: Codable, Equatable, Sendable {
        var kind: ClipboardContent.Kind
        var byteCount: Int
    }

    /// 每种表示除最后一段外都正好这么大。比通道的单段上限小，需要半途放弃时停得更快。
    static let segmentBytes = 256 << 10
    /// 四种表示全带上也不到 300 字节，更长的不必解析。
    static let maxMessageBytes = 4 << 10

    var revision: ClipboardRevision
    var parts: [Part]

    init(revision: ClipboardRevision, content: ClipboardContent) {
        self.revision = revision
        parts = content.parts.map { Part(kind: $0.kind, byteCount: $0.data.count) }
    }

    /// 对方声称的一切先核对再照着收。
    init(message: Data) throws {
        guard message.count <= Self.maxMessageBytes, let offer = try? JSONDecoder().decode(Self.self, from: message) else { throw LinkError.malformed(String(localized: "剪贴板清单")) }
        guard !offer.parts.isEmpty, Set(offer.parts.map(\.kind)).count == offer.parts.count else { throw LinkError.malformed(String(localized: "剪贴板清单：表示为空或重复")) }
        // 逐个核对之后才相加，否则几个很大的数会加到溢出。
        guard offer.parts.allSatisfy({ (1...ClipboardContent.maxBytes).contains($0.byteCount) }),
              offer.parts.reduce(0, { $0 + $1.byteCount }) <= ClipboardContent.maxBytes else {
            throw LinkError.malformed(String(localized: "剪贴板清单：大小 \(String(describing: offer.parts.map(\.byteCount)))"))
        }
        guard offer.revision.number < .max / 2 else { throw LinkError.malformed(String(localized: "剪贴板清单：编号")) }
        self = offer
    }
}

/// 复制了新内容、却没能发过去时，告诉对方为什么。否则那边的人粘贴出来的还是旧的，不知道哪里不对。
struct ClipboardSkipNotice: Codable, Equatable, Sendable {
    var skipped: ClipboardEvent.SkipReason
    /// 复制的是文件，要用时凭它来取。旧版没有这一项，也不认得，只当成没发过去。
    var copy: FileCopy?
}

/// 正在发的一份内容，发一点少一点。
struct ClipboardOutgoing: Sendable {
    let byteCount: Int
    /// 发出之后是 nil。
    var offer: ClipboardOffer?
    var segments: ArraySlice<Data>

    init(_ content: ClipboardContent, revision: ClipboardRevision) {
        byteCount = content.byteCount
        offer = ClipboardOffer(revision: revision, content: content)
        segments = content.parts.flatMap { part in
            stride(from: part.data.startIndex, to: part.data.endIndex, by: ClipboardOffer.segmentBytes).map { start in
                part.data[start..<min(start + ClipboardOffer.segmentBytes, part.data.endIndex)]
            }
        }[...]
    }
}

/// 正在收的一份内容。不要的也得照清单收完，否则不知道后面的段属于谁。
struct ClipboardIncoming: Sendable {
    /// 还没收完的表示，`byteCount` 是还差多少。
    private var missing: [ClipboardOffer.Part]
    private var content = ClipboardContent(parts: [])
    private var isWanted: Bool

    init(_ offer: ClipboardOffer, isWanted: Bool) {
        missing = offer.parts
        self.isWanted = isWanted
    }

    /// 收齐而且还要的内容。
    var finished: ClipboardContent? { isWanted && missing.isEmpty ? content : nil }

    mutating func discard() {
        isWanted = false
        content.parts = []
    }

    mutating func append(_ segment: Data) throws {
        guard let part = missing.first, segment.count == min(part.byteCount, ClipboardOffer.segmentBytes) else {
            throw LinkError.malformed(String(localized: "剪贴板：分段 \(segment.count) 字节，和清单对不上"))
        }
        if isWanted {
            if content.parts.last?.kind != part.kind { content.parts.append(.init(kind: part.kind, data: Data())) }
            content.parts[content.parts.count - 1].data.append(segment)
        }
        missing[0].byteCount -= segment.count
        guard missing[0].byteCount == 0 else { return }
        missing.removeFirst()
        if isWanted, part.kind == .text, String(validating: content.parts[content.parts.count - 1].data, as: UTF8.self) == nil {
            throw LinkError.malformed(String(localized: "剪贴板：文字不是 UTF-8"))
        }
    }
}

/// 应用的版本号，例如「1.2」「v0.9.0」。
public struct AppVersion: Comparable, Sendable, CustomStringConvertible {
    /// 不带前面的 v。
    public let description: String
    /// 补够四段，0.9 和 0.9.0 才算同一版。
    private let numbers: [Int]

    /// 带后缀的（「0.9.0-beta」）多半是试用版，和读不懂的一样是 nil，不会当成新版推给人。
    public init?(_ text: String) {
        let digits = text.hasPrefix("v") || text.hasPrefix("V") ? text.dropFirst() : text[...]
        let parts = digits.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count <= 4, parts.allSatisfy({ (1...6).contains($0.utf8.count) && $0.utf8.allSatisfy((0x30...0x39).contains) }) else { return nil }
        description = String(digits)
        numbers = parts.compactMap { Int($0) } + Array(repeating: 0, count: 4 - parts.count)
    }

    public static func == (one: Self, other: Self) -> Bool { one.numbers == other.numbers }
    public static func < (one: Self, other: Self) -> Bool { one.numbers.lexicographicallyPrecedes(other.numbers) }
}

extension AppVersion: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        guard let version = Self(try container.decode(String.self)) else { throw DecodingError.dataCorruptedError(in: container, debugDescription: "不是版本号") }
        self = version
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }
}

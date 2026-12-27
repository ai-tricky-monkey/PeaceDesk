import Foundation

/// 被控端的一个文件夹里有什么。
public struct RemoteFolder: Equatable, Sendable {
    public struct Entry: Codable, Equatable, Sendable, Identifiable {
        public var name: String
        public var isFolder: Bool
        /// 文件夹为 0。
        public var size: Int64
        public var modified: Date
        public var isHidden: Bool
        public var id: String { name }
    }

    /// 完整路径，符号链接已解析。
    public var path: String
    /// 上一级。已经到了允许范围的顶上时为 nil。
    public var parent: String?
    public var entries: [Entry]
    /// 文件太多没有列全时，还有多少没列出来。
    public var omitted: Int
    /// 可以从哪些位置开始浏览，第一个是主目录。
    public var roots: [String]

    /// 点开或取回某一项时用的路径。
    public func path(of entry: Entry) -> String { path.appendingComponent(entry.name) }

    /// 名字能不能原样用在本机。名字来自那台 Mac，带斜杠的会写到别处去。
    public static func isSafeName(_ name: String) -> Bool { (try? FileName.check(name)) != nil }
}

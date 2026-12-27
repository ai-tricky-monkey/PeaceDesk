import Foundation

/// 发布页上最新的一版。
public struct PublishedRelease: Codable, Equatable, Sendable {
    public let version: AppVersion
    /// 下载页，只会是我们自己仓库里的页面。
    let page: URL
    /// 更新说明的前几行，没写就是空的。
    let summary: String
}

extension PublishedRelease {
    static let applicationName = "PeaceDesk"
    private static let repository = "\(WebPage.owner)/\(WebPage.repository)"
    static let latestPage = URL(string: "https://github.com/\(repository)/releases/latest")!
    static let queryAddress = URL(string: "https://api.github.com/repos/\(repository)/releases/latest")!
    static let maximumReplyBytes = 512 * 1_024

    /// - Parameter reply: GitHub 的回答。内容不可信，每一项都要先过一遍。
    init(reply: Data) throws(UpdateProblem) {
        struct Reply: Decodable { var tag_name: String?, html_url: String?, body: String?, draft: Bool?, prerelease: Bool? }
        guard reply.count <= Self.maximumReplyBytes, let reply = try? JSONDecoder().decode(Reply.self, from: reply) else { throw .unreadable }
        guard reply.draft != true, reply.prerelease != true else { throw .nothingPublished }
        guard let version = reply.tag_name.flatMap(AppVersion.init) else { throw .unreadable }
        self.init(version: version, page: reply.html_url.flatMap(Self.ownPage) ?? Self.latestPage, summary: Self.summary(of: reply.body ?? ""))
    }

    /// 浏览器会把「..」「%2e%2e」和反斜杠都当成换一级，能走到别人的仓库去，所以后面只放行最普通的字符。
    private static func ownPage(_ address: String) -> URL? {
        let own = "https://github.com/\(repository)/"
        guard address.hasPrefix(own), !address.contains(".."), address.dropFirst(own.count).wholeMatch(of: /[A-Za-z0-9._\/-]{1,200}/) != nil else { return nil }
        return URL(string: address)
    }

    /// 提示框里放得下的几行。
    ///
    /// 总共多长、每行多长，都先按标量截一遍：一个字符后面可以跟着几万个音调符号，按字符数看不出来，排版却会被拖死。
    private static func summary(of body: String) -> String {
        String(body.unicodeScalars.prefix(4_000)).split(whereSeparator: \.isNewline).lazy.map(plainText).filter { !$0.isEmpty }.prefix(5).joined(separator: "\n")
    }

    private static func plainText(_ line: Substring) -> String {
        let shown = line.unicodeScalars.filter {
            switch $0.properties.generalCategory {
            case .control: false
            // 方向字符能把后面的字倒过来写。表情符号靠零宽连字符拼起来，这个要留。
            case .format: $0 == "\u{200D}"
            default: true
            }
        }
        // 说明是按 Markdown 写的，标题、加粗的标记和分隔线在提示框里只是一堆符号。
        let text = String(String.UnicodeScalarView(shown.prefix(200))).replacing(/^\s*#{1,6}(?:\s+|$)|^\s*-{3,}\s*$|\*\*/, with: "").trimmingCharacters(in: .whitespaces)
        return text.count > 60 ? text.prefix(60) + "…" : text
    }
}

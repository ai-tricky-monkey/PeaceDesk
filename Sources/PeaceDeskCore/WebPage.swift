import AppKit

/// 官网和 GitHub 上的几页。人点了才用浏览器打开，应用自己从不去访问。
public enum WebPage: CaseIterable, Sendable {
    /// 「使用说明」。
    case guide
    /// 出门在外怎么连回来，私有网络怎么设。
    case awayFromHome
    /// 「常见问题」。
    case commonQuestions
    /// 提一个问题。要写的内容由人自己粘贴，不拼进网址：网址会留在浏览器的历史和沿途的日志里。
    case newIssue

    /// 仓库换了地方，只改这里。
    static let owner = "ai-tricky-monkey", repository = "PeaceDesk"

    public var url: URL {
        let site = "https://\(Self.owner).github.io/\(Self.repository)/"
        let address = switch self {
        case .guide: site
        case .awayFromHome: site + "#away"
        case .commonQuestions: site + "#faq"
        case .newIssue: "https://github.com/\(Self.owner)/\(Self.repository)/issues/new/choose"
        }
        return URL(string: address)!
    }

    /// 照着敲的样子：没有 https://，最后也没有斜杠。
    public var addressToType: String { url.absoluteString.dropFirst("https://".count).trimmingCharacters(in: ["/"]) }

    /// 给旁边的另一台 Mac，那边点一下就打开。选哪台由人在系统的小窗里点。
    @MainActor public func sendByAirDrop() { NSSharingService(named: .sendViaAirDrop)?.perform(withItems: [url]) }
}

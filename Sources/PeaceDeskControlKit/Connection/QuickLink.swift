import PeaceDeskLink
import Foundation

/// 打开就连上某一台 Mac 的网址，放得进书签和快捷指令。冒号和斜线后面写做什么、哪一台：「connect/书房的 Mac mini」。
///
/// 网址谁都能写，网页也能让浏览器打开它，所以别的一律不看。
struct QuickLink: Equatable {
    /// Info.plist 里也写着，要改就两处一起改。
    static let scheme = "peacedesk"

    enum Action: String { case connect, terminal }

    let action: Action
    /// 名字或编号，已经去掉了不能显示的字符。
    let target: String

    init?(_ url: URL) {
        guard url.scheme?.lowercased() == Self.scheme, let action = url.host().flatMap({ Action(rawValue: $0.lowercased()) }) else { return nil }
        let path = url.path(percentEncoded: true).trimmingCharacters(in: ["/"])
        guard path.utf8.count <= 4_000, let target = path.removingPercentEncoding?.asLabel, !target.asTyped.isEmpty else { return nil }
        (self.action, self.target) = (action, target)
    }

    /// 给人拷走的写编号：改了名、有重名都不怕，也没有一长串百分号。
    static func address(of host: DeviceID) -> String { "\(scheme)://\(Action.connect)/\(host)" }

    /// 写的就是这台的编号，不是名字。
    func names(_ host: DeviceID) -> Bool { target.asTyped == host.description }

    /// 先认名字，没有叫这个的再认编号。不止一台就是重名，要让人自己选。
    func hosts(in saved: [SavedHost]) -> [SavedHost] {
        let wanted = target.asTyped, named = saved.filter { $0.name.asTyped == wanted }
        return named.isEmpty ? saved.filter { $0.id.description == wanted } : named
    }
}

private extension String {
    /// 人照着屏幕上的名字打，大小写、全角半角（连空格也分）和两头的空格都看不出差别。
    var asTyped: String { asLabel.precomposedStringWithCompatibilityMapping.lowercased().trimmingCharacters(in: .whitespaces) }
}

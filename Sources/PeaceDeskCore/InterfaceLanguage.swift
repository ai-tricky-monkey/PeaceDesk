import Foundation

// 界面上的字，源码里写中文原文，原文就是键：`String(localized: "取消")`，或者 `Text("取消")` 这种直接收字面量的。
// 英文在 Resources/en.lproj，繁体在 Resources/zh-Hant.lproj，简体就是原文。测试进程里没有这些表，看到的一直是原文。
// 数目写进句子里（`"共 \(count) 项"`），英文的单复数在 Localizable.stringsdict 里分。改完跑 scripts/check-translations。

private let plainDigits = Locale(identifier: "en_US_POSIX")

extension String {
    /// 和系统的那个同名，只有一样不同：数字原样写。系统的会分节，端口 8080 就成了「8,080」。
    public init(localized words: LocalizationValue) { self.init(localized: words, locale: plainDigits) }

    /// 几句话接成一段，没有的那句跳过。中文一句挨着一句，英文中间要空一格。
    public static func paragraph(_ sentences: String?...) -> String {
        let said = sentences.compactMap(\.self)
        return said.dropFirst().reduce(said.first ?? "") { String(localized: "（一句接一句）", defaultValue: "\($0)\($1)") }
    }

    /// 几个名字接着说：「桌面」「文稿」。
    public static func quotedNames(_ names: [String]) -> String {
        let quoted = names.map { String(localized: "「\($0)」") }
        return quoted.dropFirst().reduce(quoted.first ?? "") { String(localized: "（一个名字接一个名字）", defaultValue: "\($0)\($1)") }
    }
}

extension Locale {
    /// 日期、大小的写法跟着界面的语言走，不跟着系统：系统是法文时界面是英文，日期也要写成英文的。
    public static let interface = {
        let chinese = String(localized: "（日期和大小的写法）", defaultValue: "zh_CN")
        return chinese.hasPrefix("zh") ? Locale(identifier: chinese) : .current
    }()
}

import CryptoKit
import PeaceDeskCore
import Foundation

/// 收到的名字和相对路径要守的规矩。对方给什么都不可信：有一段可疑就整个拒绝，不去修补。
enum FileName {
    /// 系统允许的最长名字，按 UTF-16 算（2026-12-26 在 APFS 上实测，255 个汉字可以，256 个不行）。
    private static let maxLength = 255
    /// 系统的路径上限。
    private static let maxPathBytes = 1_024

    static func check(_ path: [String]) throws {
        guard !path.isEmpty else { throw FileProblem(.illegalName, String(localized: "是空的")) }
        guard path.reduce(0, { $0 + $1.utf8.count + 1 }) <= maxPathBytes else { throw FileProblem(.illegalName, String(localized: "路径太长")) }
        try path.forEach(check)
    }

    static func check(_ name: String) throws {
        guard !name.isEmpty, name != ".", name != ".." else { throw FileProblem(.illegalName, String(localized: "是空的，或指向别的文件夹")) }
        guard name.utf16.count <= maxLength else { throw FileProblem(.illegalName, String(localized: "太长")) }
        // 按字节找：斜杠后面跟着组合字符时，Swift 把它们当成一个字，contains("/") 会漏掉。
        guard !name.utf8.contains(UInt8(ascii: "/")) else { throw FileProblem(.illegalName, String(localized: "含有斜杠")) }
        guard !name.unicodeScalars.contains(where: \.canDisguiseText) else { throw FileProblem(.illegalName, String(localized: "含有控制字符")) }
        guard !isPartial(name) else { throw FileProblem(.unfinishedTransfer) }
    }

    /// 同名时依次试「名字」「名字 2」「名字 3」，编号放在扩展名前面。
    static func candidates(for name: String) -> some Sequence<String> {
        let whole = name as NSString, ending = whole.pathExtension
        // 「v1.2」「第 3. 版」里的点不是扩展名。
        let hasExtension = ending.count <= 20 && ending.contains(where: \.isLetter) && !ending.contains(" ")
        let stem = hasExtension ? whole.deletingPathExtension : name, suffix = hasExtension ? "." + ending : ""
        return (1...9_999).lazy.map { number in
            guard number > 1 else { return name }
            let tail = " \(number)" + suffix
            var stem = stem
            while stem.utf16.count + tail.utf16.count > maxLength, !stem.isEmpty { stem.removeLast() }
            return stem + tail
        }
    }

    /// 没收完的内容放在同一个文件夹的隐藏文件里，改名才是原子的。名字由来源决定，下次才找得到。
    static func partial(of source: String) -> String { ".peacedesk-\(digest(source)).part" }

    static func isPartial(_ name: String) -> Bool { name.hasPrefix(".peacedesk-") && name.hasSuffix(".part") }

    /// 来源只用来比对是不是同一个，不需要让对方知道本机的路径。
    static func digest(_ source: String) -> String {
        SHA256.hash(data: Data(source.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}

extension Unicode.Scalar {
    /// 控制字符、换行，以及能让文字倒着显示的方向控制符：后者可以把「.app」显示成「.jpg」。
    ///
    /// 不用 CharacterSet.controlCharacters：它把零宽连接符和方向标记也算进去，会误伤表情符号和聊天软件导出的文件。
    var canDisguiseText: Bool {
        switch properties.generalCategory {
        case .control, .lineSeparator, .paragraphSeparator: true
        default: (0x202A...0x202E).contains(value) || (0x2066...0x2069).contains(value)
        }
    }
}

import PeaceDeskCore
import Foundation

/// 文件面板里的话。
extension Wording {
    /// 访达把主目录下这几个文件夹显示成中文名，磁盘上仍是英文。
    private static let standardFolders = ["Desktop": String(localized: "桌面"), "Documents": String(localized: "文稿"), "Downloads": String(localized: "下载"), "Pictures": String(localized: "图片"), "Music": String(localized: "音乐"), "Movies": String(localized: "影片"), "Public": String(localized: "公共"),
                                          "Applications": String(localized: "应用程序")]

    /// 是主目录下的标准文件夹时，访达里叫什么。别处也叫「Documents」的是人自己起的名字，不能改。
    /// - Parameter home: 那台 Mac 的主目录在哪，还不知道时一律不改。
    static func standardFolderName(_ path: String, home: String?) -> String? {
        let name = (path as NSString).lastPathComponent
        return home.flatMap { path == $0 + "/" + name ? standardFolders[name] : nil }
    }

    /// 存到了哪个文件夹：「主目录」「下载」「下载 → PeaceDesk」「合同」。
    static func folderName(_ path: String, home: String?) -> String {
        if path == home { return String(localized: "主目录") }
        // 没有另外选的都存在这里。文件夹一次都没打开过的话，还不知道那台 Mac 的主目录在哪。
        if path.hasSuffix("/Downloads/PeaceDesk") { return String(localized: "下载 → PeaceDesk") }
        return standardFolderName(path, home: home) ?? (path as NSString).lastPathComponent.asLabel
    }

    /// 「还剩 35 秒」「还剩 3 分钟」「还剩 1 小时 20 分钟」。越久说得越粗，数字才不会一直跳。
    static func timeLeft(_ seconds: Double) -> String {
        guard seconds >= 0, seconds < 86_400 else { return String(localized: "还要一天以上") }
        let fives = Int((seconds / 5).rounded(.up)) * 5, minutes = Int((seconds / 60).rounded())
        if fives < 60 { return String(localized: "还剩 \(max(5, fives)) 秒") }
        if minutes < 60 { return String(localized: "还剩 \(max(1, minutes)) 分钟") }
        let rounded = Int((seconds / 300).rounded()) * 5
        return rounded % 60 == 0 ? String(localized: "还剩 \(rounded / 60) 小时") : String(localized: "还剩 \(rounded / 60) 小时 \(rounded % 60) 分钟")
    }

    /// 「8.3 MB/秒」「12 MB/秒」。只留两位，不然最后一位一直在跳。
    static func speed(_ bytesPerSecond: Int) -> String {
        let bytes = Double(max(0, bytesPerSecond)), step = bytes < 100 ? 1 : pow(10, (log10(bytes)).rounded(.down) - 1)
        return String(localized: "\(size(Int64((bytes / step).rounded() * step)))/秒")
    }
}

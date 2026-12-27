import AppKit

extension NSPasteboard {
    /// 把从那台 Mac 的画面上拷下来的图片放进剪贴板。正好被别的程序抢先时返回 false。
    ///
    /// 带着自己的记号，共用剪贴板时不会把它又送回那台。人是要留着用的，所以不叫剪贴板历史别记。
    public static func placeCopiedPicture(_ png: Data, on name: Name) -> Bool {
        withExclusiveUse(of: name, ClipboardContent(parts: [.init(kind: .png, data: png)]).write(to:)) != nil
    }
}

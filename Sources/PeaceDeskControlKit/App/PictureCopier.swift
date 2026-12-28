import AppKit
import PeaceDeskCore
import PeaceDeskMedia
import PeaceDeskShare

/// 把那台 Mac 此刻的画面拷进这台 Mac 的剪贴板。只进剪贴板，不存文件。
@MainActor enum PictureCopier {
    /// 一张 5K 的画出来再压缩要几百毫秒，不能占着主线程。所有窗口共用一条：后按的最后才放上去，不会被先按的盖掉。
    private static let queue = DispatchQueue(label: "peacedesk.picture.copy", qos: .userInitiated, autoreleaseFrequency: .workItem)

    /// - Parameters:
    ///   - picture: 没有画面，或者停在旧的一张上时给 nil。
    ///   - say: 拷好了、没有画面可拷，都说一句。
    static func copy(_ picture: ReceivedPicture?, to pasteboard: NSPasteboard.Name, say: @escaping @MainActor (String) -> Void) {
        guard let picture else { return say(String(localized: "现在没有画面可拷")) }
        queue.async {
            let isCopied = (try? PictureSnapshot.png(of: picture.frame.pixels)).map { NSPasteboard.placeCopiedPicture($0, on: pasteboard) } ?? false
            Task { @MainActor in say(isCopied ? String(localized: "画面拷好了，可以粘贴") : String(localized: "画面没拷成，可以再试一次")) }
        }
    }
}

extension RemoteSessionModel {
    /// 眼前的就是那台 Mac 此刻的样子，不是停住的旧画面。
    var showsCurrentPicture: Bool { showsPicture && !isScreenOff && !problems.contains(.pictureRecovering) }
}

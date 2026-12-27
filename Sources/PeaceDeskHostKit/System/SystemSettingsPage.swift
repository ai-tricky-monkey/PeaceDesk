import Foundation

/// 「系统设置」里能直接打开的几页。录屏、辅助功能、本地网络那三页在 `PrivacySettings`。
public enum SystemSettingsPage: String, CaseIterable, Sendable {
    /// 台式机上这一页叫「能耗」。
    case battery = "com.apple.Battery-Settings.extension"
    case users = "com.apple.Users-Groups-Settings.extension"
    case loginItems = "com.apple.LoginItems-Settings.extension"
    case sharing = "com.apple.Sharing-Settings.extension"
    case storage = "com.apple.settings.Storage"
    case lockScreen = "com.apple.Lock-Screen-Settings.extension"
    case keyboard = "com.apple.Keyboard-Settings.extension"
    case fileVault = "com.apple.settings.PrivacySecurity.extension?FileVault"
    case filesAndFolders = "com.apple.settings.PrivacySecurity.extension?Privacy_FilesAndFolders"

    var url: URL { URL(string: "x-apple.systempreferences:\(rawValue)")! }
}

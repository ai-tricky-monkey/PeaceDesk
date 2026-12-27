import Foundation

/// 应用正从哪里运行。录屏授权按安装路径记，自启文件也写死了路径，所以只认「应用程序」里固定名字的那一份。
public enum InstallLocation: Equatable, Sendable {
    case applications
    /// 从「下载」里直接打开时，系统会搬到一个临时位置运行，重启后那个路径就没了。
    case translocated
    case elsewhere

    public static let bundlePath = "/Applications/PeaceDeskHost.app"

    public init(bundlePath: String) {
        if bundlePath.contains("/AppTranslocation/") {
            self = .translocated
        } else {
            self = URL(fileURLWithPath: bundlePath).standardizedFileURL.path == Self.bundlePath ? .applications : .elsewhere
        }
    }

    public static var current: InstallLocation { InstallLocation(bundlePath: Bundle.main.bundlePath) }
}

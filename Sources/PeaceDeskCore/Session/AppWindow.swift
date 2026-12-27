/// 被控机上开着的一个应用窗口，可以单独拿过来用。
public struct AppWindow: Codable, Equatable, Identifiable, Sendable {
    /// 名单最多这么长，再长人也挑不过来。
    public static let most = 60
    /// 应用名、标题各最多这么长。
    private static let longestName = 120
    private static let sizes = 1...20_000

    /// `CGWindowID`。
    public var id: UInt32
    public var app: String
    public var title: String
    /// 单位是点。
    public var width: Int
    public var height: Int

    public init(id: UInt32, app: String, title: String, width: Int, height: Int) {
        self.id = id
        self.app = app
        self.title = title
        self.width = width
        self.height = height
    }

    /// 收拾到上限以内，放在前面的留着。发之前、收到以后都做一遍：名字是各个应用起的，名单来自另一台 Mac。
    public static func limited(_ windows: [AppWindow]) -> [AppWindow] {
        var seen: Set<UInt32> = []
        return windows.filter { sizes.contains($0.width) && sizes.contains($0.height) && seen.insert($0.id).inserted }.prefix(most).map {
            AppWindow(id: $0.id, app: shortened($0.app), title: shortened($0.title), width: $0.width, height: $0.height)
        }
    }

    /// 按标量数，不按字符数：一个字符后面可以跟着一百万个音调符号。
    private static func shortened(_ name: String) -> String { String(String.UnicodeScalarView(name.unicodeScalars.prefix(longestName))) }
}

/// 给一个窗口加的那块屏为什么没有了。认不出的名字也读得出来，以后可以接着加。
public struct AddedScreenProblem: RawRepresentable, Codable, Hashable, Error, Sendable {
    public var rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    /// 窗口搬不过来：正在全屏，或者没有响应。
    public static let windowCannotMove = Self(rawValue: "windowCannotMove")
    /// 窗口关掉了，或者应用退出了。
    public static let windowClosed = Self(rawValue: "windowClosed")
}

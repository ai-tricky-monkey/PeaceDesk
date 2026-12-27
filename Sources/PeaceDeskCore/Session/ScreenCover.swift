/// 那台 Mac 的屏幕遮着没有。遮着时它前面的人看到黑屏，键盘鼠标也不管用，远程照常看、照常用。
public enum ScreenCoverState: Codable, Equatable, Sendable {
    case on
    case off
    /// 没能遮住，或者遮着遮着出了事。出事的那种，撤掉之前先锁屏。
    case failed(ScreenCoverFailure)
    /// 坐在它前面的人收回去了。
    case takenBack
}

/// 为什么没能遮住。认不出的名字也读得出来，以后可以接着加。
public struct ScreenCoverFailure: RawRepresentable, Codable, Hashable, Sendable {
    public var rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    /// 锁屏以后不会马上要密码：断开时锁了也等于没锁，桌面就敞着。
    public static let passwordNotImmediate = Self(rawValue: "passwordNotImmediate")
    /// 没查出锁屏以后要不要密码。
    public static let passwordUnknown = Self(rawValue: "passwordUnknown")
    /// 没给控制键鼠的授权。
    public static let accessibilityDenied = Self(rawValue: "accessibilityDenied")
    /// 系统不让拦它的键盘鼠标。
    public static let inputNotBlocked = Self(rawValue: "inputNotBlocked")
    /// 没法把遮在上面的黑窗口从画面里去掉，硬遮的话远程也只看得到全黑。
    public static let pictureNotExcluded = Self(rawValue: "pictureNotExcluded")
    /// 坐在它前面的人刚收回过，要过一阵才能再遮。
    public static let takenBackRecently = Self(rawValue: "takenBackRecently")
    /// 管遮挡的进程没起来、没遮全，或者中途没了。
    public static let interrupted = Self(rawValue: "interrupted")
}

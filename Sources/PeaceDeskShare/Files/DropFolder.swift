import CoreGraphics

/// 在画面的某个位置松手，会存进那台 Mac 的哪个文件夹。
public struct DropFolder: Codable, Equatable, Sendable {
    /// 完整路径。
    public var path: String
    /// 那台 Mac 的主目录，用来认出「桌面」「文稿」这些。
    public var home: String
    /// 它占着画面的哪一块，左上角是原点，0 到 1。
    public var area: CGRect

    public init(path: String, home: String, area: CGRect) {
        self.path = path
        self.home = home
        self.area = area
    }
}

/// 画面里的一个位置，左上角是原点，0 到 1。
public struct DropPoint: Equatable, Sendable {
    public var x: Float
    public var y: Float

    public init(x: Float, y: Float) {
        self.x = x
        self.y = y
    }
}

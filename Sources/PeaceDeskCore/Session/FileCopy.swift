import Foundation

/// 人在一台 Mac 上复制或拖动的几个文件，说给另一台听。
///
/// 只有编号、个数和大小，名字和路径要凭编号到文件通道里问：剪贴板通道的一条消息超过 4 KB，旧版会断开。
public struct FileCopy: Codable, Equatable, Sendable {
    public var id: UUID
    /// 选中了几项，一个文件夹算一项。
    public var count: Int
    /// 一共多大。里面有文件夹、一时数不完时是 nil。
    public var bytes: Int64?

    public init(id: UUID, count: Int, bytes: Int64?) {
        self.id = id
        self.count = count
        self.bytes = bytes
    }

    /// 数字来自另一台 Mac，不合情理的当没说。
    public var isPlausible: Bool { count > 0 && bytes ?? 0 >= 0 }
}

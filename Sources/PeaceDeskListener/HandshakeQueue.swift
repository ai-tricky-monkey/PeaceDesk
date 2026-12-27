/// 还没通过验证的连接，先来的在前。
///
/// 位子有限，满了要让出一个。让的是占得最多的那个来源里最早的一条：有人用一个地址不停地换新连接来占位子时，只挤得掉他自己，挤不掉正在连过来的主控端。
/// 同一网络里有人用几十个地址轮着占，这里挡不住，他停手才恢复。做得到这一步的人，本来也能让整个网络断掉。
struct HandshakeQueue<Connection> {
    /// 主控端重连时会把几个地址一起拨，剪贴板和文件也各拨一条，看起来都是同一个来源，所以要比它们加起来多得多。
    static var limit: Int { 32 }

    private(set) var waiting: [(connection: Connection, source: [UInt8])] = []

    /// 返回要让出来的那一条。
    mutating func add(_ connection: Connection, from source: [UInt8]) -> Connection? {
        waiting.append((connection, source))
        guard waiting.count > Self.limit else { return nil }
        let counts = Dictionary(waiting.map { ($0.source, 1) }, uniquingKeysWith: +), most = counts.values.max()
        return waiting.firstIndex { counts[$0.source] == most }.map { waiting.remove(at: $0).connection }
    }

    mutating func remove(where isDone: (Connection) -> Bool) { waiting.removeAll { isDone($0.connection) } }
}

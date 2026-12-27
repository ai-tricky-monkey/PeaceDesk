import Foundation

/// 映射过来的端口，那一头怎么样。
enum PortAnswer: Equatable, Sendable {
    /// 有服务在听。
    case listening
    case nobodyListening
    /// 问了半天没有回音，或者根本到不了。
    case silent
    case unknownAddress
    /// 那台 Mac 不让用这把钥匙映射。
    case forbidden
    case failed

    /// - Parameter failure: ssh 日志里 `open failed: ` 后面的话。有一半是那台 Mac 发来的，只拿来对照，不给人看。
    init(failure: String) {
        func says(_ signs: String...) -> Bool { signs.contains { failure.contains($0) } }
        self = if says("prohibited") { .forbidden }
            else if says("refused") { .nobodyListening }
            else if says("timed out", "No route to host", "is down", "unreachable") { .silent }
            else if says("nodename", "name resolution") { .unknownAddress }
            else { .failed }
    }
}

/// 从 ssh 的日志里看每个本机端口后面有没有服务。本机端口有 ssh 在听，不等于那边有人在听。
///
/// 每来一个连接，日志里是这样三句，最后一句是两种之一：
///
///     debug1: channels.c:channel_post_port_listener():2031 (bin=…, pid=…): Connection to port 3000 forwarding to localhost port 3000 requested.
///     debug1: channels.c:channel_new():559 (bin=…, pid=…): channel 4: new direct-tcpip [direct-tcpip] (inactive timeout: 0)
///     debug2: channels.c:channel_input_open_confirmation():3677 (bin=…, pid=…): channel 4: open confirm rwindow 2097152 rmax 32768
///     channel 4: open failed: connect failed: Connection refused
struct ForwardingLog {
    /// 前三句平时不记。只让这三处多说，别的调试信息都不要。
    static let verbosity = "LogVerbose=channels.c:channel_post_port_listener():*,channels.c:channel_new():*,channels.c:channel_input_open_confirmation():*"

    private var unfinishedLine: [UInt8] = []
    /// 刚有连接进来的本机端口，紧接着的新通道就是它的。
    private var arrivingPort: UInt16?
    /// 还没有下文的通道。
    private var ports: [Int: UInt16] = [:]

    /// 接着读新写进去的。每个本机端口只给最后一次的结果。
    mutating func read(_ bytes: some Sequence<UInt8>) -> [UInt16: PortAnswer] {
        var answers: [UInt16: PortAnswer] = [:]
        for byte in bytes {
            if byte == UInt8(ascii: "\n") {
                if let (port, answer) = read(line: String(decoding: unfinishedLine, as: UTF8.self)) { answers[port] = answer }
                unfinishedLine.removeAll(keepingCapacity: true)
            } else if unfinishedLine.count < 4_096 {
                unfinishedLine.append(byte)
            }
        }
        return answers
    }

    private mutating func read(line: String) -> (UInt16, PortAnswer)? {
        if let (port, _) = Self.number(after: "Connection to port ", in: line) {
            arrivingPort = UInt16(exactly: port)
        } else if let (channel, event) = Self.number(after: "channel ", in: line) {
            if event.hasPrefix(": new ") {
                // 编号会重复用，不是映射进来的通道也要把旧的记录清掉。
                ports[channel] = arrivingPort
                arrivingPort = nil
            } else if event.hasPrefix(": open confirm") {
                return ports.removeValue(forKey: channel).map { ($0, .listening) }
            } else if event.hasPrefix(": open failed: ") {
                return ports.removeValue(forKey: channel).map { ($0, PortAnswer(failure: String(event))) }
            }
        }
        return nil
    }

    /// ssh 没能在本机听的那个端口。
    static func refusedPort(in log: String) -> UInt16? {
        log.split(whereSeparator: \.isNewline).lazy.compactMap { number(after: "cannot listen to port: ", in: String($0)) }.first.flatMap { UInt16(exactly: $0.0) }
    }

    /// 去掉说映射的那些句子，剩下的才是这条 ssh 自己怎么了：那边的服务拒绝连接，不等于那台 Mac 拒绝登录。
    static func withoutForwarding(_ log: String) -> String {
        log.split(whereSeparator: \.isNewline).filter { !$0.contains(" channels.c:") && !$0.hasPrefix("channel ") }.joined(separator: "\n")
    }

    private static func number(after sign: String, in line: String) -> (Int, Substring)? {
        guard let range = line.range(of: sign, options: .literal) else { return nil }
        let digits = line[range.upperBound...].prefix { $0.isASCII && $0.isNumber }
        return Int(digits).map { ($0, line[digits.endIndex...]) }
    }
}

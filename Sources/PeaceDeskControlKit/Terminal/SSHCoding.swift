import PeaceDeskCore
import Foundation

/// SSH 协议的二进制编码（RFC 4251 §5）。它是大端，PeaceDeskCore 的 ByteWriter 是小端，不能混用。
struct SSHWriter {
    private(set) var data = Data()

    mutating func byte(_ value: UInt8) { data.append(value) }
    mutating func number(_ value: UInt32) { withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) } }

    mutating func string(_ value: Data) {
        number(UInt32(value.count))
        data.append(value)
    }

    /// 非负大整数：去掉前导 0；最高位是 1 时补一个 0 字节，否则会被读成负数。
    mutating func integer(_ magnitude: Data) {
        let digits = magnitude.drop { $0 == 0 }
        string((digits.first ?? 0) >= 0x80 ? Data([0]) + digits : Data(digits))
    }
}

struct SSHReader {
    private var rest: Data.SubSequence

    init(_ data: Data) { rest = data[...] }

    var isAtEnd: Bool { rest.isEmpty }

    mutating func byte() throws -> UInt8 {
        guard let value = rest.popFirst() else { throw WireError.truncated }
        return value
    }

    mutating func number() throws -> UInt32 {
        var value: UInt32 = 0
        for _ in 0..<4 { value = value << 8 | UInt32(try byte()) }
        return value
    }

    mutating func string() throws -> Data {
        let count = Int(try number())
        guard count <= rest.count else { throw WireError.truncated }
        defer { rest = rest.dropFirst(count) }
        return Data(rest.prefix(count))
    }
}

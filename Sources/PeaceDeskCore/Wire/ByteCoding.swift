import Foundation

public enum WireError: Error, Equatable {
    case truncated
    case malformed(String)
    case tooLarge
}

/// 小端写入。网络上的定长包头都走这里。
public struct ByteWriter {
    public private(set) var bytes: [UInt8]

    public init(capacity: Int = 64) {
        bytes = []
        bytes.reserveCapacity(capacity)
    }

    public mutating func put<T: FixedWidthInteger>(_ value: T) {
        withUnsafeBytes(of: value.littleEndian) { bytes.append(contentsOf: $0) }
    }

    public mutating func put(_ value: Float) { put(value.bitPattern) }

    public mutating func put(_ text: String) throws {
        let utf8 = Array(text.utf8)
        guard utf8.count <= Int(UInt16.max) else { throw WireError.tooLarge }
        put(UInt16(utf8.count))
        bytes.append(contentsOf: utf8)
    }

    public mutating func put(raw: some Sequence<UInt8>) { bytes.append(contentsOf: raw) }
}

/// 小端读取。输入来自网络，任何越界都抛错，绝不崩溃。
public struct ByteReader {
    private let bytes: [UInt8]
    private var offset = 0

    public init(_ bytes: some Sequence<UInt8>) { self.bytes = Array(bytes) }

    public var remaining: Int { bytes.count - offset }

    public mutating func get<T: FixedWidthInteger>(_ type: T.Type = T.self) throws -> T {
        let size = MemoryLayout<T>.size
        guard remaining >= size else { throw WireError.truncated }
        defer { offset += size }
        return bytes.withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: T.self)) }
    }

    public mutating func getFloat() throws -> Float {
        let value = Float(bitPattern: try get(UInt32.self))
        guard value.isFinite else { throw WireError.malformed("float") }
        return value
    }

    public mutating func getRaw(_ count: Int) throws -> [UInt8] {
        guard count >= 0, remaining >= count else { throw WireError.truncated }
        defer { offset += count }
        return Array(bytes[offset..<offset + count])
    }
}

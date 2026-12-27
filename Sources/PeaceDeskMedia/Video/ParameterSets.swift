import CoreMedia
import Foundation

/// 每帧画面在网络上的字节：先是参数集的个数和内容，再是带长度前缀的 HEVC 数据。
///
/// 只有关键帧带参数集，所以从任何一个关键帧开始都能解码，不需要另外的协商。
enum FramedVideo {
    private static let maxSets = 16

    static func header(parameterSets: [[UInt8]]) -> [UInt8] {
        var bytes = [UInt8(parameterSets.count)]
        for set in parameterSets {
            bytes += [UInt8(truncatingIfNeeded: set.count), UInt8(truncatingIfNeeded: set.count >> 8)]
            bytes += set
        }
        return bytes
    }

    /// 返回参数集和画面数据的起点。字段越界时返回 nil。
    static func parse(_ bytes: [UInt8]) -> (parameterSets: [ArraySlice<UInt8>], payloadStart: Int)? {
        guard let count = bytes.first, count <= maxSets else { return nil }
        var sets: [ArraySlice<UInt8>] = [], offset = 1
        for _ in 0..<count {
            guard offset + 2 <= bytes.count else { return nil }
            let size = Int(bytes[offset]) | Int(bytes[offset + 1]) << 8
            offset += 2
            guard size > 0, offset + size <= bytes.count else { return nil }
            sets.append(bytes[offset..<offset + size])
            offset += size
        }
        return offset < bytes.count ? (sets, offset) : nil
    }

    static func parameterSets(of format: CMFormatDescription) -> [[UInt8]]? {
        var count = 0, lengthSize: Int32 = 0
        guard CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
                                                                 parameterSetCountOut: &count, nalUnitHeaderLengthOut: &lengthSize) == noErr,
              lengthSize == 4, count <= maxSets else { return nil }
        var sets: [[UInt8]] = []
        for index in 0..<count {
            var pointer: UnsafePointer<UInt8>?, size = 0
            guard CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, parameterSetIndex: index, parameterSetPointerOut: &pointer, parameterSetSizeOut: &size,
                                                                     parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr,
                  let pointer, size > 0, size <= Int(UInt16.max) else { return nil }
            sets.append(Array(UnsafeBufferPointer(start: pointer, count: size)))
        }
        return sets
    }

    static func formatDescription(from sets: [ArraySlice<UInt8>]) -> CMFormatDescription? {
        let joined = sets.flatMap { $0 }, sizes = sets.map(\.count)
        var format: CMFormatDescription?
        joined.withUnsafeBufferPointer { buffer in
            var offset = 0
            let pointers = sizes.map { size -> UnsafePointer<UInt8> in
                defer { offset += size }
                return buffer.baseAddress! + offset
            }
            _ = CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: nil, parameterSetCount: pointers.count, parameterSetPointers: pointers,
                                                                    parameterSetSizes: sizes, nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &format)
        }
        return format
    }
}

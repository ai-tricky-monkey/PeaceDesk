import PeaceDeskCore
import Foundation

/// 那台 Mac 的登录密码。只在要用的那一会儿留在内存里，没人拿着了就抹掉。
///
/// 用类，不用 `Data` 或 `String`：那两样每传一次就可能多一份拷贝，短的还直接放在栈上，都抹不到。
/// 发出去的那一份归系统的编码和加密管，也抹不到。
final class HostPassword: @unchecked Sendable {
    /// 那边最多收这么长。
    static let maximumLength = 256

    /// 建好以后不再改，哪个线程都能读。
    private let bytes: UnsafeMutableRawBufferPointer

    /// 空的、太长的、带换行和控制符的返回 nil：锁屏界面输不了，那边一个字都不会打。
    init?(_ text: String) {
        guard (1...Self.maximumLength).contains(text.utf8.count), !text.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else { return nil }
        bytes = .allocate(byteCount: text.utf8.count, alignment: 1)
        bytes.copyBytes(from: text.utf8)
    }

    /// 补零补到一样长的，见 `padded`。
    init?(padded: Data) {
        let length = padded.withUnsafeBytes { $0.firstIndex(of: 0) ?? $0.count }
        guard (1...Self.maximumLength).contains(length) else { return nil }
        bytes = .allocate(byteCount: length, alignment: 1)
        padded.withUnsafeBytes { bytes.copyMemory(from: UnsafeRawBufferPointer(rebasing: $0.prefix(length))) }
    }

    deinit {
        memset_s(bytes.baseAddress!, bytes.count, 0, bytes.count)
        bytes.deallocate()
    }

    /// 都补到一样长再封，密文的长短就看不出密码有几个字。用完要 `wipe()`。
    func padded() -> Data {
        var padded = Data(count: Self.maximumLength)
        padded.withUnsafeMutableBytes { $0.copyMemory(from: UnsafeRawBufferPointer(bytes)) }
        return padded
    }

    /// 发给那台 Mac 的那一条。
    var message: ControllerMessage { .unlock(password: Data(UnsafeRawBufferPointer(bytes))) }
}

extension Data {
    /// 编译器会省掉它觉得没用的清零，`memset_s` 不会。
    mutating func wipe() { withUnsafeMutableBytes { if let start = $0.baseAddress { _ = memset_s(start, $0.count, 0, $0.count) } } }
}

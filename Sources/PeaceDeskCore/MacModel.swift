import AppKit
import UniformTypeIdentifiers

/// 一台 Mac 的型号，`hw.model` 那种写法，例如「Mac16,10」。
public enum MacModel {
    /// 这台 Mac 的。
    public static var current: String? { read("hw.model") }

    /// 这台 Mac 的芯片，例如「Apple M4 Max」。
    static var chip: String? { read("machdep.cpu.brand_string") }

    private static func read(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 1 else { return nil }
        var value = [UInt8](repeating: 0, count: size)
        guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return nil }
        return String(decoding: value.prefix { $0 != 0 }, as: UTF8.self)
    }

    /// 系统自带的产品图，和「关于本机」里的一样。系统不认识这个型号时是 nil。
    ///
    /// - Parameter model: 可能是另一台 Mac 发来的，写了什么都不会出错。
    public static func picture(of model: String) -> NSImage? {
        guard (1...32).contains(model.utf8.count), let type = UTType(tag: model, tagClass: UTTagClass(rawValue: "com.apple.device-model-code"), conformingTo: nil), !type.isDynamic else { return nil }
        return NSWorkspace.shared.icon(for: type)
    }
}

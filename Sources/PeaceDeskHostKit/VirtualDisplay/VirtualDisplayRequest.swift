import PeaceDeskCore
import Foundation

/// 要一块什么样的虚拟屏。宽高按点；一块屏只有这一个模式。
public struct VirtualDisplayRequest: Codable, Hashable, Sendable {
    public enum RefreshRate: Int, Codable, Sendable { case hz60 = 60, hz120 = 120 }

    public let width: Int
    public let height: Int
    public let scale: Int
    public let refreshRate: RefreshRate
    public let isHDR: Bool

    public var pixelWidth: Int { width * scale }
    public var pixelHeight: Int { height * scale }

    private static let leastWidth = 640, leastHeight = 480
    private static let longestSide = 7_680, longestShortSide = 4_320
    /// 2 倍屏的长边、短边比这小，系统会退回 1 倍，字就虚了（sill 在 27.2.1 上实测）。
    private static let leastRetinaLongSide = 800.0, leastRetinaShortSide = 540.0
    /// 正好这么宽的屏建得出来，但永远不会上线，窄 2 点就正常（uulan 在 27.3 上实测）。
    private static let unusableWidths = [3_840, 4_096]
    /// 1 倍屏像素再多，系统就会让它退回 1080p（uulan 在 27.3 上实测 4608×2592、5120×2160 都这样）。
    private static let mostPlainPixels = 10_240_000.0

    public init(width: Int, height: Int, scale: Int, refreshRate: RefreshRate, isHDR: Bool) throws {
        func check(_ isValid: Bool, _ problem: String) throws {
            guard isValid else { throw VirtualDisplayError.invalidRequest(String(localized: "\(problem)：\(width)×\(height)@\(scale)x")) }
        }
        // 先查范围再相乘：数值可能来自网络，大到一乘就溢出。
        try check((Self.leastWidth...Self.longestSide).contains(width) && (Self.leastHeight...Self.longestSide).contains(height), String(localized: "尺寸超出范围"))
        try check((1...2).contains(scale), String(localized: "倍率只能是 1 或 2"))
        try check(max(width, height) * scale <= Self.longestSide && min(width, height) * scale <= Self.longestShortSide, String(localized: "像素太多"))
        try check(width.isMultiple(of: 2) && height.isMultiple(of: 2), String(localized: "宽高必须是偶数"))
        try check(!Self.unusableWidths.contains(width), String(localized: "这个宽度的虚拟屏不会上线"))
        self.width = width
        self.height = height
        self.scale = scale
        self.refreshRate = refreshRate
        self.isHDR = isHDR
    }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            width: fields.decode(Int.self, forKey: .width), height: fields.decode(Int.self, forKey: .height), scale: fields.decode(Int.self, forKey: .scale),
            refreshRate: fields.decode(RefreshRate.self, forKey: .refreshRate), isHDR: fields.decode(Bool.self, forKey: .isHDR))
    }

    /// 按主控端屏幕挑尺寸，宽高按点。参数可以直接来自网络：离谱的值会报错，其余都能得到一个可用的尺寸。
    public static func fitting(width: Double, height: Double, scale: Double, refreshRate: Double, isHDR: Bool) throws -> VirtualDisplayRequest {
        // NaN 不落在任何范围里，也在这里被拒绝。
        guard (1...100_000).contains(width), (1...100_000).contains(height), (0.5...8).contains(scale) else {
            throw VirtualDisplayError.invalidRequest(String(localized: "主控端屏幕尺寸不合理：\(String(describing: width))×\(String(describing: height))@\(String(describing: scale))x"))
        }
        var width = width, height = height, density = scale >= 1.5 ? 2.0 : 1.0
        if density == 2 {
            let enlarge = max(1, leastRetinaLongSide / max(width, height), leastRetinaShortSide / min(width, height))
            (width, height) = (width * enlarge, height * enlarge)
        }
        let shrink = min(1, Double(longestSide) / (max(width, height) * density), Double(longestShortSide) / (min(width, height) * density))
        (width, height) = (width * shrink, height * shrink)
        if density == 1, width * height > mostPlainPixels { (width, height, density) = (width / 2, height / 2, 2) }
        // 按比例缩小会差一点点，补上再取整，免得 2160 变成 2158。
        func even(_ points: Double, atLeast least: Int) -> Int { max(least, Int(points + 0.01) / 2 * 2) }
        let evenWidth = even(width, atLeast: leastWidth)
        return try VirtualDisplayRequest(
            width: unusableWidths.contains(evenWidth) ? evenWidth - 2 : evenWidth, height: even(height, atLeast: leastHeight), scale: Int(density),
            refreshRate: refreshRate > 75 ? .hz120 : .hz60, isHDR: isHDR)
    }
}

/// 建成的虚拟屏实际能显示多亮。
public enum VirtualDisplayDynamicRange: String, Codable, Sendable {
    case standard
    /// 有高光，但系统会先把 HDR 视频压到白点的 5 倍：1000 和 4000 尼特都只剩 496（sill 实测）。
    case toneMappedHDR
    /// 参考屏，HDR 视频的亮度基本照原样（sill 实测 1000 尼特得 1004）。
    case referenceHDR
}

/// 系统凭这三个编号认一块屏：同时只能有一块，还会恢复它上次的模式。
struct VirtualDisplayIdentity: Hashable, Sendable {
    /// 真显示器的厂商编号是三个 5 位字母，最高位总是 0，所以不会撞上。
    static let vendor: UInt32 = 0xDE5C
    /// 人另外加的几块从这个产品编号起，前两个归当主屏的那块。
    static let firstAddedProduct: UInt32 = 3

    let vendor: UInt32
    let product: UInt32
    let serial: UInt32
}

/// 交给小进程去建的一块屏。
struct VirtualDisplaySpec: Codable, Hashable, Sendable {
    let request: VirtualDisplayRequest
    let dynamicRange: VirtualDisplayDynamicRange
    /// 系统给原来的身份恢复了错误的模式，换一个它没见过的身份。
    let isSalted: Bool
    /// 人另外加的第几块。一样大的几块要能同时存在，也要各记各的位置。当主屏的那块是 nil。
    var slot: Int?

    /// 尺寸、倍率、刷新率、HDR 有一项不同，编号就不同，这样新屏才能和旧屏同时存在。
    /// 编号是算出来的而不是随机的：每个新身份都会让系统在 /Library/ColorSync 里留一个描述文件。
    var identity: VirtualDisplayIdentity {
        let range: UInt32 = switch dynamicRange { case .standard: 0; case .toneMappedHDR: 1; case .referenceHDR: 2 }
        // 宽高的一半最大 3840，各占 12 位。
        let size = UInt32(request.width / 2) << 12 | UInt32(request.height / 2)
        let serial = size << 4 | range << 2 | (request.refreshRate == .hz120 ? 2 : 0) | (request.scale == 2 ? 1 : 0)
        let first = slot.map { VirtualDisplayIdentity.firstAddedProduct + UInt32($0 - 1) * 2 } ?? 1
        return VirtualDisplayIdentity(vendor: VirtualDisplayIdentity.vendor, product: isSalted ? first + 1 : first, serial: serial)
    }
}

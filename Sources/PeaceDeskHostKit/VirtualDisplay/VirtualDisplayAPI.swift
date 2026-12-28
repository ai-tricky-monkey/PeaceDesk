import CoreGraphics
import PeaceDeskCore
import Foundation

/// 私有类 `CGVirtualDisplay` 的入口。
///
/// 系统一升级，类、选择子和参数类型都可能变，照旧去调会直接崩。所以先逐个核对，有一处对不上就当不支持。核对只查不建。
struct VirtualDisplayAPI {
    /// 这个系统能建的几档，好的在前。
    let dynamicRanges: [VirtualDisplayDynamicRange]
    private let descriptorType: NSObject.Type, settingsType: NSObject.Type, modeType: NSObject.Type, displayType: NSObject.Type

    private static let newMode = NSSelectorFromString("initWithWidth:height:refreshRate:")
    private static let newHDRMode = NSSelectorFromString("initWithWidth:height:refreshRate:transferFunction:")
    private static let newDisplay = NSSelectorFromString("initWithDescriptor:")
    private static let applySettings = NSSelectorFromString("applySettings:")
    private static let descriptorProperties = [
        "name": "@", "vendorID": "I", "productID": "I", "serialNum": "I", "maxPixelsWide": "I", "maxPixelsHigh": "I", "sizeInMillimeters": "{CGSize=dd}",
        "redPrimary": "{CGPoint=dd}", "greenPrimary": "{CGPoint=dd}", "bluePrimary": "{CGPoint=dd}", "whitePoint": "{CGPoint=dd}", "queue": "@", "terminationHandler": "@?",
    ]

    init?(classPrefix: String = "CGVirtualDisplay") {
        func hasSetters(_ type: AnyClass, _ properties: [String: String]) -> Bool {
            properties.allSatisfy { Self.signature(type, NSSelectorFromString("set\($0.prefix(1).uppercased())\($0.dropFirst()):")) == "v@:\($1)" }
        }
        guard let descriptor = NSClassFromString(classPrefix + "Descriptor") as? NSObject.Type, hasSetters(descriptor, Self.descriptorProperties),
              let settings = NSClassFromString(classPrefix + "Settings") as? NSObject.Type, hasSetters(settings, ["hiDPI": "I", "modes": "@"]),
              let mode = NSClassFromString(classPrefix + "Mode") as? NSObject.Type, Self.signature(mode, Self.newMode) == "@@:IId",
              let display = NSClassFromString(classPrefix) as? NSObject.Type, Self.signature(display, Self.newDisplay) == "@@:@",
              Self.signature(display, Self.applySettings) == "B@:@", Self.signature(display, NSSelectorFromString("displayID")) == "I@:"
        else { return nil }
        (descriptorType, settingsType, modeType, displayType) = (descriptor, settings, mode, display)
        let hasHDRMode = Self.signature(mode, Self.newHDRMode) == "@@:IIdI", hasReference = hasSetters(settings, ["isReference": "B"])
        dynamicRanges = (hasHDRMode && hasReference ? [.referenceHDR] : []) + (hasHDRMode ? [.toneMappedHDR] : []) + [.standard]
    }

    /// 虚拟屏和返回的对象同生同灭。显示器睡着、或同一身份的屏还没撤干净时系统会拒绝，这时返回 nil，过一会儿可以再试。
    func create(_ spec: VirtualDisplaySpec, onTerminated: @escaping () -> Void) throws -> (display: AnyObject, id: CGDirectDisplayID)? {
        guard dynamicRanges.contains(spec.dynamicRange) else { throw VirtualDisplayError.unsupported }
        guard let display = makeDisplay(describe(spec, onTerminated: onTerminated)) else { return nil }
        guard let mode = makeMode(spec), apply([mode], of: spec, to: display) else { throw VirtualDisplayError.helperFailed(String(localized: "系统拒绝了这个模式")) }
        guard let id = display.value(forKey: "displayID") as? CGDirectDisplayID, id != kCGNullDirectDisplay else { throw VirtualDisplayError.helperFailed(String(localized: "系统没有给出屏幕编号")) }
        return (display, id)
    }

    /// 编码里的数字只是参数偏移，不影响怎么调用。
    private static func signature(_ type: AnyClass, _ selector: Selector) -> String? {
        class_getInstanceMethod(type, selector).flatMap(method_getTypeEncoding).map { String(cString: $0).filter { !$0.isNumber } }
    }

    private func describe(_ spec: VirtualDisplaySpec, onTerminated: @escaping () -> Void) -> NSObject {
        let request = spec.request, identity = spec.identity
        // HDR 用 Display P3 的主色，SDR 用 sRGB 的；白点都是 D65。
        let (red, green, blue) = spec.dynamicRange == .standard
            ? (CGPoint(x: 0.64, y: 0.33), CGPoint(x: 0.3, y: 0.6), CGPoint(x: 0.15, y: 0.06)) : (CGPoint(x: 0.68, y: 0.32), CGPoint(x: 0.265, y: 0.69), CGPoint(x: 0.15, y: 0.06))
        // 按每英寸 110 点报物理尺寸，和常见显示器一样，系统才不会替我们改缩放。
        let size = CGSize(width: Double(request.width) / 110 * 25.4, height: Double(request.height) / 110 * 25.4)
        let handler: @convention(block) () -> Void = onTerminated
        let values: [String: Any] = [
            "name": spec.slot.map { "PeaceDesk \($0 + 1)" } ?? "PeaceDesk", "vendorID": identity.vendor, "productID": identity.product, "serialNum": identity.serial,
            "maxPixelsWide": UInt32(request.pixelWidth), "maxPixelsHigh": UInt32(request.pixelHeight), "sizeInMillimeters": NSValue(size: size),
            "redPrimary": NSValue(point: red), "greenPrimary": NSValue(point: green), "bluePrimary": NSValue(point: blue), "whitePoint": NSValue(point: CGPoint(x: 0.3127, y: 0.329)),
            "queue": DispatchQueue(label: "peacedesk.virtual-display"), "terminationHandler": handler,
        ]
        let descriptor = descriptorType.init()
        for (key, value) in values { descriptor.setValue(value, forKey: key) }
        return descriptor
    }

    private func makeDisplay(_ descriptor: NSObject) -> NSObject? {
        typealias New = @convention(c) (UnsafeMutableRawPointer, Selector, NSObject) -> UnsafeMutableRawPointer?
        let new = unsafeBitCast(class_getMethodImplementation(displayType, Self.newDisplay), to: New.self)
        return Self.owned(new(Self.allocate(displayType), Self.newDisplay, descriptor))
    }

    /// 高清模式的宽高按点填，像素由 `hiDPI` 翻倍。
    private func makeMode(_ spec: VirtualDisplaySpec) -> NSObject? {
        let (width, height, hertz) = (UInt32(spec.request.width), UInt32(spec.request.height), Double(spec.request.refreshRate.rawValue))
        guard spec.dynamicRange != .standard else {
            typealias New = @convention(c) (UnsafeMutableRawPointer, Selector, UInt32, UInt32, Double) -> UnsafeMutableRawPointer?
            let new = unsafeBitCast(class_getMethodImplementation(modeType, Self.newMode), to: New.self)
            return Self.owned(new(Self.allocate(modeType), Self.newMode, width, height, hertz))
        }
        typealias New = @convention(c) (UnsafeMutableRawPointer, Selector, UInt32, UInt32, Double, UInt32) -> UnsafeMutableRawPointer?
        let new = unsafeBitCast(class_getMethodImplementation(modeType, Self.newHDRMode), to: New.self)
        return Self.owned(new(Self.allocate(modeType), Self.newHDRMode, width, height, hertz, 1))
    }

    private func apply(_ modes: [NSObject], of spec: VirtualDisplaySpec, to display: NSObject) -> Bool {
        let settings = settingsType.init()
        settings.setValue(modes, forKey: "modes")
        settings.setValue(spec.request.scale == 2 ? 1 : 0, forKey: "hiDPI")
        if spec.dynamicRange == .referenceHDR { settings.setValue(true, forKey: "isReference") }
        typealias Apply = @convention(c) (NSObject, Selector, NSObject) -> Bool
        return unsafeBitCast(class_getMethodImplementation(displayType, Self.applySettings), to: Apply.self)(display, Self.applySettings, settings)
    }

    // init 会吃掉 alloc 给的引用，再还一个新的（失败时还 nil）。用裸指针传，Swift 才不会自作主张多加或多减一次。
    private static func allocate(_ type: NSObject.Type) -> UnsafeMutableRawPointer { (type as AnyObject).perform(NSSelectorFromString("alloc")).toOpaque() }
    private static func owned(_ object: UnsafeMutableRawPointer?) -> NSObject? { object.map { Unmanaged<NSObject>.fromOpaque($0).takeRetainedValue() } }
}

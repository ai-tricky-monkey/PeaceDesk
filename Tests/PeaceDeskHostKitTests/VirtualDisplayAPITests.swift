import ObjectiveC
import XCTest
@testable import PeaceDeskHostKit

/// 对真的私有类只查名字和签名，从不创建；创建过程用同名同签名的假类测。
@MainActor final class VirtualDisplayAPITests: XCTestCase {
    override func setUp() { (FakeDisplay.isAsleep, FakeDisplay.acceptsSettings, FakeDisplay.nextID) = (false, true, 42) }

    /// 在 macOS 26.7.1 上核对过。换了系统版本以后这条失败，说明私有接口变了，虚拟屏会显示成不支持。
    func testThisSystemHasEveryMethodWithTheExpectedSignature() throws {
        XCTAssertEqual(try XCTUnwrap(VirtualDisplayAPI()).dynamicRanges, [.referenceHDR, .toneMappedHDR, .standard])
    }

    func testMissingClassMeansUnsupported() {
        XCTAssertNil(VirtualDisplayAPI(classPrefix: "NoSuchVirtualDisplay"))
    }

    /// 签名变了还照旧调用，参数会错位，进程直接崩掉。
    func testChangedSignatureMeansUnsupported() throws {
        let changes = [
            ("Descriptor", "setVendorID:", "v@:Q"), ("Settings", "setHiDPI:", "v@:B"), ("Mode", "initWithWidth:height:refreshRate:", "@@:QQd"),
            ("", "initWithDescriptor:", "@@:@@"), ("", "applySettings:", "v@:@"), ("", "displayID", "Q@:"),
        ]
        for (index, change) in changes.enumerated() {
            let prefix = "Changed\(index)VirtualDisplay"
            deriveClasses(prefix: prefix) { suffix, type in
                guard suffix == change.0 else { return }
                let selector = NSSelectorFromString(change.1), original = class_getInstanceMethod(type, selector)!
                XCTAssertTrue(class_addMethod(type, selector, method_getImplementation(original), change.2))
            }
            XCTAssertNil(VirtualDisplayAPI(classPrefix: prefix), "\(change)")
        }
        deriveClasses(prefix: "SameVirtualDisplay") { _, _ in }
        XCTAssertNotNil(VirtualDisplayAPI(classPrefix: "SameVirtualDisplay"), "没改签名就应该可用，否则上面的结论不成立")
    }

    func testOlderSystemsOfferFewerHDRTiers() throws {
        XCTAssertEqual(try XCTUnwrap(VirtualDisplayAPI(classPrefix: "FakeSDRVirtualDisplay")).dynamicRanges, [.standard])
        XCTAssertEqual(try XCTUnwrap(VirtualDisplayAPI(classPrefix: "FakeVirtualDisplay")).dynamicRanges, [.referenceHDR, .toneMappedHDR, .standard])
    }

    func testRetinaDisplayIsDescribedInPoints() throws {
        let (display, id) = try create(width: 1728, height: 1116, scale: 2, refreshRate: .hz120, range: .standard)
        XCTAssertEqual(id, 42)
        XCTAssertEqual([display.descriptor.maxPixelsWide, display.descriptor.maxPixelsHigh], [3456, 2232])
        // 每英寸约 110 点，系统按它决定默认缩放
        XCTAssertEqual(display.descriptor.sizeInMillimeters.width, 399, accuracy: 1)
        XCTAssertEqual(display.descriptor.sizeInMillimeters.height, 257.7, accuracy: 1)
        let mode = try XCTUnwrap(display.settings?.modes.first as? FakeMode)
        XCTAssertEqual([mode.width, mode.height, display.settings?.hiDPI], [1728, 1116, 1])
        XCTAssertEqual(mode.refreshRate, 120)
        XCTAssertEqual(display.settings?.modes.count, 1, "一次给两个模式，有的系统版本会让整个桌面会话崩掉")
        XCTAssertEqual(display.descriptor.name, "PeaceDesk")
    }

    func testDisplayCarriesTheIdentityOfItsSpec() throws {
        let spec = try spec(width: 1920, height: 1080, scale: 1, refreshRate: .hz60, range: .standard)
        let descriptor = try create(spec).display.descriptor
        XCTAssertEqual(VirtualDisplayIdentity(vendor: descriptor.vendorID, product: descriptor.productID, serial: descriptor.serialNum), spec.identity)
        XCTAssertEqual(try create(spec).display.settings?.hiDPI, 0)
    }

    func testDynamicRangeIsSetAtCreation() throws {
        func made(_ range: VirtualDisplayDynamicRange) throws -> (transferFunction: UInt32, isReference: Bool?, red: CGPoint, white: CGPoint) {
            let display = try create(width: 1728, height: 1116, scale: 2, refreshRate: .hz60, range: range).display
            return ((display.settings?.modes.first as? FakeMode)?.transferFunction ?? 0, (display.settings as? FakeHDRSettings)?.isReference, display.descriptor.redPrimary, display.descriptor.whitePoint)
        }
        let standard = try made(.standard), toneMapped = try made(.toneMappedHDR), reference = try made(.referenceHDR)
        XCTAssertEqual([standard.transferFunction, toneMapped.transferFunction, reference.transferFunction], [0, 1, 1])
        XCTAssertEqual([standard.isReference, toneMapped.isReference, reference.isReference], [false, false, true])
        XCTAssertEqual([standard.red.x, toneMapped.red.x, reference.red.x], [0.64, 0.68, 0.68], "HDR 用 P3 主色")
        XCTAssertEqual([standard.white.x, reference.white.x], [0.3127, 0.3127])
    }

    func testSystemRefusingForNowIsNotAnError() throws {
        FakeDisplay.isAsleep = true
        XCTAssertNil(try fakeAPI().create(spec()) {})
    }

    func testRejectedModeIsAnErrorAndLeavesNothingBehind() throws {
        FakeDisplay.acceptsSettings = false
        XCTAssertThrowsError(try fakeAPI().create(spec()) {})
        XCTAssertEqual(FakeDisplay.alive, 0)
        FakeDisplay.acceptsSettings = true
        FakeDisplay.nextID = 0
        XCTAssertThrowsError(try fakeAPI().create(spec()) {}, "没有编号的屏没法用")
        XCTAssertEqual(FakeDisplay.alive, 0)
    }

    /// 屏跟着对象走：多一次引用就永远撤不掉，少一次会崩。
    func testDisplayLivesExactlyAsLongAsItsObject() throws {
        var created: (display: AnyObject, id: UInt32)? = try fakeAPI().create(spec()) {}
        XCTAssertNotNil(created)
        XCTAssertEqual(FakeDisplay.alive, 1)
        created = nil
        XCTAssertEqual(FakeDisplay.alive, 0)
    }

    func testSystemTakingTheDisplayAwayIsReported() throws {
        var terminations = 0
        let created = try XCTUnwrap(try fakeAPI().create(spec()) { terminations += 1 })
        let descriptor = try XCTUnwrap(created.display as? FakeDisplay).descriptor
        XCTAssertNotIdentical(try XCTUnwrap(descriptor.queue), DispatchQueue.main, "主线程可能正忙，要在别的队列上通知")
        descriptor.terminationHandler?()
        XCTAssertEqual(terminations, 1)
    }

    // MARK: 工具

    private func fakeAPI() throws -> VirtualDisplayAPI { try XCTUnwrap(VirtualDisplayAPI(classPrefix: "FakeVirtualDisplay")) }

    private func spec(
        width: Int = 1728, height: Int = 1116, scale: Int = 2, refreshRate: VirtualDisplayRequest.RefreshRate = .hz60, range: VirtualDisplayDynamicRange = .standard
    ) throws -> VirtualDisplaySpec {
        VirtualDisplaySpec(request: try VirtualDisplayRequest(width: width, height: height, scale: scale, refreshRate: refreshRate, isHDR: range != .standard), dynamicRange: range, isSalted: false)
    }

    private func create(_ spec: VirtualDisplaySpec) throws -> (display: FakeDisplay, id: UInt32) {
        let created = try XCTUnwrap(try fakeAPI().create(spec) {})
        return (try XCTUnwrap(created.display as? FakeDisplay), created.id)
    }

    private func create(width: Int, height: Int, scale: Int, refreshRate: VirtualDisplayRequest.RefreshRate, range: VirtualDisplayDynamicRange) throws -> (display: FakeDisplay, id: UInt32) {
        try create(spec(width: width, height: height, scale: scale, refreshRate: refreshRate, range: range))
    }

    private func deriveClasses(prefix: String, change: (String, AnyClass) -> Void) {
        for suffix in ["", "Descriptor", "Settings", "Mode"] {
            let type: AnyClass = objc_allocateClassPair(NSClassFromString("FakeVirtualDisplay" + suffix), prefix + suffix, 0)!
            change(suffix, type)
            objc_registerClassPair(type)
        }
    }
}

// MARK: 假类。选择子和签名照 macOS 26.7.1 上查到的写。

@objc(FakeVirtualDisplayDescriptor) private class FakeDescriptor: NSObject {
    @objc var name: NSString?
    @objc var vendorID: UInt32 = 0
    @objc var productID: UInt32 = 0
    @objc var serialNum: UInt32 = 0
    @objc var maxPixelsWide: UInt32 = 0
    @objc var maxPixelsHigh: UInt32 = 0
    @objc var sizeInMillimeters = CGSize.zero
    @objc var redPrimary = CGPoint.zero
    @objc var greenPrimary = CGPoint.zero
    @objc var bluePrimary = CGPoint.zero
    @objc var whitePoint = CGPoint.zero
    @objc var queue: DispatchQueue?
    @objc var terminationHandler: (() -> Void)?
}

@objc(FakeSDRVirtualDisplaySettings) private class FakeSettings: NSObject {
    @objc var hiDPI: UInt32 = 9
    @objc var modes: [NSObject] = []
}

@objc(FakeVirtualDisplaySettings) private final class FakeHDRSettings: FakeSettings {
    @objc var isReference = false
}

@objc(FakeSDRVirtualDisplayMode) private class FakeMode: NSObject {
    let width: UInt32, height: UInt32, refreshRate: Double, transferFunction: UInt32

    fileprivate init(_ width: UInt32, _ height: UInt32, _ refreshRate: Double, _ transferFunction: UInt32) {
        (self.width, self.height, self.refreshRate, self.transferFunction) = (width, height, refreshRate, transferFunction)
    }

    @objc(initWithWidth:height:refreshRate:) convenience init(width: UInt32, height: UInt32, refreshRate: Double) { self.init(width, height, refreshRate, 0) }
}

@objc(FakeVirtualDisplayMode) private final class FakeHDRMode: FakeMode {
    @objc(initWithWidth:height:refreshRate:transferFunction:) convenience init(width: UInt32, height: UInt32, refreshRate: Double, transferFunction: UInt32) {
        self.init(width, height, refreshRate, transferFunction)
    }
}

@objc(FakeVirtualDisplay) private class FakeDisplay: NSObject {
    // 测试都在主线程上一条一条跑。
    nonisolated(unsafe) static var isAsleep = false, acceptsSettings = true, nextID: UInt32 = 42, alive = 0
    let descriptor: FakeDescriptor
    private(set) var settings: FakeSettings?

    @objc(initWithDescriptor:) init?(descriptor: NSObject) {
        guard !Self.isAsleep, let descriptor = descriptor as? FakeDescriptor else { return nil }
        self.descriptor = descriptor
        FakeDisplay.alive += 1
    }

    deinit { FakeDisplay.alive -= 1 }

    @objc(applySettings:) func apply(_ settings: NSObject) -> Bool {
        self.settings = settings as? FakeSettings
        return Self.acceptsSettings
    }

    @objc var displayID: UInt32 { Self.nextID }
}

@objc(FakeSDRVirtualDisplay) private final class FakeSDRDisplay: FakeDisplay {}
@objc(FakeSDRVirtualDisplayDescriptor) private final class FakeSDRDescriptor: FakeDescriptor {}

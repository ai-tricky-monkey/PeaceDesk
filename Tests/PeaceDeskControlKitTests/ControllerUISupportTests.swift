import AppKit
import CryptoKit
import PeaceDeskCore
import PeaceDeskLink
import Metal
import QuartzCore
import SwiftUI
import XCTest
@testable import PeaceDeskControlKit

/// 离屏看界面：窗口从不上屏、不激活应用、不抢焦点。
///
/// `cacheDisplay` 画不出系统的玻璃和材质，所以把整棵图层树交给 `CARenderer` 画进内存，和真实样子基本一致。
/// 前提是窗口用 `defer: true` 创建而且从没显示过：一旦有了窗口号，图层就归系统的窗口服务管，画出来是一片空白。
@MainActor final class Offscreen {
    let window: NSWindow

    init(_ window: NSWindow, dark: Bool = false) {
        Self.prepare()
        self.window = window
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        // SwiftUI 只听这两个通知，不问窗口。没有它们，默认按钮和强调色都画成灰的。
        window.becomeKey()
        window.becomeMain()
        settle()
    }

    /// 单独看一块 SwiftUI 界面。不给高度时按内容自己的高度来。
    convenience init(_ view: some View, width: CGFloat, height: CGFloat? = nil, dark: Bool = false) {
        Self.prepare()
        let host = NSHostingView(rootView: view.frame(width: width, height: height).background(Color(nsColor: .windowBackgroundColor)))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height ?? 100), styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.setContentSize(NSSize(width: width, height: height ?? host.fittingSize.height))
        self.init(window, dark: dark)
    }

    /// 让 SwiftUI 把改动画出来，也让排在主线程上的任务跑完。
    ///
    /// 只让主线程转几圈，不等时间：等 5 毫秒会被系统拖成 40 多毫秒，几百次加起来就很慢。每圈先排一个空任务，转完马上回来。
    func settle() {
        for _ in 0..<10 {
            window.layoutIfNeeded()
            DispatchQueue.main.async {}
            RunLoop.main.run(mode: .default, before: Date.now.addingTimeInterval(0.1))
        }
    }

    /// 每轮只问一次：条件里可能带着按键这类动作。
    @discardableResult func wait(upTo seconds: Double = 2, until condition: () -> Bool = { false }) -> Bool {
        let end = Date.now.addingTimeInterval(seconds)
        while Date.now < end {
            if condition() { return true }
            settle()
            RunLoop.main.run(mode: .default, before: Date.now.addingTimeInterval(0.01))
        }
        return false
    }

    // MARK: 读界面

    /// 界面上能读到的一样东西，和旁白读到的相同。
    struct Element {
        var role: String
        var label: String
        var value: String
        var help: String
        var isEnabled: Bool
        /// 窗口坐标，原点在左下角。
        var frame: NSRect
        var press: () -> Bool
    }

    /// 套在里面的承载视图会把同一样东西再报一遍，同一位置同样内容的只算一次。
    var elements: [Element] {
        var seen: Set<String> = []
        return (window.contentView.map { Self.elements(in: $0, window: window) } ?? []).filter { seen.insert("\($0.role)|\($0.label)|\($0.value)|\($0.frame)").inserted }
    }
    var texts: [String] { elements.flatMap { [$0.label, $0.value] }.filter { !$0.isEmpty } }
    var buttons: [Element] { elements.filter { ["AXButton", "AXMenuButton", "AXPopUpButton", "AXDisclosureTriangle", "AXLink"].contains($0.role) } }
    var buttonNames: [String] { buttons.map(\.label) }

    func says(_ text: String) -> Bool { texts.contains { $0.contains(text) } }

    func press(_ name: String, file: StaticString = #filePath, line: UInt = #line) {
        // 画英文界面时，按钮上写的是译文。平时没有译文，查到的还是原来的名字。
        let shown = Bundle.main.localizedString(forKey: name, value: nil, table: nil)
        guard let button = buttons.first(where: { $0.label == shown }) else {
            return XCTFail("没有「\(name)」按钮，只有 \(buttonNames)", file: file, line: line)
        }
        guard button.isEnabled else { return XCTFail("「\(name)」点不了", file: file, line: line) }
        _ = button.press()
        settle()
    }

    /// SwiftUI 底下的系统控件，例如列表用的 `NSTableView`。
    func find<View: NSView>(_ type: View.Type) -> View? {
        func look(in view: NSView) -> View? { view as? View ?? view.subviews.lazy.compactMap(look).first }
        return window.contentView.flatMap(look)
    }

    private static func elements(in view: NSView, window: NSWindow) -> [Element] {
        nodes(of: view).flatMap { elements(in: $0, window: window) } + view.subviews.filter { !$0.isHiddenOrHasHiddenAncestor }.flatMap { subview -> [Element] in
            let own: [Element] = subview is NSTextField || subview is NSTextView || subview is NSButton ? [element(subview, window: window)] : []
            return own + elements(in: subview, window: window)
        }
    }

    private static func elements(in node: NSObject, window: NSWindow) -> [Element] { [element(node, window: window)] + nodes(of: node).flatMap { elements(in: $0, window: window) } }

    /// SwiftUI 自己画的东西。套在里面的系统控件从视图树里找，免得数两遍。
    private static func nodes(of owner: NSObject) -> [NSObject] {
        (text(owner, "accessibilityChildren") as? [Any] ?? []).compactMap { $0 as? NSObject }.filter { !($0 is NSView) && !($0 is NSCell) }
    }

    private static func element(_ object: NSObject, window: NSWindow) -> Element {
        let label = text(object, "accessibilityLabel") as? String ?? "", title = text(object, "accessibilityTitle") as? String ?? ""
        return Element(role: text(object, "accessibilityRole") as? String ?? "", label: label.isEmpty ? title : label,
                       value: text(object, "accessibilityValue").map { "\($0)" } ?? "", help: text(object, "accessibilityHelp") as? String ?? "",
                       isEnabled: flag(object, "isAccessibilityEnabled"), frame: window.convertFromScreen(frame(object)), press: { flag(object, "accessibilityPerformPress") })
    }

    // SwiftUI 的辅助功能节点没有公开类型，只能按名字调用。
    private static func text(_ object: NSObject, _ name: String) -> Any? {
        let selector = NSSelectorFromString(name)
        return object.responds(to: selector) ? object.perform(selector)?.takeUnretainedValue() : nil
    }

    private static func flag(_ object: NSObject, _ name: String) -> Bool {
        let selector = NSSelectorFromString(name)
        guard object.responds(to: selector) else { return false }
        return unsafeBitCast(object.method(for: selector), to: (@convention(c) (NSObject, Selector) -> Bool).self)(object, selector)
    }

    private static func frame(_ object: NSObject) -> NSRect {
        let selector = NSSelectorFromString("accessibilityFrame")
        guard object.responds(to: selector) else { return .zero }
        return unsafeBitCast(object.method(for: selector), to: (@convention(c) (NSObject, Selector) -> NSRect).self)(object, selector)
    }

    // MARK: 画出来

    /// 设了才截图，平时跑测试不留文件。
    static let shotsFolder = ProcessInfo.processInfo.environment["PEACEDESK_SHOTS"]

    func save(_ name: String) {
        guard let folder = Self.shotsFolder else { return }
        wait(upTo: 0.25)
        guard let picture = render(), let png = NSBitmapImageRep(cgImage: picture).representation(using: .png, properties: [:]) else { return XCTFail("画不出 \(name)") }
        do { try png.write(to: URL(fileURLWithPath: folder).appendingPathComponent("\(name).png")) } catch { XCTFail("存不了 \(name)：\(error)") }
    }

    func render() -> CGImage? {
        guard let layer = window.contentView?.superview?.layer, let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let scale = 2.0, width = Int(layer.bounds.width * scale), height = Int(layer.bounds.height * scale)
        let shape = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        shape.usage = [.renderTarget, .shaderRead]
        shape.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: shape) else { return nil }
        let renderer = CARenderer(mtlTexture: texture, options: [kCARendererMetalCommandQueue: queue, kCARendererColorSpace: space])
        let before = (layer.anchorPoint, layer.position, layer.transform)
        func place(_ anchor: CGPoint, _ position: CGPoint, _ transform: CATransform3D) {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            (layer.anchorPoint, layer.position, layer.transform) = (anchor, position, transform)
            CATransaction.commit()
        }
        // 纹理的原点在左上角，图层的在左下角。
        place(.zero, CGPoint(x: 0, y: height), CATransform3DMakeScale(scale, -scale, 1))
        renderer.layer = layer
        renderer.bounds = CGRect(x: 0, y: 0, width: width, height: height)
        // 交给它之后不提交一次，画出来是空白。
        CATransaction.flush()
        renderer.beginFrame(atTime: CACurrentMediaTime(), timeStamp: nil)
        renderer.addUpdate(renderer.bounds)
        renderer.render()
        renderer.endFrame()
        renderer.layer = nil
        place(before.0, before.1, before.2)
        let finished = queue.makeCommandBuffer()
        finished?.commit()
        finished?.waitUntilCompleted()
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        texture.getBytes(&bytes, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        return bytes.withUnsafeMutableBytes {
            CGContext(data: $0.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)?.makeImage()
        }
    }

    // MARK: 准备

    static func prepare() { _ = isPrepared }

    private static let isPrepared: Bool = {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        // SwiftUI 只在有旁白一类的工具时才建辅助功能树。只影响本进程。
        _ = app.perform(NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: true as NSNumber, with: "AXEnhancedUserInterface")
        // 保险：就算哪段代码想把窗口显示出来，也不让它上屏。
        replace("_shouldReallyOrderWindow", with: false)
        // 当成最前面的窗口来画，否则红绿灯和主按钮都是灰的。
        for name in ["isKeyWindow", "isMainWindow", "_hasActiveAppearance", "_hasKeyAppearance", "_hasMainAppearance"] { replace(name, with: true) }
        // 当成露在外面，否则画面视图不会画。
        let visible: @convention(block) (AnyObject) -> UInt = { _ in NSWindow.OcclusionState.visible.rawValue }
        if let state = class_getInstanceMethod(NSWindow.self, #selector(getter: NSWindow.occlusionState)) { method_setImplementation(state, imp_implementationWithBlock(visible)) }
        // 窗口一动，系统就把位置写进偏好设置。测试不能在这台 Mac 上留东西。
        let forget: @convention(block) (AnyObject, NSString) -> Void = { _, _ in }
        if let save = class_getInstanceMethod(NSWindow.self, #selector(NSWindow.saveFrame(usingName:))) { method_setImplementation(save, imp_implementationWithBlock(forget)) }
        // 没人接的按键，系统会响一声提示音。测试在按钮能用之前一直按回车，一秒能响一百多声。
        let stayQuiet: @convention(block) (AnyObject, Selector) -> Void = { _, _ in }
        if let beep = class_getInstanceMethod(NSResponder.self, #selector(NSResponder.noResponder(for:))) { method_setImplementation(beep, imp_implementationWithBlock(stayQuiet)) }
        RemoteTips.rules = .inMemory()
        return true
    }()

    private static func replace(_ name: String, with value: Bool) {
        guard let method = class_getInstanceMethod(NSWindow.self, NSSelectorFromString(name)) else { return XCTFail("系统里没有 \(name) 了") }
        let body: @convention(block) (AnyObject) -> Bool = { _ in value }
        method_setImplementation(method, imp_implementationWithBlock(body))
    }
}

extension OperatingSystemVersion {
    static func macOS(_ major: Int, _ minor: Int) -> Self { Self(majorVersion: major, minorVersion: minor, patchVersion: 0) }
}

extension XCTestCase {
    /// 有键盘焦点的那块屏幕上的一个位置。记在别的屏幕上的窗口，系统会挪到这一块来开，接了两块屏幕时测不准。
    @MainActor func placeOnMainScreen(width: CGFloat, height: CGFloat) -> NSRect {
        let corner = NSScreen.main?.visibleFrame.origin ?? .zero
        return NSRect(x: corner.x + 40, y: corner.y + 60, width: width, height: height)
    }

    /// 代替系统记住窗口现在的位置。放在只有本进程看得到的那一层，不写进偏好设置，测完还原。
    /// - Parameter name: 照这个名字记，不给就用窗口自己的。
    @MainActor func rememberPlace(of window: NSWindow, as name: String? = nil) {
        let settings = UserDefaults.standard, before = settings.volatileDomain(forName: UserDefaults.registrationDomain)
        settings.register(defaults: ["NSWindow Frame \(name ?? window.frameAutosaveName)": window.frameDescriptor])
        addTeardownBlock { UserDefaults.standard.setVolatileDomain(before, forName: UserDefaults.registrationDomain) }
    }
}

/// 装作正缩在程序坞里的窗口。只记下要它做什么，不会真的显示出来。
final class DockedWindow: NSWindow {
    private(set) var asked: [String] = []

    init() { super.init(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled, .miniaturizable], backing: .buffered, defer: true) }

    override var isMiniaturized: Bool { true }
    override func deminiaturize(_ sender: Any?) { asked.append("从程序坞出来") }
    override func makeKeyAndOrderFront(_ sender: Any?) { asked.append("到最前面") }
    override func orderFront(_ sender: Any?) { asked.append("到前面") }
}

// MARK: 脱敏的假数据

extension DeviceID {
    static func sample(_ seed: UInt8) -> DeviceID {
        // 编号只能从证书算出来，测试里借解码造一个。
        try! JSONDecoder().decode(DeviceID.self, from: JSONEncoder().encode(Data(SHA256.hash(data: [seed]))))
    }
}

extension SavedHost {
    static func sample(_ seed: UInt8, _ name: String, addresses: [String] = [], lastAddress: String? = nil, minutesAgo: Double? = nil) -> SavedHost {
        SavedHost(peer: PairedPeer(id: .sample(seed), name: name, certificate: Data(), pairedAt: .now), addresses: addresses, lastAddress: lastAddress,
                  lastConnectedAt: minutesAgo.map { .now.addingTimeInterval(-60 * $0) })
    }
}

/// 记下界面要求做的事。
@MainActor final class Recorder<Action: Equatable> {
    private(set) var actions: [Action] = []
    func record(_ action: Action) { actions.append(action) }
    func take() -> [Action] {
        defer { actions = [] }
        return actions
    }
}

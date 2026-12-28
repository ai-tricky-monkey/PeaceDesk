import AppKit
import PeaceDeskCore
import PeaceDeskLink
import SwiftUI
import XCTest
@testable import PeaceDeskHostKit

/// 不上屏的窗口里放一页界面：按辅助功能的方式读文字、点按钮，也能存成图片。
@MainActor final class OffscreenPage {
    /// 界面按「当前正在用的窗口」来画，否则按钮和开关全是灰的。
    private final class Window: NSWindow {
        override var isKeyWindow: Bool { true }
        override var isMainWindow: Bool { true }
        @objc var hasKeyAppearance: Bool { true }
        @objc var hasMainAppearance: Bool { true }
        @objc var _hasActiveAppearance: Bool { true }
    }

    struct Missing: Error, CustomStringConvertible {
        let description: String
    }

    let window: NSWindow
    private var content: NSView { window.contentView! }
    /// 不转运行循环，界面就不会变，用不着每读一句都从头找一遍。
    private var found: [NSObject]?

    convenience init(_ view: some View, size: CGSize = CGSize(width: 580, height: 620)) {
        self.init {
            $0.contentViewController = NSHostingController(rootView: view)
            $0.setContentSize(size)
        }
    }

    init(isDark: Bool = false, fill: (NSWindow) -> Void) {
        // 没有它，SwiftUI 不会生成辅助功能的内容。只影响本进程。
        NSApplication.shared.perform(NSSelectorFromString("setAccessibilityEnhancedUserInterface:"), with: true)
        window = Window(contentRect: .zero, styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        fill(window)
        settle()
    }

    init(existing window: NSWindow) { self.window = window }

    func settle(for time: TimeInterval = 0.03) {
        content.layoutSubtreeIfNeeded()
        let end = Date.now.addingTimeInterval(time)
        repeat { RunLoop.main.run(mode: .default, before: Date.now.addingTimeInterval(0.01)) } while Date.now < end
        found = nil
    }

    /// 等到要的结果出现为止，一出现就停。机器忙的时候，按固定时间等会等不到。
    func settle(until isDone: () throws -> Bool) rethrows {
        let end = Date.now.addingTimeInterval(5)
        while try !isDone(), Date.now < end {
            RunLoop.main.run(mode: .default, before: .now)
            found = nil
        }
    }

    // MARK: 读和点

    /// 从上到下的所有文字，按钮和开关的名字也算。
    var texts: [String] {
        elements.flatMap { [$0.read("accessibilityLabel"), $0.read("accessibilityValue")] }.compactMap { $0 as? String }.filter { !$0.isEmpty }
    }

    var buttons: [String] { elements.filter(\.isPressable).compactMap { $0.read("accessibilityLabel") as? String } }

    func shows(_ text: String) -> Bool { texts.contains { $0.contains(text) } }

    /// 那句话或那个按钮在窗口里的位置，原点在左下角。
    func frame(of text: String) throws -> NSRect {
        guard let element = elements.first(where: { element in ["accessibilityLabel", "accessibilityValue"].contains { element.read($0) as? String == text } }),
              let frame = element.read("accessibilityFrame") as? NSValue else { throw Missing(description: "没有「\(text)」，只有：\(texts)") }
        return window.convertFromScreen(frame.rectValue)
    }

    func isEnabled(_ button: String) throws -> Bool { try find(button).read("isAccessibilityEnabled") as? Bool ?? false }

    func press(_ button: String) throws {
        _ = (try find(button) as AnyObject).accessibilityPerformPress?()
        settle()
    }

    /// 点开关。开关的名字在旁边的文字里，不在它自己身上。
    func toggle(_ index: Int = 0) throws {
        _ = (try checkBox(index) as AnyObject).accessibilityPerformPress?()
        settle()
    }

    func isOn(_ index: Int) throws -> Bool { (try checkBox(index).read("accessibilityValue") as? NSNumber)?.boolValue ?? false }

    /// 只在窗口内部找对应的按钮，不向系统投递按键。
    @discardableResult func type(_ key: KeyEquivalent) -> Bool {
        let text = String(key.character)
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                     characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: key == .return ? 36 : 53)!
        defer { settle() }
        return content.performKeyEquivalent(with: event)
    }

    /// SwiftUI 背后真正在用的那个视图。
    func first<V: NSView>(_ type: V.Type) throws -> V {
        func find(_ view: NSView) -> V? { view as? V ?? view.subviews.lazy.compactMap(find).first }
        guard let view = find(content) else { throw Missing(description: "没有 \(type)") }
        return view
    }

    // MARK: 存成图片

    /// 整个窗口的样子，含标题栏，不含窗口阴影。
    func image() -> NSBitmapImageRep {
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didBecomeMainNotification] { NotificationCenter.default.post(name: name, object: window) }
        settle(for: 0.4)
        let frame = content.superview!
        flatten(frame)
        window.effectiveAppearance.performAsCurrentDrawingAppearance { bakeVibrancy(frame.layer!) }
        settle(for: 0.05)
        let image = frame.bitmapImageRepForCachingDisplay(in: frame.bounds)!
        frame.cacheDisplay(in: frame.bounds, to: image)
        return image
    }

    /// 材质和玻璃要靠窗口服务器合成，不上屏就是空的，还会把下面的内容一起盖掉。换成它们在普通桌面上大致的颜色。
    private func flatten(_ view: NSView) {
        let name = view.className
        if name.hasSuffix("PortalView") && !name.hasSuffix("LiftPortalView") || ["Backdrop", "NSScrollPocket", "PocketBlur", "ShadowView", "BlurryAlleyway"].contains(where: name.contains) {
            view.isHidden = true
            return
        }
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            if view is NSVisualEffectView {
                view.isHidden = true
                view.superview?.wantsLayer = true
                view.superview?.layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
            } else if view is NSGlassEffectView || name == "NSGlassView" {
                view.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
                view.layer?.cornerRadius = 18
                view.layer?.borderWidth = 0.5
                view.layer?.borderColor = NSColor.separatorColor.cgColor
                for child in view.subviews where child.className.contains("CoreHostingView") { child.isHidden = true }
            }
        }
        if !view.isHidden { view.subviews.forEach(flatten) }
    }

    /// 玻璃上的文字靠滤镜按背景变色，离屏绘制不认滤镜。用同一个矩阵按窗口底色先算好。
    private func bakeVibrancy(_ layer: CALayer) {
        layer.sublayers?.forEach(bakeVibrancy)
        guard layer.contents != nil, let filter = layer.filters?.first(where: { "\($0)" == "vibrantColorMatrix" }) as? NSObject,
              let value = filter.value(forKey: "inputColorMatrix") as? NSValue else { return }
        var matrix = [Float](repeating: 0, count: 20)
        matrix.withUnsafeMutableBytes { value.getValue($0.baseAddress!, size: $0.count) }
        let base = NSColor.windowBackgroundColor.usingColorSpace(.sRGB)!, backdrop = [base.redComponent, base.greenComponent, base.blueComponent]
        let color = (0..<3).map { row -> CGFloat in
            let weights = matrix[row * 5 ..< row * 5 + 3].map { CGFloat($0) }
            return zip(weights, backdrop).reduce(CGFloat(matrix[row * 5 + 4])) { $0 + $1.0 * $1.1 }
        }
        let scale: CGFloat = 2, size = layer.bounds.size
        guard let context = CGContext(data: nil, width: Int(size.width * scale), height: Int(size.height * scale), bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        context.scaleBy(x: scale, y: scale)
        if layer.contentsAreFlipped() {
            context.translateBy(x: 0, y: size.height)
            context.scaleBy(x: 1, y: -1)
        }
        layer.filters = nil
        layer.render(in: context)
        context.setBlendMode(.sourceIn)
        context.setFillColor(CGColor(srgbRed: color[0], green: color[1], blue: color[2], alpha: CGFloat(matrix[18])))
        context.fill(CGRect(origin: .zero, size: size))
        layer.contents = context.makeImage()
        layer.contentsScale = scale
        // 单色图标的图层只取透明度、颜色另算，换成算好的图以后要照原样画。
        if layer.responds(to: NSSelectorFromString("contentsSwizzle")) { layer.setValue("RGBA", forKey: "contentsSwizzle") }
    }

    private var elements: [NSObject] {
        if let found { return found }
        var all: [NSObject] = []
        func visit(_ element: NSObject) {
            all.append(element)
            for child in element.read("accessibilityChildren") as? [NSObject] ?? [] { visit(child) }
        }
        visit(content)
        found = all
        return all
    }

    private func checkBox(_ index: Int) throws -> NSObject {
        let boxes = elements.filter { $0.role == .checkBox }
        guard boxes.indices.contains(index) else { throw Missing(description: "没有第 \(index) 个开关") }
        return boxes[index]
    }

    private func find(_ button: String) throws -> NSObject {
        // 画英文界面时，按钮上写的是译文。平时没有译文，查到的还是原来的名字。
        let name = Bundle.main.localizedString(forKey: button, value: nil, table: nil)
        guard let element = elements.first(where: { $0.isPressable && $0.read("accessibilityLabel") as? String == name }) else {
            throw Missing(description: "没有「\(button)」按钮，只有：\(buttons.joined(separator: "、"))")
        }
        return element
    }
}

private extension NSObject {
    func read(_ key: String) -> Any? { responds(to: NSSelectorFromString(key)) ? value(forKey: key) : nil }
    var role: NSAccessibility.Role? { (read("accessibilityRole") as? String).map(NSAccessibility.Role.init(rawValue:)) }
    /// 画成链接的按钮，角色也是链接。
    var isPressable: Bool { role == .button || role == .link }
}

/// 脱敏的假数据。检查结果由真的代码写出来，截图里不会有应用不会说的话。
@MainActor enum Sample {
    static let now = Date(timeIntervalSince1970: 1_798_266_000)
    /// 界面是英文时，图里用得到的名字也用英文的。平时的 xctest 旁边没有译文，用的还是原来的。
    static let isEnglish = Bundle.main.path(forResource: "en", ofType: "lproj") != nil
    static let laptop = PairedDevice(id: id(1), name: isEnglish ? "Travel MacBook Pro" : "随身的 MacBook Pro", pairedAt: now.addingTimeInterval(-6 * 86_400), lastConnectedAt: now.addingTimeInterval(-720), hasTerminalKey: true)
    static let air = PairedDevice(id: id(2), name: "客厅的 MacBook Air", pairedAt: now.addingTimeInterval(-40 * 86_400))
    static let long = PairedDevice(id: id(3), name: "会议室里那台名字特别特别长、怎么也显示不完的 MacBook Air 13 英寸", pairedAt: now.addingTimeInterval(-400 * 86_400),
                                   lastConnectedAt: now.addingTimeInterval(-90 * 86_400))

    /// 一台都设好了的台式机。
    static let desk = HostSurroundings(power: .init(isOnAC: true, batteryPercent: nil))
    /// 只靠自己那块屏的笔记本。
    static let openLaptop = HostSurroundings(power: .init(isOnAC: true, batteryPercent: 100), isLidClosed: false)

    static func checks(_ surroundings: HostSurroundings = desk, privateNetworkAddresses: [String] = ["100.64.0.10"], launchAgent: HostLaunchAgent.Status = .loaded, hasTerminalKey: Bool = true, _ change: (inout HostFacts) -> Void = { _ in }) -> [HostCheck] {
        var facts = HostFacts(idleSleepMinutesOnAC: 0, isFileVaultOn: true, isAutoLoginOn: false, isLockCallAvailable: true, remoteLogin: .keysOnly, isScreenSharingListening: true,
                              publicIPv6: [], system: "macOS 26.7.1（25G241），Mac16,10，Apple M4", freeDiskBytes: 312_000_000_000)
        change(&facts)
        return HostSelfCheck(facts: facts, surroundings: surroundings, privateNetworkAddresses: privateNetworkAddresses, launchAgent: launchAgent, startsAtLogin: true, hasTerminalKey: hasTerminalKey).items
    }

    /// 界面上不说的词，见 DESIGN.md 的用词表。
    static let unwantedWords = "请|抱歉|主控端|被控端|对方|客户端|设备|会话|接管|握手|编码|码率|关键帧|虚拟屏|隧道|端口|自检|探针|确定"
    /// 系统设置里的名字要照抄，里面碰巧有不说的词。
    static func ourOwnWords(_ text: String) -> String { ["「最近请求」", "「设备控制和数据访问」"].reduce(text) { $0.replacingOccurrences(of: $1, with: "") } }

    static func macOS(_ major: Int, _ minor: Int) -> OperatingSystemVersion { OperatingSystemVersion(majorVersion: major, minorVersion: minor, patchVersion: 0) }
    /// 授权的叫法和给法，一共就这三种系统。
    static let systems = [macOS(26, 7), macOS(27, 1), macOS(27, 3)]

    static func id(_ number: UInt8) -> DeviceID { try! JSONDecoder().decode(DeviceID.self, from: JSONEncoder().encode(Data(repeating: number, count: 32))) }

    static func controller(_ device: PairedDevice = laptop, minutes: Double = 12, now: Date = .now) -> ActiveController {
        ActiveController(name: device.name, address: "192.0.2.24", since: now.addingTimeInterval(-minutes * 60 - 5))
    }

    /// 照 host.log 的写法写，再由真的代码去认。
    /// - Parameter strangers: 今天凌晨换着地址来敲门的，有这么多个。
    static func history(_ name: String = laptop.name, from address: String = "100.64.0.24", strangers: Int = 0) -> ConnectionHistory {
        let today = Calendar(identifier: .gregorian).startOfDay(for: .now), lines: [(day: Double, hour: Double, rest: String)] = [
            (-24, 9.2, "开始控制 设备「\(name)」 来源「192.0.2.24」"), (-24, 11.9, "主控端断开 设备「\(name)」"),
            (-1, 20.1, "开始控制 设备「\(air.name)」 来源「192.0.2.31」"), (-1, 20.7, "主控端断开 设备「\(air.name)」"),
            (-1, 21.5, "取消配对 设备「\(air.name)」"), (-1, 21.6, "未通过认证的连接 来源「192.0.2.31」 次数 2"),
            (0, 8.5, "未通过认证的连接 来源「100.64.0.77」 次数 1"), (0, 9.04, "开始控制 设备「\(name)」 来源「\(address)」"), (0, 12.36, "连接中断 设备「\(name)」"),
            (0, 14.09, "开始控制 设备「\(name)」 来源「\(address)」")
        ]
        let knocks = (0..<strangers).map { (day: 0.0, hour: 2 + Double($0) / Double(strangers), rest: "未通过认证的连接 来源「2001:db8:1234:5678:9abc:def0:1234:\(String($0 + 4_096, radix: 16))」 次数 1") }
        return ConnectionHistory((lines + knocks).sorted { ($0.day, $0.hour) < ($1.day, $1.hour) }.map { "\(today.addingTimeInterval($0.day * 86_400 + $0.hour * 3_600).formatted(.iso8601)) \($0.rest)" })
    }
}

/// 记下界面发出的动作。
@MainActor final class ActionLog {
    var actions: [HostAction] = []

    /// 一台装好、配对过、什么问题都没有的 Mac。
    func model(_ change: (HostModel) -> Void = { _ in }) -> HostModel {
        let model = HostModel(hostName: Sample.isEnglish ? "Study Mac mini" : "书房的 Mac mini") { [unowned self] in actions.append($0) }
        model.macModel = "Mac16,10"
        model.version = "0.9.1"
        model.addresses = ["192.0.2.10", "100.64.0.10"]
        model.devices = [Sample.laptop]
        model.isBlankWhenLocked = false
        model.checks = Sample.checks()
        change(model)
        return model
    }

    /// 刚放进「应用程序」，什么都还没有授权。
    func freshModel(_ change: (HostModel) -> Void = { _ in }) -> HostModel {
        model {
            $0.isFirstSetup = true
            $0.devices = []
            $0.problems = [.screenRecordingDenied, .accessibilityDenied]
            change($0)
        }
    }
}

/// 把每个状态画成图片给人看。平时跳过；要看时：`PEACEDESK_SHOTS=<目录> swift test --filter HostUIScreenshotTests`。
@MainActor final class HostUIScreenshotTests: XCTestCase {
    /// 比它还小的，窗口自己会拉回来。
    private static let smallest = CGSize(width: HostWindowView.initialSize.width, height: HostWindowView.minimumHeight)
    private let log = ActionLog()
    private var folder: URL!

    override func setUp() async throws {
        guard let path = ProcessInfo.processInfo.environment["PEACEDESK_SHOTS"] else { throw XCTSkip("没有设 PEACEDESK_SHOTS") }
        folder = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    private func save(_ image: NSBitmapImageRep, _ name: String) throws {
        // 转成 sRGB：不然图里带着这台 Mac 显示器的描述文件，连序列号都在里面。
        try XCTUnwrap(image.converting(to: .sRGB, renderingIntent: .default)?.representation(using: .png, properties: [:])).write(to: folder.appendingPathComponent("\(name).png"))
    }

    /// 真窗口的样子，浅色和深色各一张。`then` 是窗口出来以后再做的事。
    private func shoot(_ name: String, _ page: HostPage = .home, size: CGSize = HostWindowView.initialSize, after time: TimeInterval = 0, _ change: (HostModel) -> Void = { _ in },
                       then: (HostModel, OffscreenPage) throws -> Void = { _, _ in }) throws {
        try shoot(name, page, size, after: time, { log.model(change) }, then)
    }

    private func shootSetup(_ name: String, size: CGSize = HostWindowView.initialSize, _ change: (HostModel) -> Void, then: (HostModel, OffscreenPage) throws -> Void = { _, _ in }) throws {
        try shoot(name, .home, size, after: 0, { log.freshModel(change) }, then)
    }

    private func shoot(_ name: String, _ page: HostPage, _ size: CGSize, after time: TimeInterval, _ makeModel: () -> HostModel, _ then: (HostModel, OffscreenPage) throws -> Void) throws {
        for isDark in [false, true] {
            let model = makeModel(), controller = HostWindowController(model: model)
            controller.state.page = page
            let window = OffscreenPage(isDark: isDark, fill: controller.fill)
            window.window.setContentSize(size)
            window.settle()
            try then(model, window)
            window.settle(for: time)
            try save(window.image(), "\(name)-\(isDark ? "dark" : "light")")
        }
    }

    func testHome() throws {
        try shoot("home-ready")
        try shoot("home-smallest", size: Self.smallest)
        try shoot("home-controlled") { $0.controller = Sample.controller() }
        try shoot("home-limited") { $0.checks = Sample.checks(Sample.openLaptop); $0.macModel = "Mac16,5" }
        try shoot("home-stopped") { $0.isAccepting = false }
        try shoot("home-unpaired") { $0.devices = [] }
        try shoot("home-offline") { $0.addresses = [] }
        try shoot("home-not-listening") { $0.listeningFailure = "Address already in use" }
        try shoot("home-switches-off") { ($0.startsAtLogin, $0.locksWhenDisconnected) = (false, false) }
        try shoot("home-unknown-model") { $0.macModel = nil }
        try shoot("home-untried-lock") { $0.isBlankWhenLocked = nil }
        try shoot("home-untried-lock-controlled") { ($0.isBlankWhenLocked, $0.controller) = (nil, Sample.controller()) }
    }

    func testHomeWithLongNames() throws {
        try shoot("home-long-names") {
            $0.hostName = "二楼书房里那台名字特别特别长、怎么也显示不完的 Mac mini"
            $0.devices = [Sample.laptop, Sample.air, Sample.long]
            $0.controller = Sample.controller(Sample.long, minutes: 1_600)
        }
    }

    func testHomeWithProblems() throws {
        try shoot("home-denied") { $0.problems = [.screenRecordingDenied, .localNetworkDenied, .accessibilityDenied] }
        try shoot("home-denied-27.3") { ($0.problems, $0.systemVersion) = ([.accessibilityDenied], Sample.macOS(27, 3)) }
        try shoot("home-chosen-apps") { ($0.problems, $0.systemVersion, $0.controlsOnlyChosenApps) = ([.accessibilityDenied], Sample.macOS(27, 3), true) }
        let tall = CGSize(width: HostWindowView.initialSize.width, height: 1_500)
        try shoot("home-many-issues", size: tall) {
            $0.problems = [.noDisplay, .soundFailed]
            var surroundings = Sample.openLaptop
            surroundings.power = .init(isOnAC: false, batteryPercent: 40)
            surroundings.otherRemoteApps = ["ToDesk", "向日葵"]
            $0.checks = [.blankWhenLocked()] + Sample.checks(surroundings, launchAgent: .notLoaded) {
                ($0.isScreenSharingListening, $0.idleSleepMinutesOnAC, $0.remoteLogin, $0.freeDiskBytes) = (false, 10, .acceptsPassword, 3_000_000_000)
            }
            $0.isBlankWhenLocked = true
        }
        // 刚装好的样子：不急的有几件，锁屏也还没试过。
        try shoot("home-worth-doing", size: CGSize(width: HostWindowView.initialSize.width, height: 700)) {
            $0.isBlankWhenLocked = nil
            $0.checks = Self.freshMac
        }
    }

    /// 装好以后什么系统设置都还没碰过。
    private static var freshMac: [HostCheck] {
        Sample.checks(privateNetworkAddresses: []) { ($0.isScreenSharingListening, $0.idleSleepMinutesOnAC, $0.remoteLogin) = (false, 10, .off) }
    }

    func testMoving() throws {
        try shoot("move-first") { $0.installation = .notInApplications }
        try shoot("move-replace") { ($0.installation, $0.move.installedVersion, $0.move.interruptsControl) = (.notInApplications, "1.1", true) }
        try shoot("move-moving") { ($0.installation, $0.move.progress) = (.notInApplications, .moving) }
        try shoot("move-failed") {
            ($0.installation, $0.move.installedVersion) = (.notInApplications, "1.1")
            $0.move.progress = .failed(reason: "系统不让 PeaceDeskHost 换掉「应用程序」里的旧版。到「系统设置 → 隐私与安全性 → App 管理」里允许它，再试一次。")
        }
    }

    func testSetup() throws {
        let askForHelp = { (_: HostModel, page: OffscreenPage) in
            try page.press("去打开")
            try page.press("没看到？")
        }
        try shootSetup("setup-1-recording") { _ in }
        try shootSetup("setup-1-recording-hint", { _ in }, then: askForHelp)
        try shootSetup("setup-1-first-picture") { ($0.problems, $0.pictureTrial) = ([.accessibilityDenied], .trying) }
        try shootSetup("setup-1-no-picture") { ($0.problems, $0.pictureTrial) = ([.accessibilityDenied], .failed) }
        for version in Sample.systems {
            try shootSetup("setup-2-accessibility-\(version.majorVersion).\(version.minorVersion)") { ($0.problems, $0.pictureTrial, $0.systemVersion) = ([.accessibilityDenied], .succeeded, version) }
        }
        let newest = { (model: HostModel) in (model.problems, model.pictureTrial, model.systemVersion) = ([.accessibilityDenied], .succeeded, Sample.macOS(27, 3)) }
        try shootSetup("setup-2-accessibility-27.3-hint", newest, then: askForHelp)
        try shootSetup("setup-2-accessibility-27.3-smallest", size: Self.smallest, newest)
        try shootSetup("setup-2-accessibility-27.3-chosen-apps") {
            newest($0)
            $0.controlsOnlyChosenApps = true
        }
        try shootSetup("setup-3-local-network") { ($0.problems, $0.pictureTrial) = ([], .succeeded) }
        try shootSetup("setup-3-refused") { ($0.problems, $0.pictureTrial, $0.isLocalNetworkAllowed) = ([], .succeeded, false) }
        try shootSetup("setup-3-offline") { ($0.problems, $0.pictureTrial, $0.addresses) = ([], .succeeded, []) }
        try shootSetup("setup-4-folders") { ($0.problems, $0.pictureTrial, $0.isLocalNetworkAllowed) = ([], .succeeded, true) }
        try shootSetup("setup-4-asking") { ($0.problems, $0.pictureTrial, $0.isLocalNetworkAllowed, $0.folderAccess) = ([], .succeeded, true, .asking) }
        try shootSetup("setup-5-login") { ($0.problems, $0.pictureTrial, $0.isLocalNetworkAllowed, $0.folderAccess, $0.installation) = ([], .succeeded, true, .asked, .notStartedAtLogin) }
        let last = { (model: HostModel) in (model.problems, model.pictureTrial, model.isLocalNetworkAllowed, model.folderAccess) = ([], .succeeded, true, .asked) }
        try shootSetup("setup-6-pairing", last)
        try shootSetup("setup-6-smallest", size: Self.smallest, last)
    }

    func testPairing() throws {
        let comparing = HostPairing.comparing(code: "481926", deviceName: Sample.laptop.name), waiting = { HostPairing.waiting(until: .now.addingTimeInterval(102)) }
        try shoot("pairing-waiting", .pairing) { $0.pairing = waiting() }
        try shoot("pairing-addresses", .pairing) { $0.pairing = waiting() } then: { _, page in try page.press("列表里没有？") }
        try shoot("pairing-stopped", .pairing) { ($0.pairing, $0.isAccepting) = (waiting(), false) }
        try shoot("pairing-smallest", .pairing, size: Self.smallest) { $0.pairing = waiting() }
        try shoot("pairing-waiting-long-name", .pairing, size: Self.smallest) { ($0.pairing, $0.hostName) = (waiting(), "二楼书房里那台名字特别特别长、怎么也显示不完的 Mac mini") }
        try shoot("pairing-comparing", .pairing, after: PairingPage.readingTime) { $0.pairing = comparing }
        try shoot("pairing-long-name", .pairing, after: PairingPage.readingTime) { $0.pairing = .comparing(code: "481926", deviceName: Sample.long.name) }
        try shoot("pairing-other", .pairing) { $0.pairing = comparing } then: { model, _ in model.pairing = .waitingForOther(deviceName: Sample.laptop.name) }
        try shoot("pairing-paired", .pairing) { $0.pairing = .paired(deviceName: Sample.laptop.name) }
        try shoot("pairing-paired-stopped", .pairing) { ($0.pairing, $0.isAccepting) = (.paired(deviceName: Sample.laptop.name), false) }
        try shoot("pairing-paired-long-name", .pairing) { $0.pairing = .paired(deviceName: Sample.long.name) }
        try shoot("pairing-nobody-came", .pairing) { $0.pairing = .nobodyCame }
        try shoot("pairing-failed", .pairing) { $0.pairing = .failed(reason: "数字不一致，没有配对。两边看到的数字要是真的不同，说明中间有别人，换个网络再配对。") }
    }

    func testDeparture() throws {
        try shoot("departure", .departure)
        try shoot("departure-laptop", .departure) { $0.checks = Sample.checks(Sample.openLaptop) { $0.publicIPv6 = ["2001:db8::10"] } }
        try shoot("departure-no-private-network", .departure) { $0.checks = Sample.checks(privateNetworkAddresses: []) }
        // README 用这张，第三段也要看得到头一条。英文的句子长，长出多少，窗口就放高多少。
        try shoot("departure-worth-doing", .departure) { $0.checks = Self.freshMac } then: { _, page in
            let bottom = try page.frame(of: Bundle.main.localizedString(forKey: "登录之前连不进来。", value: nil, table: nil)).minY, size = HostWindowView.initialSize
            page.window.setContentSize(CGSize(width: size.width, height: size.height + max(0, 16 - bottom).rounded(.up)))
        }
        try shoot("departure-worth-doing-whole", .departure, size: CGSize(width: HostWindowView.initialSize.width, height: 1_300)) {
            $0.checks = [HostCheck(title: "出门前打开一次，把录屏授权续上", status: .needsAttention, detail: "系统大约 12月30日 会再问一次。到时候没人点「允许」，从外面就看不到画面。", buttons: [HostButton("现在就试", .takePicture)])]
                + Sample.checks { ($0.isScreenSharingListening, $0.idleSleepMinutesOnAC, $0.remoteLogin, $0.isAutoLoginOn, $0.isFileVaultOn, $0.freeDiskBytes) = (false, 10, .acceptsPassword, true, false, 3_000_000_000) }
        }
        try shoot("departure-worth-doing-running", .departure) { $0.checks = Self.freshMac } then: { model, _ in model.probe = .running(step: "锁屏以后还能不能用", finished: []) }
        try shoot("departure-controlled", .departure) { $0.controller = Sample.controller() }
        let passed = [HostCheck(title: "录屏", status: .good, detail: "2560×1440，等了 310 毫秒就有了画面。"), HostCheck(title: "锁屏", status: .good, detail: "锁上了。"),
                      HostCheck(title: "熄屏后点亮", status: .unknown, detail: "屏幕没有熄灭，没有试成。")]
        try shoot("departure-running", .departure) { $0.probe = .running(step: "锁屏以后还能不能用", finished: passed) }
        try shoot("departure-stopping", .departure) { $0.probe = .running(step: "锁屏以后还能不能用", finished: passed) } then: { _, page in try page.press("停止") }
        try shoot("departure-passed", .departure) { $0.probe = .finished(passed.filter { $0.status == .good }) }
        try shoot("departure-unclear", .departure) { $0.probe = .finished(passed) }
        try shoot("departure-unfinished", .departure) { $0.probe = .finished([passed[0], HostCheck(title: HostProbe.unfinishedTitle, status: .unknown, detail: "停在「切换输入法」，这一步和后面的都没有结果。")]) }
        try shoot("departure-blank", .departure) { $0.probe = .finished(passed + [.blankWhenLocked(title: HostProbe.lockedPictureTitle, "看不到。")]) }
    }

    func testConnectionHistory() throws {
        try shoot("history", .connectionHistory) { ($0.connectionHistory, $0.controller) = (Sample.history(), Sample.controller()) }
        try shoot("history-empty", .connectionHistory) { $0.connectionHistory = ConnectionHistory([]) }
        try shoot("history-long-names", .connectionHistory, size: Self.smallest) { $0.connectionHistory = Sample.history(Sample.long.name, from: "2001:db8:1234:5678:9abc:def0:1234:5678") }
        try shoot("history-strangers", .connectionHistory, size: CGSize(width: Self.smallest.width, height: 1_100)) { $0.connectionHistory = Sample.history(strangers: 400) }
    }

    func testReportPreview() throws {
        for isDark in [false, true] {
            let model = log.model { $0.checks = Sample.checks(Sample.openLaptop) }, state = HostWindowState()
            state.reportText = { HostSelfCheck(items: model.checks).exportText(userName: "", fullName: "", home: "/Users/nobody") }
            let page = OffscreenPage(isDark: isDark) {
                $0.styleMask = []
                $0.contentViewController = NSHostingController(rootView: ReportPreview(model: model, state: state))
            }
            try save(page.image(), "report-preview-\(isDark ? "dark" : "light")")
        }
    }

    func testProblemReport() throws {
        let model = log.model(), state = HostWindowState()
        let mac = ReportedMac(version: "1.2", system: "macOS 26.7.1", model: "Mac16,10", chip: "Apple M4")
        state.problemReportText = { "这台 Mac：\(mac.described(running: "PeaceDeskHost"))\n「录屏与系统录音」授权：给了。\n「辅助功能」授权：给了。\n「本地网络」授权：给了。\n\n连接的快慢和断开的原因不在这里，要从另一台 Mac 的 PeaceDesk 里拷：「帮助 → 反馈问题…」。\n" }
        for isDark in [false, true] {
            let page = OffscreenPage(isDark: isDark) {
                $0.styleMask = []
                $0.contentViewController = NSHostingController(rootView: ProblemReportSheet(model: model, state: state))
            }
            try save(page.image(), "problem-report-\(isDark ? "dark" : "light")")
        }
    }

    func testAlerts() throws {
        for (name, question) in [("remove", Confirmation.removing(Sample.laptop)), ("stop", .closingTheDoor(action: String(localized: "停止接受连接"))), ("quit", .closingTheDoor(action: String(localized: "退出"))), ("clear-history", .clearingConnectionHistory), ("rehearse", .rehearsing)] {
            for isDark in [false, true] {
                let alert = question.alert
                alert.window.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
                alert.layout()
                try save(OffscreenPage(existing: alert.window).image(), "alert-\(name)-\(isDark ? "dark" : "light")")
            }
        }
    }

    /// 真实大小和放大四倍各一行，底色按菜单栏的深浅。
    func testStatusIcons() throws {
        let models = [log.model(), log.model { $0.controller = Sample.controller() }, log.model { $0.isAccepting = false }, log.model { $0.problems = [.noDisplay] }]
        for isDark in [false, true] {
            let size = NSSize(width: 440, height: 130)
            let image = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width) * 2, pixelsHigh: Int(size.height) * 2, bitsPerSample: 8, samplesPerPixel: 4,
                                                       hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            image.size = size
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: image)
            NSAppearance(named: isDark ? .darkAqua : .aqua)?.performAsCurrentDrawingAppearance {
                NSColor(white: isDark ? 0.16 : 0.93, alpha: 1).setFill()
                NSRect(origin: .zero, size: size).fill()
                for (index, model) in models.enumerated() {
                    let button = NSButton(), x = CGFloat(20 + index * 105)
                    HostStatusIcon.show(model, on: button)
                    let icon = button.image!, tinted = icon.isTemplate && isDark ? icon.tinted(.white) : icon
                    tinted.draw(in: NSRect(x: x, y: 100, width: icon.size.width, height: icon.size.height))
                    tinted.draw(in: NSRect(x: x, y: 14, width: icon.size.width * 4, height: icon.size.height * 4))
                }
            }
            NSGraphicsContext.current = nil
            try save(image, "status-icons-\(isDark ? "dark" : "light")")
        }
    }
}

private extension NSImage {
    /// 菜单栏对模板图做的事。
    func tinted(_ color: NSColor) -> NSImage {
        NSImage(size: size, flipped: false) { rect in
            self.draw(in: rect)
            color.set()
            rect.fill(using: .sourceIn)
            return true
        }
    }
}

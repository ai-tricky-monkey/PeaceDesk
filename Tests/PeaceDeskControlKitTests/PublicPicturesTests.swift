import AppKit
import PeaceDeskCore
import PeaceDeskLink
import PeaceDeskShare
import SwiftUI
import XCTest
@testable import PeaceDeskControlKit
@testable import PeaceDeskHostKit

/// README 和官网上的图，画面和数据全是编的。
///
/// 平时跳过；要重画时设 `PEACEDESK_SCENES=<装作远程画面的那几张图>` 和 `PEACEDESK_SHOTS=<存到哪>` 再跑。
@MainActor final class PublicPicturesTests: XCTestCase {
    /// 装作远程画面的一张图，等比放进窗口，四周是黑边。
    private final class Scene: NSView {
        private let image: NSImage

        init(_ image: NSImage) {
            self.image = image
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }
        override var acceptsFirstResponder: Bool { true }

        override func draw(_ dirtyRect: NSRect) {
            NSColor.black.setFill()
            bounds.fill()
            let whole = image.size, scale = min(bounds.width / whole.width, bounds.height / whole.height), size = NSSize(width: whole.width * scale, height: whole.height * scale)
            NSGraphicsContext.current?.imageInterpolation = .high
            image.draw(in: NSRect(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2, width: size.width, height: size.height))
        }
    }

    /// 放到一张图里的一个窗口或者一块屏。位置从左上角量，单位是点。
    private struct Piece {
        var image: CGImage
        var x: CGFloat, y: CGFloat, width: CGFloat
        var radius: CGFloat = 16
        var hasShadow = true
        /// 是一台显示器，不是窗口：外面有一圈边框，下面有底座。
        var isDisplay = false
        var height: CGFloat { width * CGFloat(image.height) / CGFloat(image.width) }
    }

    private var scenes = URL(filePath: "/")

    override func setUp() async throws {
        guard Offscreen.shotsFolder != nil, let folder = ProcessInfo.processInfo.environment["PEACEDESK_SCENES"] else { throw XCTSkip("没设 PEACEDESK_SCENES") }
        scenes = URL(filePath: folder, directoryHint: .isDirectory)
        Offscreen.prepare()
        _ = Self.windowsLookActive
    }

    // MARK: 图

    func testTheRemoteWindow() throws {
        for (name, dark) in [("hero-light", false), ("hero-dark", true)] {
            try save(name, [Piece(image: try remote(dark ? "main-dark" : "main-light", dark: dark), x: 0, y: 0, width: 1200, hasShadow: false)])
        }
    }

    func testFiles() throws {
        try saveFiles("files", dark: false)
        try saveFiles("files-dark", dark: true)
    }

    private func saveFiles(_ name: String, dark: Bool) throws {
        let window = try remote(dark ? "main-dark" : "main-light", content: NSSize(width: 1241, height: 600), dark: dark) { model in
            model.files.isShown = true
            (model.files.roots, model.files.path, model.files.parent) = (["/Users/demo", "/Volumes"], "/Users/demo/Documents", "/Users/demo")
            model.files.items = [("旅行照片", 0), ("合同", 0), ("季度报告.pdf", 4_812_000), ("录屏.mov", 1_284_000_000), ("会议纪要.docx", 88_000), ("设计稿.sketch", 64_300_000), ("清单.txt", 900)].enumerated().map { index, item in
                FilePanelModel.Item(id: "/Users/demo/Documents/" + item.0, name: Self.localized(item.0), isFolder: item.1 == 0, bytes: item.1, modifiedAt: Self.day(2 + index * 9, at: 9 + index, 24))
            }
            model.files.transfers = [
                .init(name: Self.localized("录屏.mov"), direction: .fromHost, doneBytes: 812_000_000, totalBytes: 1_284_000_000, state: .running(bytesPerSecond: 86_200_000), secondsLeft: 6),
                .init(name: Self.localized("报价单.xlsx"), direction: .toHost, doneBytes: 88_000, totalBytes: 88_000, state: .finished, savedIn: "/Users/demo/Downloads/PeaceDesk"),
            ]
        }
        try save(name, [Piece(image: window, x: 0, y: 0, width: 1241, hasShadow: false)])
    }

    /// 两块屏，各在一个窗口里。
    func testScreens() throws {
        let main = try remote("main-dark", width: 960, dark: true), model = makeSession(), controller = try extraWindow(model), window = controller.window!
        window.setContentSize(NSSize(width: 800, height: 450))
        let desktop = Scene(try scene("second-dark"))
        desktop.frame = controller.screen.screen.bounds
        controller.screen.screen.addSubview(desktop)
        controller.screen.screen.isControlling = true
        let second = try image(of: Offscreen(window, dark: true))
        controller.close()
        try save("screens", size: NSSize(width: 1280, height: 860), [Piece(image: main, x: 40, y: 30, width: 960), Piece(image: second, x: 440, y: 330, width: 800)])
    }

    /// 本机开着别的东西，小窗浮在右下角。
    func testMiniWindow() throws {
        // 小窗照头一次用时的大小画。别的测试会留下一个大小，用了它，画出来就一次一个样。
        var layout = RemoteWindowLayout.System()
        layout.miniPlace = { _ in nil }
        let model = makeSession(), controller = RemoteWindowController(model: model, screenView: Scene(try scene("main-dark")), noticeLifetime: { _ in .seconds(60) }, system: .init(layout: layout))
        model.displays = [DisplayInfo(id: 1, name: Self.localized("内建显示器"), width: 2560, height: 1600, refreshRate: 60, scale: 2, isMain: true, isVirtual: false, supportsHDR: false)]
        let screen = Offscreen(controller.window!)
        controller.perform(.toggleMini)
        screen.wait(upTo: 0.3)
        let mini = try image(of: screen), size = NSSize(width: 1100, height: 1100 * 9 / 16)
        controller.close()
        let desktop = try XCTUnwrap(try scene("second-light").cgImage(forProposedRect: nil, context: nil, hints: nil))
        try save("mini", size: size, [Piece(image: desktop, x: 0, y: 0, width: size.width, radius: 14, hasShadow: false), Piece(image: mini, x: size.width - 440 - 28, y: size.height - 304 - 30, width: 440, radius: 14)])
    }

    /// 本机的桌面上，单独放着那台 Mac 的一个应用。
    func testOneApp() throws {
        let controller = try extraWindow(makeSession(), named: "代码编辑器"), window = controller.window!, size = NSSize(width: 1100, height: 1100 * 9 / 16)
        window.setContentSize(NSSize(width: 760, height: (760 * 1400 / 2160.0).rounded()))
        let app = Scene(try scene("app"))
        app.frame = controller.screen.screen.bounds
        controller.screen.screen.addSubview(app)
        controller.screen.screen.isControlling = true
        let picture = try image(of: Offscreen(window))
        controller.close()
        let desktop = try XCTUnwrap(try scene("second-light").cgImage(forProposedRect: nil, context: nil, hints: nil))
        try save("app", size: size, [Piece(image: desktop, x: 0, y: 0, width: size.width, radius: 14, hasShadow: false), Piece(image: picture, x: 290, y: 44, width: 760)])
    }

    func testUnlocking() throws {
        let window = try remote("locked") { ($0.screen, $0.unlock.userName, $0.unlock.hasPassword) = (.locked, "demo", true) }
        try save("unlock", [Piece(image: window, x: 0, y: 0, width: 1200, hasShadow: false)])
    }

    /// 左边是那台 Mac 自己的屏幕，右边是这台 Mac 上的窗口。
    func testCoveringTheScreen() throws {
        let window = try remote("main-light", width: 900) { $0.screenCoverChanged(to: .on) }, black = NSView(frame: NSRect(x: 0, y: 0, width: 860, height: 540)), note = ScreenCoverNote()
        black.wantsLayer = true
        black.layer?.backgroundColor = .black
        black.addSubview(note)
        note.move(minute: 0)
        let holder = NSWindow(contentRect: black.frame, styleMask: .borderless, backing: .buffered, defer: true)
        holder.isReleasedWhenClosed = false
        holder.contentView = black
        // 黑屏上那句话有多长，窗口就让开多少：英文的比中文长。
        let x = max(660, (60 + note.frame.maxX * 800 / 860).rounded())
        try save("cover", size: NSSize(width: 1400, height: 840), [Piece(image: try image(of: Offscreen(holder)), x: 40, y: 40, width: 800, radius: 10, isDisplay: true), Piece(image: window, x: x, y: 236, width: 1370 - x)])
    }

    /// 连不上的时候说得出为什么。
    func testWhyItCannotBeReached() throws {
        let window = try remote(nil, width: 760) { ($0.phase, $0.hasPicture, $0.unreachableReason) = (.ended(.unreachable), false, .hostNotRunning) }
        try save("reach", [Piece(image: window, x: 0, y: 0, width: 760, hasShadow: false)])
    }

    func testPorts() throws {
        let web = PortMapping(port: 3_000, localPort: 3_000), api = PortMapping(port: 8_000, localPort: 8_000), nas = PortMapping(address: "nas.local", port: 443, localPort: 8_443)
        let model = PortsModel(hostName: Self.name)
        model.access = TerminalAccess(userName: "demo", hostKeys: [], isRemoteLoginOn: true, isKeyAuthorized: true, isForwardingAuthorized: true)
        (model.mappings, model.link) = ([web, api, nas, PortMapping(port: 5_432, localPort: 5_432, isOn: false)], .connected)
        model.answers = [web.id: .listening, api.id: .listening, nas.id: .listening]
        model.localPorts = [web.id: 3_000, api.id: 8_000, nas.id: 8_443]
        try saveBothLooks("ports") { PortsWindowController(model: model) }
    }

    /// 关掉窗口也不停的那种活，正跑到一半。
    func testTerminal() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "peacedesk-\(UUID().uuidString.prefix(8))"), agent: SSHAgent
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        agent = try SSHAgent(key: .temporary(), in: folder)
        defer {
            agent.stop()
            try? FileManager.default.removeItem(at: folder)
        }
        let controller = TerminalWindowController(host: terminalDevice(1), hostName: Self.name, agent: agent, sshPath: TerminalStandIn.path, pasteboard: NSPasteboard(name: .init("peacedesk-pictures")),
                                                  allowsClipboardWrite: { false }, openLink: { _ in }, makeShell: { _ in try terminalShell() })
        defer { controller.close() }
        let window = controller.window!, green = "\u{1b}[32m", blue = "\u{1b}[34m", dim = "\u{1b}[2m", plain = "\u{1b}[0m"
        window.setContentSize(NSSize(width: 760, height: 216))
        window.layoutIfNeeded()
        controller.connection.onStatus(.connected)
        controller.screen.feed(text: [
            "demo@mini \(blue)~/Projects/garden\(plain) % git pull", "Already up to date.", "demo@mini \(blue)~/Projects/garden\(plain) % ./render.sh --4k", "",
            "\(green)✓\(plain) Load footage       128 files", "\(green)✓\(plain) \(Self.localized("Grade colours"))      42 s", "\(green)✓\(plain) Render previews    1 m 08 s", "\(blue)●\(plain) Export in 4K",
            "", "  ████████████████████████░░░░░░░░░░░░░░░░  61%   \(dim)14 min left\(plain)", "",
        ].joined(separator: "\r\n"))
        let picture = try image(of: Offscreen(window, dark: true))
        try save("terminal", [Piece(image: picture, x: 0, y: 0, width: CGFloat(picture.width) / 2, hasShadow: false)])
    }

    func testMyMacs() throws {
        func host(_ seed: UInt8, _ name: String, _ macModel: String, lastConnectedAt date: Date) -> SavedHost {
            var host = SavedHost.sample(seed, Self.localized(name), addresses: ["100.64.0.\(10 + seed)"], lastAddress: "192.0.2.10", minutesAgo: Date.now.timeIntervalSince(date) / 60)
            host.macModel = macModel
            return host
        }
        let study = host(1, Self.name, "Mac16,10", lastConnectedAt: Self.day(0, at: 0, 5)), studio = host(2, "工作室的 Mac Studio", "Mac16,9", lastConnectedAt: Self.day(1, at: 18, 40)), air = host(3, "客厅的 MacBook Air", "Mac15,12", lastConnectedAt: Self.day(3, at: 21, 15))
        let model = ControllerModel()
        (model.hosts, model.nearby, model.reach) = ([study, studio, air], [NearbyHost(id: study.id, name: study.name)], [studio.id: .reachable, air.id: .silent])
        try saveBothLooks("home") { ControllerWindowController(model: model, privateNetworkAddresses: { ["100.64.0.5"] }) }
    }

    func testPairing() throws {
        let model = ControllerModel()
        model.pairing = .comparing(code: "482913", hostName: Self.name)
        try saveBothLooks("pairing", after: 1.2) { ControllerWindowController(model: model, privateNetworkAddresses: { ["100.64.0.5"] }) }
    }

    // MARK: 画

    private static let name = localized("书房的 Mac mini")

    /// 界面是英文时，编的名字也用英文的。平时的 xctest 旁边没有译文，用的还是原来的。
    private static func localized(_ name: String) -> String { Bundle.main.path(forResource: "en", ofType: "lproj") == nil ? name : english[name] ?? name }
    private static let english = [
        "书房的 Mac mini": "Study Mac mini", "工作室的 Mac Studio": "Workshop Mac Studio", "客厅的 MacBook Air": "Living Room MacBook Air",
        "内建显示器": "Built-in Display", "外接显示器": "External Display", "代码编辑器": "Code Editor",
        "旅行照片": "Travel Photos", "合同": "Contracts", "季度报告.pdf": "Quarterly Report.pdf", "录屏.mov": "Screen Recording.mov", "设计稿.sketch": "Design.sketch", "清单.txt": "Checklist.txt", "报价单.xlsx": "Quote.xlsx",
        "会议纪要.docx": "Meeting Notes.pages", // 系统是中文时，docx 的图标上写着「字」
        "Grade colours": "Grade colors ", // 少一个字母，补一个空格，后面那列才对得齐
    ]

    /// 同一个窗口，浅色存成 `name`，深色存成 `name-dark`。
    private func saveBothLooks(_ name: String, after seconds: TimeInterval = 0, _ open: () -> NSWindowController) throws {
        for (name, dark) in [(name, false), (name + "-dark", true)] {
            let controller = open(), screen = Offscreen(controller.window!, dark: dark)
            screen.wait(upTo: seconds)
            let window = try image(of: screen)
            controller.close()
            try save(name, [Piece(image: window, x: 0, y: 0, width: CGFloat(window.width) / 2, hasShadow: false)])
        }
    }

    /// 图里的时间都是编的，看不出是几点画的。
    private static func day(_ daysAgo: Int, at hour: Int, _ minute: Int) -> Date { Calendar.current.startOfDay(for: .now).addingTimeInterval(Double((hour * 60 + minute) * 60 - daysAgo * 86_400)) }

    /// 没上屏的窗口，标题会画成灰的。画图的这个进程里，每个窗口都当自己在最前面。
    private static let windowsLookActive: Void = {
        let yes: @convention(block) (AnyObject) -> Bool = { _ in true }
        for question in ["isKeyWindow", "isMainWindow", "hasKeyAppearance", "hasMainAppearance", "_hasActiveAppearance"] {
            guard let method = class_getInstanceMethod(NSWindow.self, NSSelectorFromString(question)) else { continue }
            method_setImplementation(method, imp_implementationWithBlock(yes))
        }
    }()

    private func scene(_ name: String) throws -> NSImage { try XCTUnwrap(NSImage(contentsOf: scenes.appending(path: "\(name).png")), "没有 \(name).png") }

    private func makeSession() -> RemoteSessionModel {
        let model = RemoteSessionModel(id: .sample(1), hostName: Self.name)
        (model.phase, model.hasPicture, model.isControlling, model.showing) = (.connected, true, true, 1)
        model.route = ConnectionRoute(kind: .localNetwork, address: "192.0.2.10")
        model.features = [.sound, .clipboard, .files, .virtualDisplay]
        model.abilities = [.lockDelay, .power, .unlock, .coversScreen, .revealsFiles, .storesIntoChosenFolder, .findsFolderUnderPointer, .copiesFiles, .dragsFiles, .forwardsPorts, .extraScreens, .addsScreens]
        model.displays = [.sample(1, Self.localized("内建显示器"), isMain: true), .sample(2, Self.localized("外接显示器"))]
        model.terminal = TerminalAccess(userName: "demo", hostKeys: [], isRemoteLoginOn: true, isKeyAuthorized: true)
        return model
    }

    /// 开着远程画面的窗口。画面区照 16:10 来，四周不留黑边。
    private func remote(_ name: String?, width: CGFloat = 1200, content: NSSize? = nil, dark: Bool = false, change: (RemoteSessionModel) -> Void = { _ in }) throws -> CGImage {
        let model = makeSession()
        change(model)
        let controller = RemoteWindowController(model: model, screenView: try name.map { Scene(try scene($0)) } ?? NSView(), noticeLifetime: { _ in .seconds(60) })
        controller.window!.setContentSize(content ?? NSSize(width: width, height: (width * 10 / 16).rounded()))
        defer { controller.close() }
        return try image(of: Offscreen(controller.window!, dark: dark))
    }

    private func extraWindow(_ model: RemoteSessionModel, named name: String = "外接显示器") throws -> ExtraWindowController {
        let screen = ExtraScreen(display: 2, name: Self.localized(name), request: model.request, view: try PictureView(), system: .standIn, patience: .init(), dial: { _ in throw LinkError.closed },
                                 realtime: { $0 }, onFailure: { _, _ in })
        screen.picture = .live
        return ExtraWindowController(screen: screen, model: model)
    }

    private func image(of screen: Offscreen) throws -> CGImage {
        screen.wait(upTo: 0.4)
        // 应用不在最前面，没有工具栏的窗口还是会把标题画成灰的。
        for view in screen.window.standardWindowButton(.closeButton)?.superview?.subviews ?? [] { (view as? NSTextField)?.textColor = .labelColor }
        return try XCTUnwrap(screen.render())
    }

    private func drawStand(around screen: CGRect, in context: CGContext) {
        let shell = screen.insetBy(dx: -12, dy: -12), neck = CGRect(x: screen.midX - 70, y: shell.minY - 62, width: 140, height: 62), foot = CGRect(x: screen.midX - 130, y: neck.minY - 8, width: 260, height: 8)
        for (part, radius, gray) in [(neck, 0, 0.56), (foot, 4, 0.66), (shell, 20, 0.2)] as [(CGRect, CGFloat, CGFloat)] {
            context.setFillColor(gray: gray, alpha: 1)
            context.addPath(CGPath(roundedRect: part, cornerWidth: radius, cornerHeight: radius, transform: nil))
            context.fillPath()
        }
    }

    /// 窗口裁成圆角，描一道细边。不给大小时，图就是那一个窗口那么大。
    private func save(_ name: String, size: NSSize? = nil, _ pieces: [Piece]) throws {
        let size = size ?? NSSize(width: pieces[0].width, height: pieces[0].height), space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try XCTUnwrap(CGContext(data: nil, width: Int((size.width * 2).rounded()), height: Int((size.height * 2).rounded()), bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.interpolationQuality = .high
        context.scaleBy(x: 2, y: 2)
        for piece in pieces {
            let frame = CGRect(x: piece.x, y: size.height - piece.y - piece.height, width: piece.width, height: piece.height), outline = CGPath(roundedRect: frame, cornerWidth: piece.radius, cornerHeight: piece.radius, transform: nil)
            if piece.isDisplay { drawStand(around: frame, in: context) }
            context.saveGState()
            if piece.hasShadow {
                context.setShadow(offset: CGSize(width: 0, height: -20), blur: 60, color: CGColor(gray: 0, alpha: 0.42))
                context.setFillColor(gray: 0, alpha: 1)
                context.addPath(outline)
                context.fillPath()
                context.setShadow(offset: .zero, blur: 0, color: nil)
            }
            context.addPath(outline)
            context.clip()
            context.draw(piece.image, in: frame)
            context.restoreGState()
            context.addPath(CGPath(roundedRect: frame.insetBy(dx: 0.25, dy: 0.25), cornerWidth: piece.radius, cornerHeight: piece.radius, transform: nil))
            context.setStrokeColor(gray: 0.5, alpha: 0.45)
            context.setLineWidth(0.5)
            context.strokePath()
        }
        let png = try XCTUnwrap(NSBitmapImageRep(cgImage: XCTUnwrap(context.makeImage())).representation(using: .png, properties: [:]))
        try png.write(to: URL(filePath: XCTUnwrap(Offscreen.shotsFolder)).appending(path: "\(name).png"))
    }
}

import AppKit
import PeaceDeskCore
import PeaceDeskLink
import PeaceDeskTestKit
import SwiftUI
import XCTest
@testable import PeaceDeskControlKit

/// 画面上那几件顺手工具的样子各存一张图，给人看。平时跳过，要看时设 `PEACEDESK_SHOTS=<文件夹>` 再跑。
@MainActor final class PictureToolsScreenshotTests: XCTestCase {
    override func setUp() async throws {
        try XCTSkipIf(Offscreen.shotsFolder == nil, "没设 PEACEDESK_SHOTS")
        Offscreen.prepare()
    }

    /// 工具栏上的「显示」：没放大时，和放大着的时候。
    func testDisplayMenu() throws {
        let glass = try Glass(isControlling: false), model = makeModel()
        (model.features, model.abilities) = ([.virtualDisplay], [.extraScreens])
        model.displays.append(.sample(2, "外接显示器"))
        let controller = glass.window(of: model)
        for name in ["whole", "magnified"] {
            let menu = NSHostingMenu(rootView: DisplayMenu(model: model, window: controller.state))
            menu.update()
            Offscreen(MenuRows(items: menu.items), width: 300).save("menu-显示-\(name)")
            glass.magnify(to: 2, at: .zero)
        }
        controller.close()
    }

    /// 放大着看一页小字，右下角写着几倍。画面是真的画出来的，只是要把假屏幕上的那一张摆进窗口里，截图才看得见。
    func testMagnified() throws {
        let page = SyntheticScreen(width: 1_920, height: 1_200, pages: 1).frame(offset: 0, marker: 0, capturedAt: 0)
        for (name, scale, isMini, dark) in [("whole", 1, false, false), ("text", 2.5, false, false), ("text-dark", 8, false, true), ("mini", 3, true, false)] as [(String, Double, Bool, Bool)] {
            let glass = try Glass(picture: ReceivedPicture(frame: page, id: FrameID(1), epoch: 1, capturedAt: nil, firstPacketAt: 0, completedAt: 0, decodedAt: 0), isControlling: false)
            let controller = glass.window(of: makeModel()), screen = Offscreen(controller.window!, dark: dark)
            if isMini { controller.perform(.toggleMini) }
            if scale > 1 { glass.magnify(to: scale, at: NSPoint(x: 120, y: 160)) }
            var (pixels, width, height) = try glass.shown()
            let image = pixels.withUnsafeMutableBytes {
                CGContext(data: $0.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                          bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!.makeImage()!
            }
            let picture = NSImageView(image: NSImage(cgImage: image, size: glass.view.bounds.size))
            picture.frame = glass.view.bounds
            glass.view.addSubview(picture)
            // 上面花的时间可能已经够它消失了，再说一次。
            if scale > 1 { glass.magnifier.pinch(Pinch(1e-9, at: NSPoint(x: 120, y: 160))) }
            screen.save("magnified-\(name)")
            controller.close()
        }
    }

    private func makeModel() -> RemoteSessionModel {
        let model = RemoteSessionModel(id: .sample(1), hostName: "书房的 Mac mini")
        (model.phase, model.hasPicture, model.displays, model.showing) = (.connected, true, [.sample(1, "内建显示器", isMain: true)], 1)
        return model
    }

    /// 另开的窗口没有工具栏，拷好了没有在它自己的画面上说。
    func testCopyingInAnotherWindow() throws {
        for (name, size) in [("wide", NSSize(width: 960, height: 600)), ("smallest", NSSize(width: 320, height: 200))] {
            let model = RemoteSessionModel(id: .sample(1), hostName: "书房的 Mac mini")
            (model.phase, model.displays) = (.connected, [.sample(1, "内建显示器", isMain: true), .sample(2, "外接显示器")])
            let screen = ExtraScreen(display: 2, name: "外接显示器", request: model.request, view: try PictureView(), system: .standIn, patience: .init(), dial: { _ in throw LinkError.closed },
                                     realtime: { $0 }, onFailure: { _, _ in })
            screen.picture = .live
            let controller = ExtraWindowController(screen: screen, model: model), desktop = StandInPicture()
            controller.window!.setContentSize(size)
            desktop.frame = screen.screen.bounds
            screen.screen.addSubview(desktop)
            controller.copyPicture = { _, say in say("画面拷好了，可以粘贴") }
            controller.perform(.copyPicture)
            Offscreen(controller.window!).save("copy-another-window-\(name)")
            controller.close()
        }
    }
}

/// 菜单由系统来画，这里只把每一行照着列出来看。
struct MenuRows: View {
    let items: [NSMenuItem]

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(items.filter { !$0.isHidden }.enumerated()), id: \.offset) { _, item in
                if item.isSeparatorItem {
                    Divider().padding(.vertical, 2)
                } else {
                    HStack {
                        Text(verbatim: (item.state == .on ? "✓ " : item.state == .mixed ? "– " : "") + item.title).font(item.isSectionHeader ? .caption : .body).foregroundStyle(item.isEnabled ? .primary : .tertiary)
                        Spacer()
                        Text(verbatim: item.submenu == nil ? Self.keys(of: item) : "›").foregroundStyle(.secondary)
                    }
                }
            }
        }.padding(12)
    }

    private static func keys(of item: NSMenuItem) -> String {
        guard !item.keyEquivalent.isEmpty else { return "" }
        let modifiers = item.keyEquivalentModifierMask, key = ["\r": "↩", "\u{1B}": "⎋"][item.keyEquivalent] ?? item.keyEquivalent.uppercased()
        return [(NSEvent.ModifierFlags.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")].filter { modifiers.contains($0.0) }.map(\.1).joined() + key
    }
}

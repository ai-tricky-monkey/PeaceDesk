import AppKit
import PeaceDeskCore
import SwiftUI
import XCTest
@testable import PeaceDeskControlKit

/// 远程窗口的「屏幕」「显示」「更多」三个菜单各存几张图，给人看。平时跳过，要看时设 `PEACEDESK_SHOTS=<文件夹>` 再跑。
@MainActor final class RemoteMenusScreenshotTests: XCTestCase {
    override func setUp() async throws {
        try XCTSkipIf(Offscreen.shotsFolder == nil, "没设 PEACEDESK_SHOTS")
        Offscreen.prepare()
    }

    /// 什么都会的一台，这时菜单最长。
    private func makeSession(_ name: String = "书房的 Mac mini") -> RemoteSessionModel {
        let model = RemoteSessionModel(id: .sample(1), hostName: name)
        (model.phase, model.hasPicture, model.showing) = (.connected, true, 1)
        model.features = [.sound, .clipboard, .files, .virtualDisplay]
        model.abilities = [.lockDelay, .power, .coversScreen, .unlock, .forwardsPorts, .extraScreens, .addsScreens, .movesAppWindows]
        model.displays = [.sample(1, "内建显示器", isMain: true), .sample(2, "外接显示器", supportsHDR: true)]
        model.terminal = TerminalAccess(userName: "demo", hostKeys: [], isRemoteLoginOn: true, isKeyAuthorized: true)
        (model.unlock.userName, model.unlock.hasPassword, model.inputSource) = ("demo", true, "简体拼音")
        model.appWindows = [AppWindow(id: 1, app: "备忘录", title: "", width: 900, height: 600), AppWindow(id: 2, app: "Safari 浏览器", title: "", width: 1200, height: 900)]
        return model
    }

    private func save(_ name: String, _ model: RemoteSessionModel, _ item: String, opening submenu: String? = nil) throws {
        // 有画面可以放大，「显示」里才有放大画面那几项。
        let glass = try Glass(isControlling: false), controller = glass.window(of: model), window = Offscreen(try XCTUnwrap(controller.window))
        defer { controller.close() }
        window.settle()
        let menu = try XCTUnwrap(window.window.toolbar?.items.first { $0.itemIdentifier.rawValue == Bundle.main.localizedString(forKey: item, value: nil, table: nil) } as? NSMenuToolbarItem).menu
        Offscreen.save(menu, opening: submenu, as: "menu-\(name)")
    }

    func testMenus() throws {
        let model = makeSession()
        try save("screens", model, "屏幕")
        try save("display", model, "显示", opening: "在新窗口打开")
        try save("more", model, "更多")
        try save("more-rarely", model, "更多", opening: "不常改的")
        (model.screen, model.sendsClipboard) = (.locked, true)
        try save("more-locked", model, "更多", opening: "不常改的")
        model.displays.removeLast()
        try save("display-one-screen", model, "显示", opening: "在新窗口打开")
        (model.features, model.abilities, model.terminal, model.inputSource, model.screen) = ([], [], nil, nil, .unlocked)
        try save("display-old-host", model, "显示")
        try save("more-old-host", model, "更多", opening: "不常改的")
    }

    /// 屏幕和输入法的名字都是那台 Mac 报来的。
    func testLongNames() throws {
        let model = makeSession("工作室里那台名字特别特别长长到一行放不下的 Mac Studio（二楼靠窗）")
        model.displays = [.sample(1, String(repeating: "名字特别长的显示器", count: 20), isMain: true), .sample(2, "工作室里那台名字特别特别长长到一行放不下的显示器（二楼靠窗）")]
        model.inputSource = "名字特别特别长长到一行放不下的输入法"
        try save("screens-long", model, "屏幕")
        try save("display-long", model, "显示", opening: "在新窗口打开")
        try save("more-long", model, "更多")
    }
}

/// 菜单要弹出来系统才画，弹出来就上屏了。这里照它的样子另画一份，字、灰不灰、打不打勾、角标都取自真的菜单。
struct DrawnMenu: View {
    let menu: NSMenu
    /// 开着子菜单的那一项。
    var open: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(Self.shown(in: menu).enumerated()), id: \.offset) { _, item in
                if item.isSeparatorItem { Divider().padding(.horizontal, 10).padding(.vertical, 5) } else if item.isSectionHeader {
                    Text(item.title).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary).padding(.horizontal, 10).padding(.vertical, 4)
                } else { row(item) }
            }
        }
        .padding(5).fixedSize()
        .background(Color(nsColor: .windowBackgroundColor), in: .rect(cornerRadius: 12))
        .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(.separator) }
        .compositingGroup().shadow(radius: 8, y: 3)
    }

    /// 开头、结尾和挨在一起的分隔线，系统只当一条或者不画。
    private static func shown(in menu: NSMenu) -> [NSMenuItem] {
        var shown: [NSMenuItem] = []
        for item in menu.items where !item.isHidden && !(item.isSeparatorItem && shown.last?.isSeparatorItem != false) { shown.append(item) }
        if shown.last?.isSeparatorItem == true { shown.removeLast() }
        return shown
    }

    private func row(_ item: NSMenuItem) -> some View {
        let isOpen = item.submenu != nil && item.title == open
        return HStack(spacing: 5) {
            Image(systemName: item.state == .mixed ? "minus" : "checkmark").font(.system(size: 10, weight: .bold)).opacity(item.state == .off ? 0 : 1)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: item.title).font(.system(size: 13))
                if let reason = item.subtitle { Text(verbatim: reason).font(.system(size: 11)).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 28)
            if let badge = item.badge?.stringValue { Text(verbatim: badge).font(.system(size: 11)).padding(.horizontal, 6).padding(.vertical, 1).background(.quaternary, in: .capsule).foregroundStyle(.secondary) }
            if item.submenu != nil { Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)) } else if !item.keyEquivalent.isEmpty {
                Text(verbatim: "⌃⌥⌘" + (item.keyEquivalent == "\r" ? "↩" : item.keyEquivalent.uppercased())).font(.system(size: 13)).foregroundStyle(.secondary)
            }
        }
        .foregroundStyle(isOpen ? AnyShapeStyle(.white) : item.isEnabled ? AnyShapeStyle(.primary) : AnyShapeStyle(.tertiary))
        .padding(.horizontal, 7).padding(.vertical, 4)
        .background(isOpen ? Color.accentColor : .clear, in: .rect(cornerRadius: 6))
        .alignmentGuide(isOpen ? .openRow : .top) { $0[.top] - 5 }
    }
}

private extension VerticalAlignment {
    private enum OpenRow: AlignmentID { static func defaultValue(in context: ViewDimensions) -> CGFloat { context[.top] } }
    /// 子菜单的第一行和开着它的那一项对齐。
    static let openRow = VerticalAlignment(OpenRow.self)
}

extension Offscreen {
    /// 菜单，连同它里面开着的那一层，画在一张图上。浅色深色各一张。
    static func save(_ menu: NSMenu, opening title: String? = nil, as name: String) {
        menu.update()
        let title = title.map { Bundle.main.localizedString(forKey: $0, value: nil, table: nil) }
        let submenu = title.flatMap { menu.item(withTitle: $0)?.submenu }
        submenu?.update()
        let picture = HStack(alignment: .openRow, spacing: 2) {
            DrawnMenu(menu: menu, open: title)
            if let submenu { DrawnMenu(menu: submenu) }
        }.padding(20), size = NSHostingView(rootView: picture).fittingSize
        for dark in [false, true] { Offscreen(picture, width: size.width, height: size.height, dark: dark).save(dark ? "\(name)-dark" : name) }
    }
}
